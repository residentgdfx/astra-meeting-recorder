import AppKit
import AVFoundation
import SwiftUI
import ScreenCaptureKit

enum Stage { case ready, starting, recording, paused, saving }
struct Notice: Identifiable {
    let id = UUID()
    var message: String
    var settings: String? = nil
}
struct Job {
    var url: URL
    var count: Int
}
func duration(_ seconds: Int) -> String {
    String(format: "%02d:%02d:%02d", seconds/3600, seconds/60%60, seconds%60)
}

@MainActor final class Session: ObservableObject {
    @Published var stage = Stage.ready
    @Published var meter = Meter()
    @Published var bars = [Float](repeating:0,count:86)
    @Published var notice: Notice?
    @Published var recent: [URL] = []
    @Published var jobs: [Job] = []
    @Published var progress = ""
    @Published var message = ""
    @Published var tencent = UserDefaults.standard.object(forKey:"tencent") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(tencent,forKey:"tencent")
            if !tencent && micMode == .follow { micMode = .on }
            else if tencent && micMode == .on { micMode = .follow }
        }
    }
    @Published var micMode: MicMode = .follow {
        didSet {
            if stage == .ready { UserDefaults.standard.set(micMode.rawValue,forKey:"micMode") }
            if active { configureMic() }
        }
    }
    @Published var micState = MicState.unknown
    private var monitor: TencentMicMonitor?
    private var monitorID = UUID()
    private var micLastUpdate = 0.0
    var withMic: Bool { capture?.withMic ?? (micMode != .off) }
    private var initialMode: MicMode = .follow
    func configureMic() {
        monitor?.stop(); monitor = nil
        monitorID = UUID()
        let id = monitorID
        micState = .unknown
        capture?.setMic(micMode == .on,following:micMode == .follow)
        guard micMode == .follow, withMic, stage != .paused else { return }
        let monitor = TencentMicMonitor { [weak self] state in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.monitorID == id else { return }
                self.micLastUpdate = ProcessInfo.processInfo.systemUptime
                self.micState = state
                self.capture?.setMic(state == .speaking,following:true)
            }
        }
        self.monitor = monitor
        monitor.start()
    }

    @Published var automatic = UserDefaults.standard.object(forKey:"auto") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automatic,forKey:"auto") }
    }
    @Published private(set) var storage: RecordingStorage
    var root:URL { storage.root }
    @Published private(set) var folderChanged = false
    private var clearFeedback: Task<Void,Never>?
    @Published var devices:[AVCaptureDevice] = []
    @Published var inputID = UserDefaults.standard.string(forKey:"inputID") ?? "" {
        didSet { UserDefaults.standard.set(inputID,forKey:"inputID") }
    }
    @Published var testing = false
    @Published var probeResult = ""
    @Published var probeLevel: Float = 0
    @Published var startingText = "正在连接音源"
    private var input: AVCaptureDevice? {
        if inputID.isEmpty { return AVCaptureDevice.default(for:.audio) }
        return devices.first { $0.uniqueID == inputID }
    }
    var defaultName: String { AVCaptureDevice.default(for:.audio)?.localizedName ?? "未连接" }
    func refreshDevices() {
        devices = AVCaptureDevice.DiscoverySession(deviceTypes:[.microphone,.external],mediaType:.audio,position:.unspecified).devices
    }
    func changeFolder(reset:Bool = false) {
        guard stage == .ready else { return }
        var url = storage.home
        if !reset {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.prompt = "选为保存位置"
            panel.message = "选择后立即生效。新录音会按时间分文件夹保存，已有录音留在原处。"
            if FileManager.default.fileExists(atPath:root.path) { panel.directoryURL = root }
            guard panel.runModal() == .OK, let selected = panel.url else { return }
            url = selected
        }
        do {
            try selectFolder(url)
        } catch { notice = Notice(message:error.localizedDescription) }
    }
    func selectFolder(_ url:URL) throws {
        guard stage == .ready else { throw RecorderError("请在录音结束后更改保存位置。") }
        var updated = storage
        try updated.select(url)
        storage = updated
        folderChanged = true
        clearFeedback?.cancel()
        clearFeedback = Task { [weak self] in
            try? await Task.sleep(for:.seconds(2))
            if !Task.isCancelled { self?.folderChanged = false }
        }
        refresh()
    }
    func testInput() {
        guard !testing,stage == .ready else { return }
        testing = true
        probeResult = "准备试音…"
        Task {
            defer { testing = false; probeLevel = 0 }
            do {
                guard await AVCaptureDevice.requestAccess(for:.audio) else {
                    notice = Notice(message:"请允许麦克风访问后再试音。",settings:"Microphone")
                    probeResult = ""
                    return
                }
                refreshDevices()
                guard let id = input?.uniqueID else { throw RecorderError("请重新选择麦克风") }
                let probe = InputProbe()
                try await Task.detached { try probe.run(id) }.value
                probeResult = "请说话，不保存"
                var peak:Float = 0
                for _ in 0..<40 {
                    try? await Task.sleep(nanoseconds:100_000_000)
                    probeLevel = probe.read()
                    peak = max(peak,probeLevel)
                }
                await Task.detached { probe.stop() }.value
                probeResult = peak > 0.003 ? "收到声音" : "无明显声音，请换设备"
            } catch { probeResult = ""; notice = Notice(message:error.localizedDescription) }
        }
    }
    var active: Bool { stage == .recording || stage == .paused }
    var busy: Bool { stage != .ready || !jobs.isEmpty }
    private var capture: Capture?
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var pendingError: String?
    private var worker: Process?

    init(storage:RecordingStorage = RecordingStorage()) {
        self.storage = storage
        refreshDevices()
        micMode = UserDefaults.standard.string(forKey:"micMode").flatMap(MicMode.init(rawValue:)) ?? (tencent ? .follow : .on)
        refresh()
    }
    func refresh() {
        recent = storage.recordings(excluding:capture?.folder)
    }
    func exists(_ dir: URL,_ name: String) -> Bool {
        FileManager.default.fileExists(atPath:dir.appendingPathComponent(name).path)
    }
    func open(_ url: URL) {
        if url == root {
            do { try prepare() } catch { notice = Notice(message:error.localizedDescription); return }
        }
        if !NSWorkspace.shared.open(url) {
            refresh()
            notice = Notice(message:"无法打开文件，请检查它是否已被移动。")
        }
    }
    func prepare() throws {
        try storage.check(root)
    }
    func start() {
        guard stage == .ready else { return }
        if tencent && NSRunningApplication.runningApplications(withBundleIdentifier:"com.tencent.meeting").isEmpty {
            notice = Notice(message:"请先打开腾讯会议客户端并入会，再开始录音。也可切换音源为全部系统声音。")
            return
        }
        guard !testing else { return }
        startingText = "正在连接音源"
        initialMode = micMode
        stage = .starting
        meter = Meter()
        message = ""
        pendingError = nil
        bars = Array(repeating:0,count:86)
        Task { [self] in
            do {
                try prepare()
                let free = try root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
                if let free, free < 400_000_000 { throw RecorderError("磁盘空间不足 400 MB，请先清理空间。") }
                if micMode == .follow {
                    startingText = "正在检查开麦状态"
                    _ = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:false)
                    let check = TencentMicMonitor { _ in }
                    let state = await check.sample()
                    if state == .unknown {
                        let alert = NSAlert()
                        alert.messageText = "暂时无法确认你是否开麦"
                        alert.informativeText = "请显示腾讯会议底部工具栏后重试。也可以只录对方，或本次持续录麦克风（会议里静音时也会录到你）。"
                        alert.addButton(withTitle:"返回重试")
                        alert.addButton(withTitle:"本次持续录麦")
                        alert.addButton(withTitle:"只录对方")
                        let answer = alert.runModal()
                        if answer == .alertSecondButtonReturn { micMode = .on }
                        else if answer == .alertThirdButtonReturn { micMode = .off }
                        else { stage = .ready; return }
                    }
                    startingText = "正在连接音源"
                }
                var deviceID = ""
                if withMic {
                    guard await AVCaptureDevice.requestAccess(for:.audio) else {
                        micMode = initialMode
                        stage = .ready
                        notice = Notice(message:"请允许“会议录音”使用麦克风，或关闭麦克风开关后只录会议声音。",settings:"Microphone")
                        return
                    }
                    refreshDevices()
                    guard let id = input?.uniqueID else { throw RecorderError("所选麦克风已断开，请重新选择并试音。") }
                    deviceID = id
                }
                let folder = storage.folder(for:Date(),tencent:tencent)
                let stream = Capture(folder:folder,mic:withMic)
                stream.interrupted = { [weak self] error in
                    Task { @MainActor in
                        if self?.stage == .starting { self?.pendingError = error }
                        else { self?.stop(warning:error) }
                    }
                }
                capture = stream
                configureMic()
                try await stream.start(tencent:tencent,deviceID:deviceID)
                stage = .recording
                if let pendingError { stop(warning:pendingError); return }
                activity = ProcessInfo.processInfo.beginActivity(options:[.idleSystemSleepDisabled,.userInitiated],
                                                                  reason:"正在记录会议音频")
                let t = Timer(timeInterval:0.1,repeats:true) { [weak self] _ in
                    Task { @MainActor in self?.tick() }
                }
                timer = t
                RunLoop.main.add(t,forMode:.common)
            } catch {
                monitorID = UUID()
                monitor?.stop(); monitor = nil
                capture = nil
                micMode = initialMode
                stage = .ready
                let code = (error as NSError).code
                if code == -3801 || (code != -3820 && !(error is RecorderError) && !CGPreflightScreenCaptureAccess()) {
                    notice = Notice(message:"请在“隐私与安全性 → 屏幕与系统录音”中允许“会议录音”，按系统提示重新打开应用。软件只保存声音。",settings:"ScreenCapture")
                } else {
                    notice = Notice(message:error.localizedDescription,settings:code == -3820 ? "Microphone" : nil)
                }
            }
        }
    }
    func tick() {
        guard stage == .recording, let capture else { return }
        if micMode == .follow && ProcessInfo.processInfo.systemUptime - micLastUpdate > 0.6 {
            micState = .unknown
        }
        meter = capture.meter()
        bars.removeFirst()
        bars.append(max(meter.system,meter.mic))
    }
    func togglePause() {
        guard active else { return }
        let pause = stage == .recording
        capture?.pause(pause)
        stage = pause ? .paused : .recording
        if micMode == .follow { configureMic() }
    }
    func stop(warning: String? = nil) {
        guard active, let stream = capture else { return }
        timer?.invalidate(); timer = nil
        monitorID = UUID()
        monitor?.stop(); monitor = nil
        stage = .saving
        meter = stream.meter()
        Task {
            var issue = warning
            do {
                try await stream.stop()
                if stream.withMic { try await Task.detached { try mix(stream.folder) }.value }
            } catch { issue = error.localizedDescription }
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            capture = nil
            micMode = initialMode
            stage = .ready
            let final = stream.meter()
            refresh()
            message = "已保存 " + duration(final.seconds) + " 的录音"
            if !final.heard && !final.micHeard {
                message = "本次未录到声音"
                if !stream.withMic {
                    issue = issue ?? "本次只录对方，没有收到会议声音。单人试录请开启麦克风。"
                } else if !final.micInput {
                    issue = issue ?? "没有收到麦克风数据。请检查麦克风权限、选择输入设备并点“试音”。"
                } else if !final.micAllowed {
                    issue = issue ?? "本次没有检测到开麦，也未收到对方声音。请显示会议工具栏，或手动选择“持续录制”再试。"
                } else {
                    issue = issue ?? "两路都没有声音。请先选择正确的输入设备，点“试音”说几句话。"
                }
            } else if final.micHeard && !final.heard {
                message = "已录到你的麦克风，未收到对方声音"
            } else if stream.withMic && !final.micHeard && (final.micAllowed || !final.micInput) {
                issue = issue ?? "已录到对方，但麦克风没有声音。请检查输入设备并点“试音”。"
            }
            if let issue { notice = Notice(message:issue) }
            if automatic && (final.heard || final.micHeard) { enqueue(stream.folder) }
            meter = Meter()
            bars = Array(repeating:0,count:86)
        }
    }
    func enqueue(_ dir: URL, count: Int = 0) {
        guard !jobs.contains(where:{$0.url == dir}) else { return }
        if exists(dir,"文字稿.txt") {
            let alert = NSAlert()
            alert.messageText = "重新生成文字稿和字幕？"
            alert.informativeText = "新结果将替换这次会议的文字稿和字幕。手动修改过的内容请先另存。"
            alert.addButton(withTitle:"重新转写")
            alert.addButton(withTitle:"取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        jobs.append(Job(url:dir,count:count))
        if jobs.count == 1 { runNext() }
    }

    private func runNext() {
        guard let job = jobs.first else { progress = ""; return }
        progress = "正在加载本地模型"
        let proc = Process()
        worker = proc
        proc.executableURL = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("Transcribe")
        proc.currentDirectoryURL = Bundle.main.resourceURL!.appendingPathComponent("Models")
        proc.arguments = [job.url.path,String(job.count)]
        proc.qualityOfService = .utility
        let pipe = Pipe()
        proc.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] file in
            let data = file.availableData
            if data.isEmpty { file.readabilityHandler = nil; return }
            guard let last = String(data:data,encoding:.utf8)?.split(separator:"\n").last else { return }
            DispatchQueue.main.async { [weak self] in
                if self?.jobs.first?.url == job.url { self?.progress = String(last) }
            }
        }
        proc.terminationHandler = { [weak self] p in
            DispatchQueue.main.async { [weak self] in self?.completed(p.terminationStatus) }
        }
        do { try proc.run() } catch { pipe.fileHandleForReading.readabilityHandler = nil; completed(1) }
    }
    private func completed(_ code: Int32) {
        worker = nil
        let job = jobs.removeFirst()
        if code == 0 {
            message = "文字稿和字幕已保存"
        } else if code == 2 {
            message = "未识别到清晰人声"
        } else if job.count != 1 {
            // A diarization failure must not cost the user the transcript.
            jobs.insert(Job(url:job.url,count:1),at:0)
            notice = Notice(message:"说话人分析未完成，将按单一会议音轨重试转写。原始录音已保留。")
        } else {
            notice = Notice(message:"转写未完成，原始录音仍在。可在录音列表中重新转写。")
        }
        refresh()
        runNext()
    }
}
