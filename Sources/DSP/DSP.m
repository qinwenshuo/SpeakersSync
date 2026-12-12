#import <Foundation/Foundation.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#include <unistd.h>
#include "DSP.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <mach/mach_time.h>

#define CAP (1u << 20) // ~21 seconds at 48 kHz; power of two
#define MAX_FRAMES 16384u
#define BASE_SECONDS 0.100
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "Requires lock-free 32-bit atomics");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Requires lock-free 64-bit atomics");

typedef struct { _Atomic uint32_t left, right; } Frame;
typedef struct {
    struct DSSRouter *owner;
    AudioUnit unit;
    AudioDeviceID device;
    double rate, cursor;
    float currentGain, normalMix;
    unsigned channels, lane;
    int ready, fade;
    uint32_t lastDelay;
    _Atomic uint32_t delay, volume, enabled;
    _Atomic uint64_t underruns;
} Output;
struct DSSRouter {
    AudioObjectID tap;
    AudioDeviceID aggregate;
    AudioDeviceIOProcID inputProc;
    AudioStreamBasicDescription captureFormat;
    Frame *ring;
    float *capture;
    double rate, secondsPerTick;
    unsigned inputChannels;
    uint64_t written;
    // Single capture producer. Bounded seqlock snapshots on render threads.
    _Atomic uint64_t sequence, blockFrame, blockHost, published;
    _Atomic int fault, click;
    _Atomic uint32_t masterVolume, inputPeak;
    unsigned clickRemaining, clickLength;
    Output outputs[3];
    AudioUnit micUnit;
    float *micScratch, *micSamples;
    _Atomic size_t micFrames;
    size_t micCapacity;
    double micRate;
    uint64_t micFirstHost;
    int micRunning;
    _Atomic int calibrating, probeLane, micFault;
    _Atomic uint64_t probeHost;
    _Atomic uint32_t probeAmplitude;
};
struct DSSCalibrationRecording {
    float *samples;
    size_t count;
    double rate, offset;
};
static uint32_t bits(float x) { uint32_t b; memcpy(&b, &x, 4); return b; }
static float value(uint32_t b) { float x; memcpy(&x, &b, 4); return x; }
static void put(DSSRouter *r, uint64_t i, float l, float v) {
    Frame *f = &r->ring[i & (CAP-1)];
    atomic_store_explicit(&f->left, bits(l), memory_order_relaxed);
    atomic_store_explicit(&f->right, bits(v), memory_order_relaxed);
}
static float get(DSSRouter *r, uint64_t i, int ch) {
    Frame *f = &r->ring[i & (CAP-1)];
    return value(atomic_load_explicit(ch ? &f->right : &f->left, memory_order_relaxed));
}
static void publish(DSSRouter *r, const float *samples, unsigned n, uint64_t host) {
    if (atomic_exchange_explicit(&r->click, 0, memory_order_relaxed))
        r->clickRemaining = r->clickLength;
    uint64_t first = r->written;
    float peak=0;
    for (unsigned i=0; i<n; i++) {
        float click = 0;
        if (r->clickRemaining) {
            unsigned t = r->clickLength - r->clickRemaining--;
            click = 0.22f * sinf((float)(2*M_PI*1400*t/r->rate)) *
                    (float)r->clickRemaining / r->clickLength;
        }
        float l = samples[i*r->inputChannels], v = samples[i*r->inputChannels + (r->inputChannels>1)];
        if(!isfinite(l)) l=0; if(!isfinite(v)) v=0;
        peak=fmaxf(peak,fmaxf(fabsf(l),fabsf(v)));
        put(r, first+i, fmaxf(-1, fminf(1, l+click)), fmaxf(-1, fminf(1, v+click)));
    }
    atomic_store_explicit(&r->inputPeak,bits(peak),memory_order_relaxed);
    r->written += n;
    atomic_fetch_add_explicit(&r->sequence, 1, memory_order_acq_rel);
    atomic_store_explicit(&r->blockFrame, first, memory_order_relaxed);
    atomic_store_explicit(&r->blockHost, host, memory_order_relaxed);
    atomic_store_explicit(&r->published, r->written, memory_order_relaxed);
    atomic_fetch_add_explicit(&r->sequence, 1, memory_order_release);
}
static void render(Output *o, float *out, unsigned n, uint64_t host) {
    DSSRouter *r = o->owner;
    memset(out, 0, n*o->channels*sizeof(float));
    uint64_t frame=0, inputHost=0, end=0;
    int valid=0;
    // Never spin waiting for another real-time callback.
    for (int tries=0; tries<3; tries++) {
        uint64_t s=atomic_load_explicit(&r->sequence, memory_order_acquire);
        if (s & 1) continue;
        frame=atomic_load_explicit(&r->blockFrame, memory_order_relaxed);
        inputHost=atomic_load_explicit(&r->blockHost, memory_order_relaxed);
        end=atomic_load_explicit(&r->published, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (s==atomic_load_explicit(&r->sequence, memory_order_acquire)) { valid=1; break; }
    }
    if (!valid || !end || !host || !inputHost) return;
    uint32_t delay=atomic_load_explicit(&o->delay, memory_order_relaxed);
    double dt = host >= inputHost ? (double)(host-inputHost) : -(double)(inputHost-host);
    double target=(double)frame + dt*r->secondsPerTick*r->rate -
                  (BASE_SECONDS + delay/1000.0)*r->rate;
    double error=target-o->cursor;
    if (!o->ready || delay!=o->lastDelay || fabs(error)>r->rate*0.050) {
        o->cursor=target; o->ready=1; o->fade=(int)(o->rate*0.005); o->lastDelay=delay;
        error=0;
    }
    // Independent device clocks: bounded proportional correction (~0.5 s response).
    double correction=fmax(-0.002, fmin(0.002, error/(r->rate*0.5)));
    double step=r->rate/o->rate*(1+correction);
    uint64_t oldest=end>CAP ? end-CAP : 0;
    int missed=0;
    float targetGain=value(atomic_load_explicit(&o->volume,memory_order_relaxed)) *
                     value(atomic_load_explicit(&r->masterVolume,memory_order_relaxed)) *
                     (atomic_load_explicit(&o->enabled,memory_order_relaxed) ? 1.0f : 0.0f);
    float gainStep=(float)(1.0/(o->rate*0.010)); // At most 10 ms for a full-scale change.
    for (unsigned i=0; i<n; i++, o->cursor+=step) {
        float delta=targetGain-o->currentGain;
        o->currentGain += fmaxf(-gainStep,fminf(gainStep,delta));
        double pos=o->cursor;
        if (pos<0 || (pos<(double)(oldest+MAX_FRAMES) && oldest>0) || pos+1>=(double)end) {
            missed=1; continue;
        }
        uint64_t index=(uint64_t)pos;
        float fraction=(float)(pos-index);
        float l=get(r,index,0)*(1-fraction)+get(r,index+1,0)*fraction;
        float v=get(r,index,1)*(1-fraction)+get(r,index+1,1)*fraction;
        float gain=1;
        if (o->fade>0) { gain=1-(float)o->fade/(float)(o->rate*0.005); o->fade--; }
        gain *= o->currentGain;
        if (o->channels==1) out[i]=(l+v)*0.5f*gain;
        else { out[i*2]=l*gain; out[i*2+1]=v*gain; }
    }
    if (missed) atomic_fetch_add_explicit(&o->underruns,1,memory_order_relaxed);
}
static OSStatus captureCallback(AudioDeviceID device, const AudioTimeStamp *now,
                                    const AudioBufferList *input, const AudioTimeStamp *inputTime,
                                    AudioBufferList *output, const AudioTimeStamp *outputTime, void *ctx) {
    (void)device; (void)output; (void)outputTime;
    DSSRouter *r=ctx;
    if(!input || !input->mNumberBuffers) return noErr;
    unsigned channels=r->captureFormat.mChannelsPerFrame;
    int planar=(r->captureFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved)!=0;
    UInt32 count=planar ? channels : 1;
    if(input->mNumberBuffers!=count) { atomic_store(&r->fault,kAudioUnitErr_FormatNotSupported); return noErr; }
    unsigned bytes=(planar ? 1 : channels)*sizeof(float);
    unsigned n=input->mBuffers[0].mDataByteSize/bytes;
    if(n>MAX_FRAMES) { atomic_store(&r->fault,kAudioUnitErr_TooManyFramesToProcess); return noErr; }
    for(unsigned b=0;b<count;b++) if(!input->mBuffers[b].mData || input->mBuffers[b].mDataByteSize<n*bytes) return noErr;
    const AudioTimeStamp *stamp=(inputTime && (inputTime->mFlags & kAudioTimeStampHostTimeValid)) ? inputTime : now;
    if(!stamp || !(stamp->mFlags & kAudioTimeStampHostTimeValid)) { atomic_store(&r->fault,kAudio_ParamError); return noErr; }
    for(unsigned i=0;i<n;i++) {
        float l=((const float *)input->mBuffers[0].mData)[planar ? i : i*channels];
        float v=channels==1 ? l : ((const float *)input->mBuffers[planar?1:0].mData)[planar ? i : i*channels+1];
        r->capture[i*2]=l; r->capture[i*2+1]=v;
    }
    publish(r,r->capture,n,stamp->mHostTime);
    return noErr;
}
static OSStatus microphoneCallback(void *ctx,AudioUnitRenderActionFlags *flags,const AudioTimeStamp *time,
                                   UInt32 bus,UInt32 n,AudioBufferList *unused) {
    (void)bus; (void)unused; DSSRouter *r=ctx;
    if(n>MAX_FRAMES || r->micFrames+n>r->micCapacity) {
        atomic_store(&r->micFault,kAudioUnitErr_TooManyFramesToProcess); return noErr;
    }
    AudioBufferList buffer={1,{{1,n*sizeof(float),r->micScratch}}};
    OSStatus error=AudioUnitRender(r->micUnit,flags,time,1,n,&buffer);
    if(error) { atomic_store(&r->micFault,error); return noErr; }
    if(!buffer.mBuffers[0].mData || buffer.mBuffers[0].mDataByteSize<n*sizeof(float)) {
        atomic_store(&r->micFault,kAudioUnitErr_FormatNotSupported); return noErr;
    }
    if(!(time->mFlags & kAudioTimeStampHostTimeValid)) { atomic_store(&r->micFault,kAudio_ParamError); return noErr; }
    if(!r->micFrames) r->micFirstHost=time->mHostTime;
    else {
        double elapsed=(time->mHostTime>=r->micFirstHost ? (double)(time->mHostTime-r->micFirstHost) : -(double)(r->micFirstHost-time->mHostTime))*r->secondsPerTick;
        if(fabs(elapsed-r->micFrames/r->micRate)>0.006) {
            atomic_store(&r->micFault,kAudioUnitErr_CannotDoInCurrentContext); return noErr;
        }
    }
    if(*flags & kAudioUnitRenderAction_OutputIsSilence) memset(r->micSamples+r->micFrames,0,n*sizeof(float));
    else memcpy(r->micSamples+r->micFrames,buffer.mBuffers[0].mData,n*sizeof(float));
    r->micFrames+=n;
    return noErr;
}
static void renderProbe(Output *o,float *out,unsigned n,uint64_t host) {
    DSSRouter *r=o->owner;
    uint64_t start=atomic_load_explicit(&r->probeHost,memory_order_acquire);
    if(!start || atomic_load(&r->probeLane)!=(int)o->lane) return;
    double elapsed=(host>=start ? (double)(host-start) : -(double)(start-host))*r->secondsPerTick;
    float amplitude=value(atomic_load(&r->probeAmplitude));
    for(unsigned i=0;i<n;i++) {
        float sample=(float)dss_probe_sample(elapsed+i/o->rate)*amplitude;
        out[i*o->channels]+=sample;
        if(o->channels>1) out[i*o->channels+1]+=sample;
    }
}
static OSStatus outputCallback(void *ctx, AudioUnitRenderActionFlags *flags,
                              const AudioTimeStamp *time, UInt32 bus, UInt32 n, AudioBufferList *list) {
    (void)flags; (void)bus;
    Output *o=ctx;
    if (!list) return noErr;
    for (UInt32 b=0; b<list->mNumberBuffers; b++)
        if (list->mBuffers[b].mData) memset(list->mBuffers[b].mData,0,list->mBuffers[b].mDataByteSize);
    if (list->mNumberBuffers!=1 || !list->mBuffers[0].mData ||
        list->mBuffers[0].mDataByteSize < n*o->channels*sizeof(float) || n>MAX_FRAMES) {
        atomic_store(&o->owner->fault,kAudioUnitErr_FormatNotSupported); return noErr;
    }
    if (!(time->mFlags & kAudioTimeStampHostTimeValid)) {
        atomic_store(&o->owner->fault,kAudio_ParamError); return noErr;
    }
    int calibration=atomic_load_explicit(&o->owner->calibrating,memory_order_acquire);
    float *samples=list->mBuffers[0].mData;
    render(o,samples,n,time->mHostTime);
    float target=calibration ? 0 : 1,step=(float)(1.0/(o->rate*0.010));
    for(unsigned i=0;i<n;i++) {
        o->normalMix+=fmaxf(-step,fminf(step,target-o->normalMix));
        for(unsigned channel=0;channel<o->channels;channel++) samples[i*o->channels+channel]*=o->normalMix;
    }
    if(calibration) renderProbe(o,samples,n,time->mHostTime);
    return noErr;
}
static OSStatus deviceInfo(AudioDeviceID id, int input, double *rate, unsigned *channels) {
    AudioObjectPropertyAddress a={kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    UInt32 size=sizeof(*rate);
    OSStatus e=AudioObjectGetPropertyData(id,&a,0,NULL,&size,rate); if (e) return e;
    a.mSelector=kAudioDevicePropertyStreamConfiguration;
    a.mScope=input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput;
    e=AudioObjectGetPropertyDataSize(id,&a,0,NULL,&size); if(e) return e;
    AudioBufferList *list=malloc(size); if(!list) return kAudioUnitErr_FailedInitialization;
    e=AudioObjectGetPropertyData(id,&a,0,NULL,&size,list);
    *channels=0;
    if (!e) for (UInt32 i=0;i<list->mNumberBuffers;i++) *channels+=list->mBuffers[i].mNumberChannels;
    free(list);
    if(e) return e;
    if (!*channels || !isfinite(*rate) || *rate<8000 || *rate>192000) return kAudioUnitErr_FormatNotSupported;
    *channels=*channels>=2 ? 2 : 1;
    return noErr;
}
#define CHECK(call) do { OSStatus err=(call); if(err) return err; } while(0)
static OSStatus configure(AudioUnit *unit, AudioDeviceID id, double rate, unsigned channels, void *ctx) {
    AudioComponentDescription desc={kAudioUnitType_Output,kAudioUnitSubType_HALOutput,kAudioUnitManufacturer_Apple,0,0};
    AudioComponent comp=AudioComponentFindNext(NULL,&desc);
    if(!comp) return kAudioUnitErr_FailedInitialization;
    CHECK(AudioComponentInstanceNew(comp,unit));
    UInt32 max=MAX_FRAMES;
    CHECK(AudioUnitSetProperty(*unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&id,sizeof(id)));
    CHECK(AudioUnitSetProperty(*unit,kAudioUnitProperty_MaximumFramesPerSlice,kAudioUnitScope_Global,0,&max,sizeof(max)));
    AudioStreamBasicDescription format={0};
    format.mSampleRate=rate; format.mFormatID=kAudioFormatLinearPCM;
    format.mFormatFlags=kAudioFormatFlagsNativeFloatPacked;
    format.mBytesPerPacket=format.mBytesPerFrame=channels*sizeof(float);
    format.mFramesPerPacket=1; format.mChannelsPerFrame=channels; format.mBitsPerChannel=32;
    CHECK(AudioUnitSetProperty(*unit,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,&format,sizeof(format)));
    AURenderCallbackStruct cb={outputCallback,ctx};
    CHECK(AudioUnitSetProperty(*unit,kAudioUnitProperty_SetRenderCallback,
                              kAudioUnitScope_Input,0,&cb,sizeof(cb)));
    CHECK(AudioUnitInitialize(*unit));
    return noErr;
}
static OSStatus createCapture(DSSRouter *r) {
    // Initialization of the output AUs registers our Core Audio process before this query.
    pid_t pid=getpid(); AudioObjectID selfProcess=kAudioObjectUnknown;
    AudioObjectPropertyAddress address={kAudioHardwarePropertyTranslatePIDToProcessObject,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    UInt32 size=sizeof(selfProcess);
    CHECK(AudioObjectGetPropertyData(kAudioObjectSystemObject,&address,sizeof(pid),&pid,&size,&selfProcess));
    if(!selfProcess) return kAudioUnitErr_FailedInitialization; // Never capture our own rendered output.
    CATapDescription *desc=[[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[@(selfProcess)]];
    desc.name=@"DualSpeakerSync System Audio";
    desc.privateTap=YES;
    desc.muteBehavior=CATapMutedWhenTapped; // Original playback returns automatically when capture stops.
    OSStatus status=AudioHardwareCreateProcessTap(desc,&r->tap);
    if(status) return status;
    NSDictionary *composition=@{
        @kAudioAggregateDeviceNameKey: @"DualSpeakerSync Private Capture",
        @kAudioAggregateDeviceUIDKey: [[NSUUID UUID] UUIDString],
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceSubDeviceListKey: @[],
        @kAudioAggregateDeviceTapAutoStartKey: @NO,
        @kAudioAggregateDeviceTapListKey: @[@{
            @kAudioSubTapUIDKey: desc.UUID.UUIDString,
            @kAudioSubTapDriftCompensationKey: @YES
        }]
    };
    status=AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)composition,&r->aggregate);
    if(status) return status;
    address=(AudioObjectPropertyAddress){kAudioTapPropertyFormat,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    size=sizeof(r->captureFormat);
    CHECK(AudioObjectGetPropertyData(r->tap,&address,0,NULL,&size,&r->captureFormat));
    AudioStreamBasicDescription *f=&r->captureFormat;
    if(f->mFormatID!=kAudioFormatLinearPCM || !(f->mFormatFlags & kAudioFormatFlagIsFloat) ||
       f->mBitsPerChannel!=32 || f->mChannelsPerFrame<1 || f->mChannelsPerFrame>2 ||
       !isfinite(f->mSampleRate) || f->mSampleRate<8000 || f->mSampleRate>192000 ||
       (f->mFormatFlags & kAudioFormatFlagIsBigEndian) ||
       f->mBytesPerFrame!=sizeof(float)*((f->mFormatFlags & kAudioFormatFlagIsNonInterleaved)?1:f->mChannelsPerFrame))
        return kAudioUnitErr_FormatNotSupported;
    r->rate=f->mSampleRate; r->inputChannels=2; r->clickLength=(unsigned)(r->rate*0.012);
    CHECK(AudioDeviceCreateIOProcID(r->aggregate,captureCallback,r,&r->inputProc));
    return noErr;
}
DSSRouter *dss_create(void) {
    DSSRouter *r=calloc(1,sizeof(*r)); if(!r) return NULL;
    r->ring=calloc(CAP,sizeof(Frame));
    r->capture=calloc(MAX_FRAMES*2,sizeof(float));
    if(!r->ring || !r->capture) { free(r->ring); free(r->capture); free(r); return NULL; }
    // Initialize every C11 atomic, including sample storage, before callbacks exist.
    for(unsigned i=0;i<CAP;i++) { atomic_init(&r->ring[i].left,0); atomic_init(&r->ring[i].right,0); }
    atomic_init(&r->micFrames,0);
    atomic_init(&r->calibrating,0); atomic_init(&r->probeLane,-1); atomic_init(&r->probeHost,0);
    atomic_init(&r->probeAmplitude,bits(0)); atomic_init(&r->micFault,0);
    atomic_init(&r->sequence,0); atomic_init(&r->blockFrame,0); atomic_init(&r->blockHost,0);
    atomic_init(&r->masterVolume,bits(1)); atomic_init(&r->inputPeak,bits(0));
    atomic_init(&r->published,0); atomic_init(&r->fault,0); atomic_init(&r->click,0);
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    r->secondsPerTick=(double)tb.numer/tb.denom/1e9;
    for(unsigned i=0;i<3;i++) {
        r->outputs[i].owner=r; r->outputs[i].lane=i;
        r->outputs[i].normalMix=1; r->outputs[i].currentGain=1; atomic_init(&r->outputs[i].volume,bits(1));
        atomic_init(&r->outputs[i].enabled,1);
        atomic_init(&r->outputs[i].delay,0); atomic_init(&r->outputs[i].underruns,0);
    }
    return r;
}
OSStatus dss_start(DSSRouter *r, AudioDeviceID a, AudioDeviceID b, AudioDeviceID c) {
    if(!r || (!a && !b && !c) || (a && b && a==b) || (c && (c==a || c==b))) return kAudio_ParamError;
    dss_stop(r);
    r->written=0; r->clickRemaining=0;
    atomic_store(&r->sequence,0); atomic_store(&r->published,0); atomic_store(&r->fault,0); atomic_store(&r->click,0);
    atomic_store(&r->inputPeak,bits(0));
    OSStatus e=noErr;
    AudioDeviceID ids[3]={a,b,c};
    for(unsigned i=0;!e && i<3;i++) {
        if(!ids[i]) continue;
        Output *o=&r->outputs[i]; o->ready=0;
        o->currentGain=value(atomic_load(&o->volume))*value(atomic_load(&r->masterVolume))*(atomic_load(&o->enabled)?1:0); atomic_store(&o->underruns,0);
        e=deviceInfo(ids[i],0,&o->rate,&o->channels);
        if(!e) e=configure(&o->unit,ids[i],o->rate,o->channels,o);
        if(!e) o->device=ids[i];
    }
    // Start silent outputs first, so our Core Audio process object exists before exclusion.
    for(unsigned i=0;!e && i<3;i++) if(r->outputs[i].unit) e=AudioOutputUnitStart(r->outputs[i].unit);
    if(!e) e=createCapture(r);
    if(!e) e=AudioDeviceStart(r->aggregate,r->inputProc);
    if(e) dss_stop(r);
    return e;
}
static void dispose(AudioUnit *unit) {
    if(*unit) { AudioOutputUnitStop(*unit); AudioUnitUninitialize(*unit); AudioComponentInstanceDispose(*unit); *unit=NULL; }
}
void dss_stop(DSSRouter *r) {
    if(!r) return;
    dss_calibration_end(r);
    for(int i=0;i<3;i++) { dispose(&r->outputs[i].unit); r->outputs[i].device=0; }
    if(r->aggregate && r->inputProc) {
        AudioDeviceStop(r->aggregate,r->inputProc);
        AudioDeviceDestroyIOProcID(r->aggregate,r->inputProc);
        r->inputProc=NULL;
    }
    if(r->aggregate) { AudioHardwareDestroyAggregateDevice(r->aggregate); r->aggregate=0; }
    if(r->tap) { AudioHardwareDestroyProcessTap(r->tap); r->tap=0; }
    atomic_store(&r->inputPeak,bits(0));
}
OSStatus dss_set_output(DSSRouter *r,unsigned lane,AudioDeviceID device) {
    if(!r || lane>=3 || !r->tap) return kAudio_ParamError;
    for(unsigned i=0;i<3;i++) if(i!=lane && device && r->outputs[i].device==device) return kAudio_ParamError;
    Output *o=&r->outputs[lane];
    if(o->device==device) return noErr;
    dispose(&o->unit); o->device=0; o->ready=0; o->currentGain=0;
    atomic_store(&o->underruns,0);
    if(!device) return noErr;
    OSStatus error=deviceInfo(device,0,&o->rate,&o->channels);
    if(!error) error=configure(&o->unit,device,o->rate,o->channels,o);
    if(!error) error=AudioOutputUnitStart(o->unit);
    if(error) { dispose(&o->unit); return error; }
    o->device=device;
    return noErr;
}
static OSStatus configureMicrophone(DSSRouter *r,AudioDeviceID device) {
    unsigned channels=0; CHECK(deviceInfo(device,1,&r->micRate,&channels));
    if(r->micRate<12000) return kAudioUnitErr_FormatNotSupported;
    AudioComponentDescription description={kAudioUnitType_Output,kAudioUnitSubType_HALOutput,kAudioUnitManufacturer_Apple,0,0};
    AudioComponent component=AudioComponentFindNext(NULL,&description);
    if(!component) return kAudioUnitErr_FailedInitialization;
    CHECK(AudioComponentInstanceNew(component,&r->micUnit));
    UInt32 one=1,zero=0,max=MAX_FRAMES;
    CHECK(AudioUnitSetProperty(r->micUnit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Input,1,&one,sizeof(one)));
    CHECK(AudioUnitSetProperty(r->micUnit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Output,0,&zero,sizeof(zero)));
    CHECK(AudioUnitSetProperty(r->micUnit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&device,sizeof(device)));
    CHECK(AudioUnitSetProperty(r->micUnit,kAudioUnitProperty_MaximumFramesPerSlice,kAudioUnitScope_Global,0,&max,sizeof(max)));
    AudioStreamBasicDescription format={ .mSampleRate=r->micRate, .mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagsNativeFloatPacked, .mBytesPerPacket=4,.mFramesPerPacket=1,
        .mBytesPerFrame=4,.mChannelsPerFrame=1,.mBitsPerChannel=32 };
    CHECK(AudioUnitSetProperty(r->micUnit,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Output,1,&format,sizeof(format)));
    AURenderCallbackStruct callback={microphoneCallback,r};
    CHECK(AudioUnitSetProperty(r->micUnit,kAudioOutputUnitProperty_SetInputCallback,kAudioUnitScope_Global,0,&callback,sizeof(callback)));
    CHECK(AudioUnitInitialize(r->micUnit));
    return noErr;
}
OSStatus dss_calibration_begin(DSSRouter *r,AudioDeviceID microphone) {
    if(!r || !r->tap || !microphone) return kAudio_ParamError;
    dss_calibration_end(r);
    OSStatus error=configureMicrophone(r,microphone);
    if(error) { dispose(&r->micUnit); return error; }
    size_t capacity=(size_t)(r->micRate*4.0);
    float *samples=calloc(capacity,sizeof(float)), *scratch=calloc(MAX_FRAMES,sizeof(float));
    if(!samples || !scratch) { free(samples); free(scratch); dispose(&r->micUnit); return kAudioUnitErr_FailedInitialization; }
    free(r->micSamples); free(r->micScratch);
    r->micSamples=samples; r->micScratch=scratch; r->micCapacity=capacity;
    atomic_store(&r->micFault,noErr); atomic_store(&r->probeHost,0);
    atomic_store_explicit(&r->calibrating,1,memory_order_release);
    return noErr;
}
OSStatus dss_calibration_trial(DSSRouter *r,unsigned lane,double amplitude) {
    if(!r || !r->micUnit || lane>=3 || !r->outputs[lane].unit ||
       !isfinite(amplitude) || amplitude<=0 || amplitude>0.04 || !atomic_load(&r->calibrating)) return kAudio_ParamError;
    atomic_store(&r->probeHost,0);
    if(r->micRunning) { AudioOutputUnitStop(r->micUnit); r->micRunning=0; }
    r->micFrames=0; r->micFirstHost=0; atomic_store(&r->micFault,noErr);
    atomic_store(&r->probeLane,(int)lane); atomic_store(&r->probeAmplitude,bits((float)amplitude));
    OSStatus error=AudioOutputUnitStart(r->micUnit);
    if(error) return error;
    r->micRunning=1;
    // Give both the microphone and Bluetooth render schedulers time before the probe.
    atomic_store_explicit(&r->probeHost,mach_absolute_time()+(uint64_t)(0.45/r->secondsPerTick),memory_order_release);
    return noErr;
}
OSStatus dss_calibration_fault(DSSRouter *r) { return r ? atomic_load(&r->micFault) : kAudio_ParamError; }
DSSCalibrationRecording *dss_calibration_end_trial(DSSRouter *r) {
    if(!r || !r->micUnit) return NULL;
    uint64_t tone=atomic_exchange(&r->probeHost,0);
    if(r->micRunning) { AudioOutputUnitStop(r->micUnit); r->micRunning=0; }
    const size_t frames=atomic_load_explicit(&r->micFrames,memory_order_acquire);
    if(!tone || !frames || !r->micFirstHost || atomic_load(&r->micFault)) return NULL;
    DSSCalibrationRecording *recording=calloc(1,sizeof(*recording)); if(!recording) return NULL;
    recording->samples=malloc(frames*sizeof(float));
    if(!recording->samples) { free(recording); return NULL; }
    memcpy(recording->samples,r->micSamples,frames*sizeof(float));
    recording->count=frames; recording->rate=r->micRate;
    recording->offset=(tone>=r->micFirstHost ? (double)(tone-r->micFirstHost) : -(double)(r->micFirstHost-tone))*r->secondsPerTick;
    return recording;
}
DSSProbeMeasurement dss_calibration_analyze(const DSSCalibrationRecording *recording) {
    if(!recording) return (DSSProbeMeasurement){.status=1};
    return dss_analyze_probe(recording->samples,recording->count,recording->rate,recording->offset);
}
void dss_calibration_recording_destroy(DSSCalibrationRecording *r) { if(r) { free(r->samples); free(r); } }
void dss_calibration_end(DSSRouter *r) {
    if(!r) return;
    atomic_store(&r->probeHost,0);
    if(r->micUnit) { dispose(&r->micUnit); r->micRunning=0; }
    atomic_store_explicit(&r->calibrating,0,memory_order_release);
}
void dss_enabled(DSSRouter *r,unsigned lane,int enabled) {
    if(r && lane<3) atomic_store(&r->outputs[lane].enabled,enabled!=0);
}
void dss_destroy(DSSRouter *r) { if(r) { dss_stop(r); free(r->ring); free(r->capture); free(r->micSamples); free(r->micScratch); free(r); } }
void dss_delay(DSSRouter *r,unsigned lane,double ms) {
    if(r && lane<3 && isfinite(ms)) atomic_store(&r->outputs[lane].delay,(uint32_t)llround(fmax(0,fmin(1000,ms))));
}
void dss_volume(DSSRouter *r,unsigned lane,double level) {
    if(r && lane<3 && isfinite(level)) atomic_store(&r->outputs[lane].volume,bits((float)fmax(0,fmin(1,level))));
}
void dss_master_volume(DSSRouter *r,double level) {
    if(r && isfinite(level)) atomic_store(&r->masterVolume,bits((float)fmax(0,fmin(1,level))));
}
void dss_click(DSSRouter *r) { if(r) atomic_store(&r->click,1); }
float dss_input_peak(DSSRouter *r) { return r ? value(atomic_load(&r->inputPeak)) : 0; }
uint64_t dss_captured_frames(DSSRouter *r) { return r ? atomic_load(&r->published) : 0; }
OSStatus dss_fault(DSSRouter *r) {
    if(!r) return kAudio_ParamError;
    OSStatus error=atomic_load(&r->fault);
    if(error || !r->tap) return error;
    // Control-thread poll: stop instead of misreading a newly changed capture format.
    AudioObjectPropertyAddress address={kAudioTapPropertyFormat,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    AudioStreamBasicDescription now={0}; UInt32 size=sizeof(now);
    error=AudioObjectGetPropertyData(r->tap,&address,0,NULL,&size,&now);
    if(error) return error;
    if(now.mSampleRate!=r->captureFormat.mSampleRate || now.mFormatID!=r->captureFormat.mFormatID ||
       now.mChannelsPerFrame!=r->captureFormat.mChannelsPerFrame || now.mFormatFlags!=r->captureFormat.mFormatFlags ||
       now.mBytesPerFrame!=r->captureFormat.mBytesPerFrame || now.mBitsPerChannel!=r->captureFormat.mBitsPerChannel)
        return kAudioUnitErr_FormatNotSupported;
    return noErr;
}
uint64_t dss_underruns(DSSRouter *r,unsigned lane) { return r && lane<3 ? atomic_load(&r->outputs[lane].underruns) : 0; }

int dss_self_test(void) {
    DSSRouter *r=dss_create(); if(!r) return 1;
    r->rate=48000; r->inputChannels=2; r->secondsPerTick=1e-9; r->clickLength=576;
    float *source=calloc(24000*2,sizeof(float));
    if(!source) { dss_destroy(r); return 2; }
    source[12000*2]=source[12000*2+1]=0.5f;
    publish(r,source,24000,1000000000);
    float out[2048*2];
    for(unsigned lane=0;lane<2;lane++) {
        Output *o=&r->outputs[lane]; o->rate=48000; o->channels=2;
        dss_delay(r,lane,lane?100:0);
        render(o,out,2048,1320000000); // A source 10560; B source 5760
        if(lane==0 && fabsf(out[1440*2]-0.5f)>0.001) { free(source); dss_destroy(r); return 3; }
        if(lane==1) for(unsigned i=0;i<4096;i++) if(out[i]!=0) { free(source); dss_destroy(r); return 4; }
    }
    Output *b=&r->outputs[1];
    b->ready=0;
    render(b,out,2048,1420000000); // Same impulse arrives 100ms later on B.
    if(fabsf(out[1440*2]-0.5f)>0.001) { free(source); dss_destroy(r); return 5; }
    // 44.1k output against 48k input, preserving elapsed time.
    b->ready=0; b->rate=44100;
    render(b,out,2048,1420000000);
    if(out[1323*2]<0.49f) { free(source); dss_destroy(r); return 6; }
    // Underflow is silence, including before the initial base delay.
    b->ready=0; render(b,out,2048,1000000000);
    for(unsigned i=0;i<4096;i++) if(out[i]!=0) { free(source); dss_destroy(r); return 7; }
    // Wrap history, then verify stereo interpolation reads the new timeline.
    memset(source,0,24000*2*sizeof(float));
    for(int i=0;i<50;i++) publish(r,source,24000,1500000000ULL+i*500000000ULL);
    if(r->written<=CAP) { free(source); dss_destroy(r); return 8; }
    source[12000*2]=0.4f; source[12000*2+1]=-0.2f;
    publish(r,source,24000,27000000000ULL);
    b->ready=0; b->rate=48000; b->channels=2;
    render(b,out,2048,27420000000ULL);
    if(fabsf(out[1440*2]-0.4f)>0.001 || fabsf(out[1440*2+1]+0.2f)>0.001) {
        free(source); dss_destroy(r); return 9;
    }
    b->ready=0; b->channels=1;
    render(b,out,2048,27420000000ULL);
    if(fabsf(out[1440]-0.1f)>0.001) { free(source); dss_destroy(r); return 10; }
    // Controller adjusts to a 100ppm clock error while remaining finite.
    double old=b->cursor;
    render(b,out,128,27462670833ULL);
    double consumed=b->cursor-old;
    if(!isfinite(consumed) || consumed<127.7 || consumed>128.3) { free(source); dss_destroy(r); return 11; }
    dss_delay(r,1,10000);
    if(atomic_load(&b->delay)!=1000) { free(source); dss_destroy(r); return 12; }
    dss_click(r); publish(r,source,24000,27500000000ULL);
    if(get(r,r->written-24000+10,0)==0) { free(source); dss_destroy(r); return 13; }
    // Gain must multiply per-lane and master levels, after delay and before output.
    dss_delay(r,1,100); b->channels=2; b->rate=48000;
    dss_volume(r,1,0.5); dss_master_volume(r,0.5);
    b->ready=0; b->currentGain=1;
    render(b,out,2048,27920000000ULL);
    if(fabsf(out[1440*2]-0.1f)>0.001 || fabsf(out[1440*2+1]+0.05f)>0.001) {
        free(source); dss_destroy(r); return 14;
    }
    if(value(atomic_load(&r->outputs[0].volume))!=1) { free(source); dss_destroy(r); return 15; }
    // A master mute reaches exact silence on both lanes, without touching their levels.
    dss_master_volume(r,0);
    for(unsigned lane=0;lane<2;lane++) {
        Output *o=&r->outputs[lane]; o->channels=2; o->rate=48000; o->ready=0;
        dss_delay(r,lane,100); o->currentGain=0.25f;
        render(o,out,2048,27920000000ULL);
        if(out[1440*2]!=0 || out[1440*2+1]!=0) { free(source); dss_destroy(r); return 16; }
    }
    // Per-lane mute leaves the other lane at its configured level.
    dss_master_volume(r,1); dss_volume(r,1,0); b->ready=0;
    render(b,out,2048,27920000000ULL);
    if(out[1440*2]!=0) { free(source); dss_destroy(r); return 17; }
    Output *a=&r->outputs[0]; a->ready=0;
    render(a,out,2048,27920000000ULL);
    if(fabsf(out[1440*2]-0.4f)>0.001) { free(source); dss_destroy(r); return 18; }
    // Volume changes ramp rather than jumping instantly.
    dss_volume(r,1,1); b->ready=0; b->currentGain=0;
    render(b,out,128,27920000000ULL);
    if(b->currentGain<=0 || b->currentGain>=0.5) { free(source); dss_destroy(r); return 19; }
    // Third lane has its own delay, rate and gain, and shares master control.
    Output *c=&r->outputs[2]; c->rate=48000; c->channels=2;
    dss_delay(r,2,200); dss_volume(r,2,0.25); dss_master_volume(r,0.5);
    c->ready=0; c->currentGain=1;
    render(c,out,2048,28020000000ULL);
    if(fabsf(out[1440*2]-0.05f)>0.001 || fabsf(out[1440*2+1]+0.025f)>0.001) {
        free(source); dss_destroy(r); return 20;
    }
    dss_master_volume(r,0); c->ready=0;
    render(c,out,2048,28020000000ULL);
    if(out[1440*2]!=0 || out[1440*2+1]!=0) { free(source); dss_destroy(r); return 21; }
    // Turning an output off must silence it without changing its remembered volume.
    dss_master_volume(r,1); dss_volume(r,2,0.25); dss_enabled(r,2,0); c->ready=0;
    render(c,out,2048,28020000000ULL);
    if(out[1440*2]!=0 || value(atomic_load(&c->volume))!=0.25f) { free(source); dss_destroy(r); return 26; }
    dss_enabled(r,2,1); c->ready=0;
    render(c,out,2048,28020000000ULL);
    if(fabsf(out[1440*2]-0.1f)>0.001) { free(source); dss_destroy(r); return 27; }
    // All lanes off must remain silent while capture and master volume stay active.
    for(unsigned lane=0;lane<3;lane++) {
        dss_enabled(r,lane,0); Output *o=&r->outputs[lane]; o->ready=0; o->currentGain=1;
        dss_delay(r,lane,200);
        render(o,out,2048,28020000000ULL);
        if(out[1440*2]!=0) { free(source); dss_destroy(r); return 28; }
    }
    // Reject duplicate C before attempting to access hardware.
    if(dss_start(r,2,3,3)!=kAudio_ParamError) { free(source); dss_destroy(r); return 22; }
    free(source); dss_destroy(r);
    // Exercise the real capture callback with synthetic planar and interleaved buffers.
    DSSRouter *capture=dss_create(); if(!capture) return 23;
    capture->rate=48000; capture->inputChannels=2; capture->clickLength=576;
    capture->captureFormat=(AudioStreamBasicDescription){ .mSampleRate=48000, .mChannelsPerFrame=2,
        .mFormatFlags=kAudioFormatFlagsNativeFloatPacked|kAudioFormatFlagIsNonInterleaved };
    float left[128], right[128], stereo[256];
    for(int i=0;i<128;i++) { left[i]=0.2f; right[i]=-0.3f; stereo[i*2]=0.4f; stereo[i*2+1]=-0.5f; }
    struct { UInt32 mNumberBuffers; AudioBuffer mBuffers[2]; } planar={2,{{1,sizeof(left),left},{1,sizeof(right),right}}};
    AudioTimeStamp stamp={ .mHostTime=1000000, .mFlags=kAudioTimeStampHostTimeValid };
    captureCallback(0,&stamp,(AudioBufferList *)&planar,&stamp,NULL,NULL,capture);
    if(dss_captured_frames(capture)!=128 || fabsf(get(capture,127,0)-0.2f)>0.001 || fabsf(get(capture,127,1)+0.3f)>0.001) {
        dss_destroy(capture); return 24;
    }
    capture->captureFormat.mFormatFlags=kAudioFormatFlagsNativeFloatPacked;
    AudioBufferList packed={1,{{2,sizeof(stereo),stereo}}};
    captureCallback(0,&stamp,&packed,&stamp,NULL,NULL,capture);
    if(dss_captured_frames(capture)!=256 || fabsf(get(capture,255,0)-0.4f)>0.001 || fabsf(get(capture,255,1)+0.5f)>0.001) {
        dss_destroy(capture); return 25;
    }
    dss_destroy(capture);
    // Calibration playback must suppress normal music, isolate the selected lane,
    // and never copy the separate microphone buffer to any speaker.
    DSSRouter *probe=dss_create(); if(!probe) return 29;
    probe->rate=48000; probe->inputChannels=2; probe->secondsPerTick=1e-9; probe->clickLength=576;
    float *music=calloc(24000*2,sizeof(float));
    probe->micSamples=calloc(128,sizeof(float));
    if(!music || !probe->micSamples) { free(music); dss_destroy(probe); return 30; }
    for(unsigned i=0;i<24000*2;i++) music[i]=0.25f;
    for(unsigned i=0;i<128;i++) probe->micSamples[i]=0.9f;
    publish(probe,music,24000,1000000000); free(music);
    atomic_store(&probe->calibrating,1); atomic_store(&probe->probeHost,1320000000);
    atomic_store(&probe->probeLane,1); atomic_store(&probe->probeAmplitude,bits(0.02f));
    AudioTimeStamp outputStamp={.mHostTime=1320000000,.mFlags=kAudioTimeStampHostTimeValid};
    AudioUnitRenderActionFlags flags=0;
    AudioBufferList destination={1,{{2,sizeof(out),out}}};
    for(unsigned lane=0;lane<2;lane++) {
        Output *o=&probe->outputs[lane]; o->rate=48000; o->channels=2; o->normalMix=0;
        outputCallback(o,&flags,&outputStamp,0,2048,&destination);
        if(lane==0) for(unsigned i=0;i<4096;i++) if(out[i]!=0) { dss_destroy(probe); return 31; }
        if(lane==1 && fabsf(out[2000]-(float)dss_probe_sample(1000.0/48000)*0.02f)>0.00001f) {
            dss_destroy(probe); return 32;
        }
    }
    dss_calibration_end(probe);
    outputCallback(&probe->outputs[1],&flags,&outputStamp,0,2048,&destination);
    if(fabsf(out[4094]-0.25f)>0.0001f) { dss_destroy(probe); return 33; }
    dss_destroy(probe); return 0;
}
