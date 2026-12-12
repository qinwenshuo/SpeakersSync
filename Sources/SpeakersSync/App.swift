import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = RouterModel()
    private var observers: [NSObjectProtocol] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.model.suspend() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.model.wake() }
        })
        model.begin()
        if !UserDefaults.standard.bool(forKey: "liveSetupSeen") {
            model.showControls(); UserDefaults.standard.set(true, forKey: "liveSetupSeen")
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { model.showControls(); return true }
    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    deinit { for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) } }
}

@main
struct SpeakersSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        MenuBarExtra { MenuPanel(model: delegate.model) } label: { MenuIcon(model: delegate.model) }
            .menuBarExtraStyle(.window)
    }
}

struct MenuIcon: View {
    @ObservedObject var model: RouterModel
    var body: some View {
        Label("SpeakersSync", systemImage: model.calibrating ? "waveform" : (model.running && model.activeCount > 0 ? "speaker.wave.2.fill" : "speaker.slash"))
    }
}

struct MenuPanel: View {
    @ObservedObject var model: RouterModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SpeakersSync · v0.9").font(.headline)
            Button(L("Open Control Panel", "打开控制面板")) { model.showControls() }
            ForEach(model.lanes) { lane in
                Toggle(lane.title + " · " + lane.name, isOn: Binding(
                    get: { model.lanes[lane.id].enabled }, set: { model.setEnabled(lane.id, $0) }))
                    .toggleStyle(.switch).disabled(model.calibrating)
            }
            if model.calibrating {
                ProgressView(value: model.calibrationProgress)
                Text(model.calibrationMessage).font(.caption)
                Button(L("Cancel Calibration", "取消校准")) { model.cancelCalibration() }
            }
            HStack {
                Text(L("Volume", "总音量"))
                Slider(value: $model.masterVolume, in: 0...1, step: 0.01)
                Text("\(Int((model.masterVolume*100).rounded()))%")
                    .monospacedDigit().frame(width: 42)
            }
            .disabled(model.calibrating)
            Button(L("Mute All", "全部静音")) { model.masterVolume = 0 }
            Toggle(L("Open at Login", "登录时启动"), isOn: Binding(get: { model.loginEnabled }, set: { model.setLoginEnabled($0) }))
            Text(model.status).font(.caption).fixedSize(horizontal: false, vertical: true)
            Divider()
            Button(L("Quit and Restore Normal Playback", "退出并恢复普通播放")) { model.shutdown(); NSApp.terminate(nil) }
        }.padding(16).frame(width: 360)
    }
}

