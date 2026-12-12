import SwiftUI
import AppKit
import ServiceManagement
import DSP
import AVFoundation
import CoreAudio

struct SpeakerLane: Identifiable {
    let id: Int
    var uid: String?
    var deviceID: UInt32 = 0
    var deviceName = ""
    var name: String { deviceName.isEmpty ? L("No device selected", "未选择设备") : deviceName }
    var issue: String?
    var enabled: Bool
    var volume: Double
    var delay: Double
    var title: String { "Speaker " + ["A", "B", "C"][id] }
}

@MainActor
final class RouterModel: ObservableObject {
    @Published var language = AppLanguage.current { didSet {
        AppLanguage.current = language
        if !calibrating { calibrationMessage = calibrationReview.isEmpty ? Self.calibrationHint : Self.calibrationDone }
        for index in lanes.indices { lanes[index].issue = nil }
        reconcile(force: true)
    } }
    private static var calibrationHint: String { L("Put your Mac or a wired microphone where you listen, and keep the room quiet.", "把 Mac 或有线麦克风放在听音位置，保持安静。") }
    private static var calibrationDone: String { L("Done. Nothing has changed yet. Review the suggestions, then apply or discard them.", "测量完成，原设置尚未改变。请查看建议值，再选择应用或放弃。") }
    @Published private(set) var devices: [AudioDevice] = []
    @Published private(set) var systemOutput: UInt32 = 0
    @Published private(set) var lanes: [SpeakerLane] = []
    @Published var masterVolume: Double = 1 { didSet {
        if calibrating { cancelCalibration(L("Calibration was canceled because the volume changed.", "总音量已改变，已取消校准。")) }
        if !adoptingSystemVolume { systemMuted = false; HardwareVolume.unmute(systemOutput) }
        pushMaster(includeSystemOutput: !adoptingSystemVolume)
        updateGains(); UserDefaults.standard.set(masterVolume, forKey: "masterVolume")
    } }
    @Published private(set) var systemMuted = false
    private var adoptingSystemVolume = false
    private var tracker = SystemVolumeTracker()
    private var trackedOutput: UInt32 = 0
    private var hardwareLanes: Set<UInt32> = []
    private var connectedAt: [UInt32: Date] = [:]
    private var volumeListener: AudioObjectPropertyListenerBlock?
    @Published private(set) var running = false
    @Published private(set) var starting = false
    @Published private(set) var status = L("Getting ready…", "正在准备自动播放…")
    @Published private(set) var diagnostics = ""
    @Published private(set) var loginEnabled = false
    @Published private(set) var calibrating = false
    @Published private(set) var calibrationProgress = 0.0
    @Published private(set) var calibrationMessage = RouterModel.calibrationHint
    @Published private(set) var calibrationReview: [CalibrationSuggestion] = []
    @Published private(set) var canUndoCalibration = false
    @Published var calibrationMicID: UInt32 = 0
    private var calibrationTask: Task<Void, Never>?
    private var calibrationDevices: [AudioDevice] = []
    private var calibrationUndo: [CalibrationSuggestion] = []
    private var calibrationCancelMessage = L("Calibration canceled. Your settings haven't changed.", "已取消校准，原设置保持不变。")
    private var router: OpaquePointer?
    private var monitor: Timer?
    private var controlsWindow: NSWindow?
    private var activated = false
    private var sleeping = false
    private var exiting = false
    private var nextAttempt = Date.distantPast
    private var laneAttempts = Array(repeating: Date.distantPast, count: 3)
    private var engineIDs: [UInt32] = [0, 0, 0]
    private var engineDevices: [AudioDevice?] = [nil, nil, nil]
    private var sourceDevice: AudioDevice?
    private let keys = ["a", "b", "c"]
    var calibrationMicrophones: [AudioDevice] { devices.filter { $0.isCalibrationMicrophone } }
    var canCalibrate: Bool {
        running && !calibrating && activeCount >= 2 && masterVolume > 0 &&
        calibrationMicrophones.contains { $0.id == calibrationMicID }
    }
    var outputs: [AudioDevice] { devices.filter { $0.isUsableOutput } }
    var activeCount: Int { lanes.filter { $0.enabled && $0.deviceID != 0 && engineIDs[$0.id] == $0.deviceID }.count }
    var setupIssue: String? {
        guard lanes.count == 3 else { return nil }
        return RoutingPolicy.issue(devices: devices, a: lanes[0].deviceID, b: lanes[1].deviceID,
                                   c: lanes[2].deviceID, systemOutput: systemOutput)
    }
    init() {
        router = dss_create()
        let defaults = UserDefaults.standard
        let savedMaster = defaults.object(forKey: "masterVolume") as? Double ?? 1
        masterVolume = Self.clamped(savedMaster, maximum: 1)
        let volumeKeys = ["volumeA", "volumeB", "volumeC"]
        let a = defaults.string(forKey: "a"), b = defaults.string(forKey: "b")
        let pairKey = a.flatMap { first in b.map { "delays." + Data((first + "\n" + $0).utf8).base64EncodedString() } }
        let legacyPair = pairKey.flatMap { defaults.array(forKey: $0) as? [Double] } ?? []
        lanes = (0..<3).map { index in
            let uid = defaults.string(forKey: keys[index])
            let enabled = defaults.object(forKey: "live.enabled.\(index)") as? Bool ?? (uid != nil)
            let volume = defaults.object(forKey: volumeKeys[index]) as? Double ?? 1
            var delay = index < legacyPair.count ? legacyPair[index] : 0
            if index == 2, let uid { delay = defaults.double(forKey: "delayC." + Data(uid.utf8).base64EncodedString()) }
            if let uid, let saved = defaults.object(forKey: Self.delayKey(index, uid)) as? Double { delay = saved }
            return SpeakerLane(id: index, uid: uid, enabled: enabled,
                               volume: Self.clamped(volume, maximum: 1), delay: Self.clamped(delay, maximum: 1000))
        }
        loginEnabled = SMAppService.mainApp.status == .enabled
        refreshDevices()
        // A first install starts on the existing system output. Saved selections always win.
        if !defaults.bool(forKey: "liveConfigured"), lanes.allSatisfy({ $0.uid == nil }),
           let device = outputs.first(where: { $0.id == systemOutput }) {
            lanes[0].uid = device.uid; lanes[0].deviceID = device.id; lanes[0].deviceName = device.name; lanes[0].enabled = true
            saveLane(0)
        }
        defaults.set(true, forKey: "liveConfigured")
        if !defaults.bool(forKey: "volumeTaper") {
            // v0.7 stored linear gain; keep the same loudness and balance on the new curve.
            for index in lanes.indices { lanes[index].volume = VolumePolicy.slider(lanes[index].volume); saveLane(index) }
            defaults.set(true, forKey: "volumeTaper")
        }
        // Start from what the Mac is set to now. The saved value is only a ceiling when the
        // system output has no volume, so launching can never make a speaker jump louder.
        let current = HardwareVolume.read(systemOutput)
            ?? lanes.compactMap { HardwareVolume.read($0.deviceID) }.min().map { min($0, masterVolume) }
        adoptingSystemVolume = true
        if let current { masterVolume = current }
        adoptingSystemVolume = false
        systemMuted = HardwareVolume.muted(systemOutput)
        watchSystemVolume()
        updateGains()
        monitor = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        if let monitor { RunLoop.main.add(monitor, forMode: .common) }
    }
    deinit { monitor?.invalidate(); if let router { dss_destroy(router) } }
    private static func clamped(_ value: Double, maximum: Double) -> Double {
        value.isFinite ? min(maximum, max(0, value)) : 0
    }
    private static func delayKey(_ index: Int, _ uid: String) -> String {
        "live.delay.\(index)." + Data(uid.utf8).base64EncodedString()
    }
    private func saveLane(_ index: Int) {
        let lane = lanes[index], defaults = UserDefaults.standard
        if let uid = lane.uid {
            defaults.set(uid, forKey: keys[index])
            defaults.set(lane.delay, forKey: Self.delayKey(index, uid))
        } else { defaults.removeObject(forKey: keys[index]) }
        defaults.set(lane.enabled, forKey: "live.enabled.\(index)")
        defaults.set(lane.volume, forKey: ["volumeA", "volumeB", "volumeC"][index])
    }
    private func updateGains() {
        guard let router else { return }
        dss_master_volume(router, masterVolume > 0 && !systemMuted ? 1 : 0)
        for lane in lanes {
            dss_volume(router, UInt32(lane.id), VolumePolicy.laneGain(volume: lane.volume, master: masterVolume,
                muted: systemMuted, hardware: hardwareLanes.contains(lane.deviceID)))
            dss_delay(router, UInt32(lane.id), lane.delay)
            dss_enabled(router, UInt32(lane.id), lane.enabled && lane.deviceID != 0 ? 1 : 0)
        }
    }
    /// Applies the master to one speaker's own volume. Returns with the lane marked as
    /// software-controlled when the device has no settable volume.
    private func pushMaster(to id: UInt32) {
        if HardwareVolume.write(id, masterVolume) { hardwareLanes.insert(id) } else { hardwareLanes.remove(id) }
        if id == systemOutput { tracker.wrote(id) } else { HardwareVolume.unmute(id) }
    }
    private func pushMaster(includeSystemOutput: Bool) {
        guard activated, !exiting else { return }
        for lane in lanes where lane.enabled && lane.deviceID != 0 && lane.deviceID != systemOutput { pushMaster(to: lane.deviceID) }
        if includeSystemOutput { pushMaster(to: systemOutput) }
    }
    /// Follows the default output: the volume keys only ever change that one device.
    private func watchSystemVolume() {
        guard trackedOutput != systemOutput else { return }
        var volume = HardwareVolume.volumeAddress, mute = HardwareVolume.muteAddress
        if let old = volumeListener, trackedOutput != 0 {
            AudioObjectRemovePropertyListenerBlock(trackedOutput, &volume, .main, old)
            AudioObjectRemovePropertyListenerBlock(trackedOutput, &mute, .main, old)
        }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.followSystemVolume() }
        }
        trackedOutput = systemOutput; volumeListener = listener
        tracker.wrote(systemOutput)
        guard systemOutput != 0 else { return }
        if HardwareVolume.read(systemOutput) != nil { hardwareLanes.insert(systemOutput) } else { hardwareLanes.remove(systemOutput) }
        AudioObjectAddPropertyListenerBlock(systemOutput, &volume, .main, listener)
        AudioObjectAddPropertyListenerBlock(systemOutput, &mute, .main, listener)
    }
    private func followSystemVolume() {
        guard activated, !sleeping, !exiting, trackedOutput == systemOutput else { return }
        let muted = HardwareVolume.muted(systemOutput)
        if muted != systemMuted {
            if calibrating { cancelCalibration(L("Calibration was canceled because mute was switched on or off.", "系统静音状态已改变，已取消校准。")) }
            systemMuted = muted; updateGains()
        }
        guard let level = HardwareVolume.read(systemOutput),
              let changed = tracker.observe(systemOutput, level, master: masterVolume) else { return }
        adoptingSystemVolume = true; masterVolume = changed; adoptingSystemVolume = false
    }
    func setVolume(_ index: Int, _ value: Double) {
        guard !calibrating else { return }
        invalidateCalibration()
        lanes[index].volume = Self.clamped(value, maximum: 1); saveLane(index); updateGains()
    }
    func setDelay(_ index: Int, _ value: Double) {
        guard !calibrating else { return }
        invalidateCalibration()
        lanes[index].delay = Self.clamped(value, maximum: 1000); saveLane(index); updateGains()
    }
    func setEnabled(_ index: Int, _ enabled: Bool) {
        guard !calibrating else { return }
        invalidateCalibration()
        if enabled && lanes[index].uid == nil {
            let used = Set(lanes.filter { $0.id != index }.compactMap(\.uid))
            let candidate = outputs.first { $0.id == systemOutput && !used.contains($0.uid) }
                ?? outputs.first { !used.contains($0.uid) }
            if let candidate { assignDevice(index, candidate) }
        }
        lanes[index].enabled = enabled; saveLane(index)
        // The master may have moved while this lane was off but still connected.
        let id = lanes[index].deviceID
        if enabled && id != 0 && id != systemOutput { pushMaster(to: id) }
        updateGains()
        reconcile(force: true)
    }
    func setDevice(_ index: Int, _ id: UInt32) {
        guard !calibrating else { return }
        invalidateCalibration()
        lanes[index].issue = nil
        if id == 0 {
            lanes[index].uid = nil; lanes[index].deviceID = 0; lanes[index].deviceName = ""; lanes[index].enabled = false
        } else if let device = outputs.first(where: { $0.id == id }) {
            guard !lanes.contains(where: { $0.id != index && $0.uid == device.uid }) else {
                status = L("That device is already used by another speaker. Choose a different one.", "这个设备已分配给另一路，请选择其他音响。"); return
            }
            assignDevice(index, device)
            lanes[index].enabled = true
        }
        saveLane(index); updateGains(); reconcile(force: true)
    }
    private func assignDevice(_ index: Int, _ device: AudioDevice) {
        let saved = UserDefaults.standard.double(forKey: Self.delayKey(index, device.uid))
        lanes[index].uid = device.uid; lanes[index].deviceID = device.id; lanes[index].deviceName = device.name
        lanes[index].delay = Self.clamped(saved, maximum: 1000)
    }
    private func refreshDevices() {
        let fresh = DeviceCatalog.all()
        if devices != fresh { devices = fresh }
        if !calibrating && !calibrationMicrophones.contains(where: { $0.id == calibrationMicID }) {
            calibrationMicID = calibrationMicrophones.first(where: { $0.transport == kAudioDeviceTransportTypeBuiltIn })?.id
                ?? calibrationMicrophones.first?.id ?? 0
        }
        let current = DeviceCatalog.defaultOutput()
        if current != systemOutput { systemOutput = current }
        for index in lanes.indices {
            let device = outputs.first { $0.uid == lanes[index].uid }
            if lanes[index].deviceID != (device?.id ?? 0) { lanes[index].deviceID = device?.id ?? 0 }
            if let device, lanes[index].deviceName != device.name { lanes[index].deviceName = device.name }
        }
    }
    func begin() { activated = true; pushMaster(includeSystemOutput: false); reconcile(force: true) }
    func refresh() { reconcile(force: true) }
    func suspend() { cancelCalibration(L("Calibration was canceled because the Mac went to sleep.", "电脑休眠，已取消校准。")); sleeping = true; stopEngine(); status = L("Sleeping. Playback resumes when the Mac wakes.", "休眠中，唤醒后自动恢复。") }
    func wake() { sleeping = false; reconcile(force: true) }
    func shutdown() { cancelCalibration(L("The app quit.", "App 已退出。")); exiting = true; stopEngine() }
    private func stopEngine() {
        if let router { dss_stop(router) }
        running = false; engineIDs = [0, 0, 0]; engineDevices = [nil, nil, nil]; sourceDevice = nil
        diagnostics = ""
    }
    private func reconcile(force: Bool = false) {
        guard activated, !sleeping, !exiting, !starting, let router else { return }
        refreshDevices()
        if trackedOutput != systemOutput {
            // macOS switched output, often to a newly connected speaker. Keep the current
            // master instead of adopting that device's remembered, possibly much louder, level.
            watchSystemVolume()
            systemMuted = HardwareVolume.muted(systemOutput)
            if !calibrating { pushMaster(to: systemOutput) }
        }
        followSystemVolume()
        if calibrating {
            let changed = calibrationDevices.contains { before in
                !devices.contains { $0.id == before.id && $0.uid == before.uid && $0.rate == before.rate &&
                    $0.inputs == before.inputs && $0.outputs == before.outputs }
            }
            if changed || systemOutput != sourceDevice?.id || dss_fault(router) != noErr {
                cancelCalibration(L("Calibration was canceled because a device changed. Please try again.", "设备或格式发生变化，已取消校准，请重新测量。"))
            }
            return
        }
        if let issue = setupIssue { stopEngine(); status = issue; return }
        if force { nextAttempt = .distantPast; laneAttempts = Array(repeating: .distantPast, count: 3) }
        let currentSource = devices.first { $0.id == systemOutput }
        if running && (sourceDevice?.id != currentSource?.id || sourceDevice?.uid != currentSource?.uid || sourceDevice?.rate != currentSource?.rate || dss_fault(router) != noErr) {
            invalidateCalibration()
            stopEngine()
        }
        updateGains()
        let desired = lanes.map(\.deviceID)
        if !running {
            guard Date() >= nextAttempt else { return }
            starting = true
            // Bootstrap only with the stable system device, kept silent. Add other
            // hardware independently so one unavailable Bluetooth output cannot block the rest.
            let launchIDs: [UInt32] = [systemOutput, 0, 0]
            dss_enabled(router, 0, 0)
            let result = dss_start(router, launchIDs[0], launchIDs[1], launchIDs[2])
            starting = false
            guard result == noErr else {
                nextAttempt = Date().addingTimeInterval(15)
                status = L("Can't capture system audio yet (\(Self.errorText(result))). Allow system audio recording; the app retries automatically, or click Refresh Devices.", "系统声音尚未接管（\(Self.errorText(result))）。请允许系统音频录制；授权后会自动重试，也可点击刷新。")
                return
            }
            running = true; engineIDs = launchIDs; sourceDevice = currentSource
            engineDevices = launchIDs.map { id in devices.first { $0.id == id } }
        }
        // Disconnect old lanes before adding new ones; the shared tap and other outputs stay active.
        for index in lanes.indices {
            let wanted = devices.first { $0.id == desired[index] }
            let formatChanged = engineDevices[index]?.uid != wanted?.uid || engineDevices[index]?.rate != wanted?.rate || engineDevices[index]?.outputs != wanted?.outputs
            if engineIDs[index] != 0 && (engineIDs[index] != desired[index] || formatChanged) {
                invalidateCalibration()
                _ = dss_set_output(router, UInt32(index), 0)
                engineIDs[index] = 0; engineDevices[index] = nil
            }
        }
        var laneError: String?
        for index in lanes.indices where lanes[index].enabled && desired[index] != 0 && engineIDs[index] == 0 {
            guard Date() >= laneAttempts[index] else { continue }
            // Set the speaker's own level before any sound reaches it.
            if desired[index] != systemOutput { pushMaster(to: desired[index]) }
            connectedAt[desired[index]] = Date()
            updateGains()
            let result = dss_set_output(router, UInt32(index), desired[index])
            if result == noErr {
                lanes[index].issue = nil
                engineIDs[index] = desired[index]
                engineDevices[index] = devices.first { $0.id == desired[index] }
            } else {
                laneAttempts[index] = Date().addingTimeInterval(5)
                let message = L("\(lanes[index].title) isn't available (\(Self.errorText(result))). The others keep playing, and the app will retry.", "\(lanes[index].title) 暂不可用（\(Self.errorText(result))），其他输出继续，后台会重试。")
                lanes[index].issue = message; laneError = message
            }
        }
        // Bluetooth speakers may restore their own level shortly after connecting.
        // Later changes made with a speaker's own buttons are left alone.
        for (id, date) in connectedAt {
            if Date().timeIntervalSince(date) > 5 { connectedAt[id] = nil }
            else if id != systemOutput, let level = HardwareVolume.read(id), abs(level - masterVolume) > 0.04 { pushMaster(to: id) }
        }
        updateGains()
        if let laneError { status = laneError }
        else if activeCount > 0 { status = L("Playing on \(activeCount) \(activeCount == 1 ? "speaker" : "speakers")", "正在 \(activeCount) 台音响上播放") }
        else if lanes.contains(where: { $0.enabled }) { status = L("Waiting for a speaker to connect", "等待已开启的音响连接 · 当前无输出") }
        else { status = L("All speakers are off, so your Mac is silent", "所有音响已关闭，当前静音") }
        let capture = dss_captured_frames(router) == 0 ? L("Waiting for system audio", "等待系统音频") : (dss_input_peak(router) > 0.00001 ? L("Receiving sound", "输入有声音") : L("No sound playing", "输入静音"))
        diagnostics = capture + L(" · Dropouts A: \(dss_underruns(router, 0))  B: \(dss_underruns(router, 1))  C: \(dss_underruns(router, 2))", " · 缺帧 A: \(dss_underruns(router, 0))  B: \(dss_underruns(router, 1))  C: \(dss_underruns(router, 2))")
    }
    private func poll() {
        let enabled = SMAppService.mainApp.status == .enabled
        if enabled != loginEnabled { loginEnabled = enabled }
        reconcile()
    }
    func testClick() { if running, let router { dss_click(router) } }
    func setLoginEnabled(_ enabled: Bool) {
        let path = Bundle.main.bundleURL.path
        guard !enabled || path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/") else {
            status = L("Move the app to your Applications folder before turning on Open at Login.", "请先将 App 移到“应用程序”文件夹，再开启登录时启动。"); return
        }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            if enabled && !loginEnabled { status = L("Allow the app in System Settings → General → Login Items.", "请在系统设置 → 通用 → 登录项中允许本 App。") }
        } catch { status = L("Couldn't change Open at Login: \(error.localizedDescription)", "登录启动设置失败：\(error.localizedDescription)") }
    }
    func showControls() {
        if controlsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "SpeakersSync"; window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ContentView(model: self)); window.center(); controlsWindow = window
        }
        controlsWindow?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private func invalidateCalibration() {
        if !calibrationReview.isEmpty || canUndoCalibration {
            calibrationMessage = L("Settings changed. You can calibrate again.", "设置已更改，可重新校准。")
        }
        calibrationReview = []; calibrationUndo = []; canUndoCalibration = false
    }
    func startCalibration() {
        guard canCalibrate, let router else {
            calibrationMessage = L("Connect and turn on at least two speakers, choose a built-in or wired microphone, and turn the volume up from zero.", "请先连接并开启至少两路输出，选择内置或有线麦克风，并将总音量设为非零。"); return
        }
        let selected = lanes.filter { $0.enabled && $0.deviceID != 0 && engineIDs[$0.id] == $0.deviceID }
        let quietest = selected.map { VolumePolicy.laneGain(volume: $0.volume, master: masterVolume, muted: systemMuted,
                                                            hardware: hardwareLanes.contains($0.deviceID)) }.min() ?? 0
        let amplitude = min(0.04, quietest * 0.10)
        guard amplitude >= 0.001 else { calibrationMessage = L("The volume is too low to measure. Turn it up and try again.", "当前音量太低，无法测量。请确认各路与总音量非零后重试。"); return }
        invalidateCalibration()
        let microphone = calibrationMicID
        calibrationDevices = ([microphone, systemOutput] + selected.map(\.deviceID)).compactMap { id in devices.first { $0.id == id } }
        let speakers = selected.compactMap { lane -> CalibrationSpeaker? in
            guard let uid = lane.uid else { return nil }
            return CalibrationSpeaker(id: lane.id, uid: uid, name: lane.name, oldVolume: VolumePolicy.gain(lane.volume), oldDelay: lane.delay)
        }
        calibrating = true; calibrationProgress = 0
        calibrationCancelMessage = L("Calibration canceled. Your settings haven't changed.", "已取消校准，原设置保持不变。")
        calibrationMessage = L("Waiting for microphone access. Quiet test sounds will play next.", "等待麦克风授权；接下来会依次播放低音量测试音。")
        calibrationTask = Task { [weak self] in
            guard let self else { return }
            await self.measureCalibration(router: router, microphone: microphone, amplitude: amplitude, speakers: speakers)
        }
    }
    private func measureCalibration(router: OpaquePointer, microphone: UInt32, amplitude: Double, speakers original: [CalibrationSpeaker]) async {
        defer {
            dss_calibration_end(router)
            calibrating = false; calibrationTask = nil; calibrationDevices = []
            updateGains(); reconcile(force: true)
        }
        do {
            let granted: Bool
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .audio)
            default: granted = false
            }
            try Task.checkCancellation()
            guard granted else { throw CalibrationIssue(message: L("Allow the app in System Settings → Privacy & Security → Microphone. The microphone is used only while calibrating.", "请在系统设置 → 隐私与安全性 → 麦克风中允许本 App。仅校准期间使用麦克风。")) }
            let begin = dss_calibration_begin(router, microphone)
            guard begin == noErr else { throw CalibrationIssue(message: L("Couldn't start the microphone: \(Self.errorText(begin)). Check that it's connected and not in use by another app.", "麦克风启动失败：\(Self.errorText(begin))。请检查麦克风连接或是否被独占。")) }
            // Let music fade and room reverberation settle before opening the first recording.
            try await Task.sleep(nanoseconds: 500_000_000)
            try Task.checkCancellation()
            var speakers = original
            let total = speakers.count * 3
            var completed = 0
            for index in speakers.indices {
                for attempt in 0..<3 {
                    try Task.checkCancellation()
                    calibrationMessage = L("Measuring \(speakers[index].name), \(attempt+1) of 3. Please keep quiet (\(completed+1)/\(total))", "测量 \(speakers[index].name) · 第 \(attempt+1)/3 次，请保持安静（\(completed+1)/\(total)）")
                    let started = dss_calibration_trial(router, UInt32(speakers[index].id), amplitude)
                    guard started == noErr else { throw CalibrationIssue(message: L("Couldn't play the test sound: \(Self.errorText(started)).", "测试音启动失败：\(Self.errorText(started))。")) }
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    try Task.checkCancellation()
                    guard dss_calibration_fault(router) == noErr,
                          let pointer = dss_calibration_end_trial(router) else {
                        throw CalibrationIssue(message: L("The microphone recording was interrupted. Check its permission and connection, then try again.", "麦克风没有收到稳定录音，请检查权限、连接和系统负载后重测。"))
                    }
                    let recording = CalibrationRecording(pointer)
                    let measurement = await Task.detached(priority: .userInitiated) { recording.analyze() }.value
                    try Task.checkCancellation()
                    guard measurement.status == 0 else {
                        let reason: String
                        switch measurement.status {
                        case 2: reason = L("The test sound was too quiet or the room too noisy. Move the microphone closer and keep quiet.", "测试音太弱或环境太吵，请缩短麦克风距离并保持安静。")
                        case 3: reason = L("The recording was distorted. Turn the speaker down and try again.", "麦克风录音失真，请降低音响本体音量后重测。")
                        case 4: reason = L("Strong echoes made the result unreliable. Move the microphone and try again.", "有较强反射或多个到达峰，无法可靠判断，请移动麦克风后重测。")
                        default: reason = L("The recording timing was unstable. Please try again.", "录音长度或时间基准不稳定，请重测。")
                        }
                        throw CalibrationIssue(message: "\(speakers[index].name)：\(reason)")
                    }
                    speakers[index].readings.append(measurement.reading)
                    completed += 1; calibrationProgress = Double(completed)/Double(total)
                }
            }
            // The planner works in linear gain; sliders use the tapered scale.
            calibrationReview = try CalibrationPlanner.suggestions(speakers).map {
                CalibrationSuggestion(id: $0.id, uid: $0.uid, name: $0.name, arrivalMS: $0.arrivalMS,
                    oldDelay: $0.oldDelay, newDelay: $0.newDelay, oldVolume: VolumePolicy.slider($0.oldVolume),
                    newVolume: VolumePolicy.slider($0.newVolume), snrDB: $0.snrDB)
            }
            calibrationMessage = Self.calibrationDone
        } catch is CancellationError {
            calibrationMessage = calibrationCancelMessage
        } catch {
            calibrationMessage = error.localizedDescription + L(" Your settings haven't changed.", " 原设置保持不变。")
        }
    }
    func cancelCalibration(_ message: String = L("Calibration canceled. Your settings haven't changed.", "已取消校准，原设置保持不变。")) {
        guard calibrating else { return }
        calibrationCancelMessage = message; calibrationTask?.cancel()
        if let router { dss_calibration_end(router) }
    }
    func applyCalibration() {
        guard !calibrating, !calibrationReview.isEmpty else { return }
        guard calibrationReview.allSatisfy({ suggestion in
            lanes[suggestion.id].uid == suggestion.uid && lanes[suggestion.id].enabled && lanes[suggestion.id].deviceID != 0
        }) else { invalidateCalibration(); calibrationMessage = L("A device changed. Please calibrate again.", "设备已改变，请重新校准。"); return }
        let plan = calibrationReview
        for item in plan {
            lanes[item.id].delay = item.newDelay; lanes[item.id].volume = item.newVolume; saveLane(item.id)
        }
        calibrationUndo = plan; canUndoCalibration = true; calibrationReview = []
        updateGains(); calibrationMessage = L("Calibration applied. You can undo it to restore the previous settings.", "已应用校准，可点击撤销恢复之前的音量和延迟。")
    }
    func discardCalibration() { calibrationReview = []; calibrationMessage = L("Suggestions discarded. Your settings haven't changed.", "已放弃建议，原设置保持不变。") }
    func undoCalibration() {
        guard !calibrating, canUndoCalibration,
              calibrationUndo.allSatisfy({ lanes[$0.id].uid == $0.uid }) else { return }
        for item in calibrationUndo {
            lanes[item.id].delay = item.oldDelay; lanes[item.id].volume = item.oldVolume; saveLane(item.id)
        }
        updateGains(); calibrationUndo = []; canUndoCalibration = false
        calibrationMessage = L("Previous volume and delay restored.", "已恢复校准前的音量和延迟。")
    }
    private static func errorText(_ status: OSStatus) -> String {
        let u = UInt32(bitPattern: status)
        let bytes = [UInt8((u >> 24) & 255), UInt8((u >> 16) & 255), UInt8((u >> 8) & 255), UInt8(u & 255)]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }), let text = String(bytes: bytes, encoding: .ascii) { return "\(status) ('\(text)')" }
        return "OSStatus \(status)"
    }
}

private struct CalibrationProbeResult: Sendable {
    let status: Int
    let reading: CalibrationReading
}
private final class CalibrationRecording: @unchecked Sendable {
    private let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { dss_calibration_recording_destroy(pointer) }
    func analyze() -> CalibrationProbeResult {
        let result = dss_calibration_analyze(pointer)
        return CalibrationProbeResult(status: Int(result.status), reading: CalibrationReading(
            latencyMS: result.latency_ms, rms: result.rms, snrDB: result.snr_db, correlation: result.correlation))
    }
}
