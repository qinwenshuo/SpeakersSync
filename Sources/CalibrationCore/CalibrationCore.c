#include "CalibrationCore.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#define PROBE_DURATION 0.180
#define PI 3.14159265358979323846
typedef struct { double r,i; } Complex;
double dss_probe_sample(double t) {
    if(t<0 || t>=PROBE_DURATION) return 0;
    double envelope=0.5-0.5*cos(2*PI*t/PROBE_DURATION);
    double phase=2*PI*(600*t+(5000-600)*t*t/(2*PROBE_DURATION));
    return envelope*sin(phase);
}
static void fft(Complex *a,size_t n,int inverse) {
    for(size_t i=1,j=0;i<n;i++) {
        size_t bit=n>>1;
        for(;j&bit;bit>>=1) j^=bit;
        j^=bit;
        if(i<j) { Complex tmp=a[i]; a[i]=a[j]; a[j]=tmp; }
    }
    for(size_t len=2;len<=n;len<<=1) {
        double angle=(inverse?2:-2)*PI/len;
        Complex root={cos(angle),sin(angle)};
        for(size_t i=0;i<n;i+=len) {
            Complex w={1,0};
            for(size_t j=0;j<len/2;j++) {
                Complex u=a[i+j], right=a[i+j+len/2];
                Complex v={right.r*w.r-right.i*w.i,right.r*w.i+right.i*w.r};
                a[i+j]=(Complex){u.r+v.r,u.i+v.i};
                a[i+j+len/2]=(Complex){u.r-v.r,u.i-v.i};
                w=(Complex){w.r*root.r-w.i*root.i,w.r*root.i+w.i*root.r};
            }
        }
    }
    if(inverse) for(size_t i=0;i<n;i++) { a[i].r/=n; a[i].i/=n; }
}
DSSProbeMeasurement dss_analyze_probe(const float *samples,size_t count,double rate,double offset) {
    DSSProbeMeasurement result={.status=1};
    if(!samples || !isfinite(rate) || rate<12000 || rate>192000 || count>(size_t)(rate*4.1) ||
       !isfinite(offset) || offset<0.10 || offset>1.5) return result;
    size_t m=(size_t)llround(PROBE_DURATION*rate);
    if(count<m+(size_t)(offset*rate)) return result;
    size_t n=1; while(n<count+m) n<<=1;
    Complex *a=calloc(n,sizeof(Complex)), *b=calloc(n,sizeof(Complex));
    double *energy=calloc(count+1,sizeof(double));
    if(!a || !b || !energy) { free(a); free(b); free(energy); return result; }
    double mean=0, peak=0, templateEnergy=0;
    for(size_t i=0;i<count;i++) {
        if(!isfinite(samples[i])) goto done;
        mean+=samples[i]; peak=fmax(peak,fabs(samples[i]));
    }
    mean/=count; result.peak=peak;
    if(peak>=0.97) { result.status=3; goto done; }
    for(size_t i=0;i<count;i++) {
        double x=samples[i]-mean; a[i].r=x; energy[i+1]=energy[i]+x*x;
    }
    for(size_t i=0;i<m;i++) { double x=dss_probe_sample(i/rate); b[m-1-i].r=x; templateEnergy+=x*x; }
    fft(a,n,0); fft(b,n,0);
    for(size_t i=0;i<n;i++) a[i]=(Complex){a[i].r*b[i].r-a[i].i*b[i].i,a[i].r*b[i].i+a[i].i*b[i].r};
    fft(a,n,1);
    size_t low=(size_t)fmax(0,(offset-0.08)*rate);
    size_t high=(size_t)fmin((double)(count-m),(offset+1.8)*rate);
    double best=0; size_t position=0;
    // Select a dominant absolute matched-filter peak; microphone polarity may be inverted.
    for(size_t lag=low;lag<=high;lag++) {
        double score=fabs(a[lag+m-1].r);
        if(score>best) { best=score; position=lag; }
    }
    double signalEnergy=energy[position+m]-energy[position];
    double norm=best/sqrt(fmax(1e-30,templateEnergy*signalEnergy));
    size_t noiseCount=(size_t)((offset-0.08)*rate);
    double noiseEnergy=energy[noiseCount]/fmax(1,(double)noiseCount);
    double measuredEnergy=signalEnergy/m;
    result.rms=sqrt(fmax(0,measuredEnergy-noiseEnergy));
    result.snr_db=10*log10(fmax(1e-20,measuredEnergy)/fmax(1e-20,noiseEnergy));
    result.correlation=fmin(1,norm);
    if(best<1e-9 || result.rms<1e-5 || norm<0.25 || result.snr_db<12) { result.status=2; goto done; }
    // Widely separated competing peaks indicate an echo/ambiguous arrival; refuse to guess.
    double second=0;
    size_t separation=(size_t)(0.003*rate);
    for(size_t lag=low;lag<=high;lag++) {
        if(lag+separation<position || lag>position+separation) second=fmax(second,fabs(a[lag+m-1].r));
    }
    if(second>best*0.70) { result.status=4; goto done; }
    double fraction=0;
    if(position>low && position<high) {
        double y0=fabs(a[position+m-2].r), y1=best, y2=fabs(a[position+m].r);
        double denominator=y0-2*y1+y2;
        if(fabs(denominator)>1e-20) fraction=fmax(-0.5,fmin(0.5,0.5*(y0-y2)/denominator));
    }
    result.latency_ms=(((double)position+fraction)/rate-offset)*1000;
    result.status=0;
done:
    free(a); free(b); free(energy); return result;
}
int dss_calibration_analysis_self_test(void) {
    double rate=48000, offset=0.45, latency=0.173;
    size_t count=(size_t)(rate*3);
    float *x=calloc(count,sizeof(float)); if(!x) return 1;
    uint32_t state=17;
    for(size_t i=0;i<count;i++) {
        state=state*1664525+1013904223;
        double noise=((double)(state>>8)/16777216.0-0.5)*0.0002;
        x[i]=(float)(-0.08*dss_probe_sample(i/rate-offset-latency)+noise);
    }
    DSSProbeMeasurement r=dss_analyze_probe(x,count,rate,offset);
    if(r.status || fabs(r.latency_ms-173)>0.1 || r.snr_db<20 || r.correlation<0.9) { free(x); return 2; }
    // Quiet echo should not move the direct peak.
    for(size_t i=0;i<count;i++) x[i]+=(float)(0.02*dss_probe_sample(i/rate-offset-latency-0.025));
    r=dss_analyze_probe(x,count,rate,offset);
    if(r.status || fabs(r.latency_ms-173)>0.1) { free(x); return 3; }
    for(size_t i=0;i<count;i++) x[i]=(float)(0.08*dss_probe_sample(i/rate-offset-latency)+0.075*dss_probe_sample(i/rate-offset-latency-0.035));
    if(dss_analyze_probe(x,count,rate,offset).status!=4) { free(x); return 4; }
    memset(x,0,count*sizeof(float));
    if(dss_analyze_probe(x,count,rate,offset).status!=2) { free(x); return 5; }
    x[10]=1;
    if(dss_analyze_probe(x,count,rate,offset).status!=3) { free(x); return 6; }
    free(x);
    // A second device sample rate and fractional-frame delay must also work.
    rate=44100; count=(size_t)(rate*3); x=calloc(count,sizeof(float)); if(!x) return 7;
    for(size_t i=0;i<count;i++) x[i]=(float)(0.03*dss_probe_sample(i/rate-offset-0.2473));
    r=dss_analyze_probe(x,count,rate,offset); free(x);
    if(r.status || fabs(r.latency_ms-247.3)>0.1) return 8;
    return 0;
}