struct ContentView: View {
    @ObservedObject var model: RouterModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading) {
                        Text("SpeakersSync").font(.title2.bold())
                        Text(L("v0.9 · Play on several speakers in sync", "v0.9 · 多台音响同步播放")).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L("Refresh Devices", "刷新设备")) { model.refresh() }.disabled(model.calibrating)
                }
                Text(L("Your Mac's sound plays on every speaker you turn on here. Turn them all off for silence.", "Mac 的声音会在这里开启的每台音响上播放，全部关闭即静音。"))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let issue = model.setupIssue {
                    Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(model.lanes) { lane in laneView(lane).disabled(model.calibrating) }
                GroupBox(L("Volume (synced with your Mac)", "总音量（与电脑音量同步）")) {
                    VStack(alignment: .leading, spacing: 8) {
                        volumeControl(L("All active speakers", "所有开启的输出"), value: $model.masterVolume)
                        Text(model.systemMuted ? L("Your Mac is muted, so every speaker is muted.", "电脑已静音，所有音响同时静音。") : L("The volume keys and system volume control all active speakers.", "键盘音量键和系统音量会同时控制所有开启的音响。"))
                            .font(.caption).foregroundStyle(model.systemMuted ? .orange : .secondary)
                    }.padding(8)
                }
                    .disabled(model.calibrating)
                calibrationPanel
                Toggle(L("Open at Login", "登录时启动"), isOn: Binding(get: { model.loginEnabled }, set: { model.setLoginEnabled($0) }))
                Picker(L("Language", "语言"), selection: $model.language) {
                    Text(L("Match System", "跟随系统")).tag(AppLanguage.system)
                    Text("English").tag(AppLanguage.english)
                    Text("简体中文").tag(AppLanguage.chinese)
                }.fixedSize()
                HStack {
                    Button("Test Click") { model.testClick() }.disabled(model.calibrating || !model.running || model.activeCount == 0)
                    if model.starting { ProgressView().controlSize(.small) }
                }
                Text(model.status).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(model.diagnostics.isEmpty ? L("The first time, allow system audio recording. You can change devices at any time.", "首次使用请允许系统音频录制；设备与输出开关随时可改。") : model.diagnostics)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(L("Closing this window keeps the app running in the menu bar. Quit to restore normal playback.", "关闭窗口后继续在菜单栏运行；只有“退出”才恢复普通系统播放。"))
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(24)
        }.frame(width: 600, height: 700)
    }
    private var calibrationPanel: some View {
        GroupBox(L("Calibrate Delay and Volume", "自动校准延迟与音量")) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Put your Mac or a wired microphone where you listen. Each speaker plays three quiet test sounds, about 20–35 seconds in total. Music is muted while measuring, and the recording is never played back.", "把 Mac 或有线麦克风放在听音位置。每路播放三次低音量测试音，约需 20–35 秒；测量期间正常音乐暂时静音，麦克风录音不会播放。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker(L("Microphone", "测量麦克风"), selection: $model.calibrationMicID) {
                    Text(L("Choose a built-in or wired microphone", "请选择内置或有线麦克风")).tag(UInt32(0))
                    ForEach(model.calibrationMicrophones) { microphone in
                        Text(microphone.name).tag(microphone.id)
                    }
                }.disabled(model.calibrating)
                if model.calibrating {
                    ProgressView(value: model.calibrationProgress)
                    Button(L("Cancel Calibration", "取消校准")) { model.cancelCalibration() }
                } else {
                    HStack {
                        Button(L("Calibrate", "一键自动校准")) { model.startCalibration() }.disabled(!model.canCalibrate)
                        if model.canUndoCalibration { Button(L("Undo Last Calibration", "撤销上次校准")) { model.undoCalibration() } }
                    }
                    if model.activeCount < 2 {
                        Text(L("Connect and turn on at least two speakers first.", "需要至少两路已开启并连接的输出。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(model.calibrationMessage).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(model.calibrationReview) { result in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(result.name).font(.headline)
                        Text(String(format: L("Delay %.0f → %.0f ms    Volume %.0f%% → %.0f%%", "延迟 %.0f → %.0f ms    音量 %.0f%% → %.0f%%"),
                                    result.oldDelay, result.newDelay, result.oldVolume*100, result.newVolume*100))
                            .font(.callout).monospacedDigit()
                        Text(String(format: L("Arrives +%.1f ms · Lowest signal-to-noise %.0f dB", "相对到达 +%.1f ms · 最低信噪比 %.0f dB"), result.arrivalMS, result.snrDB))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !model.calibrationReview.isEmpty {
                    HStack {
                        Button(L("Apply", "应用建议")) { model.applyCalibration() }
                        Button(L("Discard", "放弃")) { model.discardCalibration() }
                    }
                }
            }.padding(8)
        }
    }
    private func volumeControl(_ title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title)
            Slider(value: value, in: 0...1, step: 0.01).accessibilityLabel(title)
            Text("\(Int((value.wrappedValue * 100).rounded()))%")
                .monospacedDigit().frame(width: 48, alignment: .trailing)
            Stepper(title, value: value, in: 0...1, step: 0.01).labelsHidden()
        }
    }
    private func laneView(_ lane: SpeakerLane) -> some View {
        let index = lane.id
        let volume = Binding(get: { model.lanes[index].volume }, set: { model.setVolume(index, $0) })
        let delay = Binding(get: { model.lanes[index].delay }, set: { model.setDelay(index, $0) })
        return GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(lane.title).font(.headline)
                    Spacer()
                    Toggle(L("Play", "输出"), isOn: Binding(get: { model.lanes[index].enabled }, set: { model.setEnabled(index, $0) }))
                        .toggleStyle(.switch).accessibilityLabel(lane.title + L(" play", " 输出"))
                }
                Picker(L("Device", "输出设备"), selection: Binding(get: { model.lanes[index].deviceID }, set: { model.setDevice(index, $0) })) {
                    Text(lane.uid != nil && lane.deviceID == 0 ? L("Waiting for \(lane.name)", "等待连接：\(lane.name)") : L("No device selected", "未选择设备")).tag(UInt32(0))
                    ForEach(model.outputs) { device in
                        Text(device.label).tag(device.id)
                            .disabled(model.lanes.contains { $0.id != index && $0.uid == device.uid })
                    }
                }
                volumeControl(L("Volume", "单独音量"), value: volume).disabled(lane.uid == nil)
                HStack {
                    Text(L("Delay", "附加延迟"))
                    Slider(value: delay, in: 0...1000, step: 1).accessibilityLabel(lane.title + L(" delay", " 延迟"))
                    Text("\(Int(delay.wrappedValue)) ms").monospacedDigit().frame(width: 76, alignment: .trailing)
                    Stepper(L("Delay", "延迟"), value: delay, in: 0...1000, step: 1).labelsHidden()
                }.disabled(lane.uid == nil)
                if lane.enabled, let issue = lane.issue {
                    Text(issue).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if lane.enabled && lane.deviceID == 0 {
                    Text(L("Waiting for this speaker to connect. The others keep playing.", "正在等待这台音响连接，其他音响继续播放。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.padding(8)
        }
    }
}
