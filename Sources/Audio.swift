import AVFoundation
import ScreenCaptureKit
import Accelerate

struct RecorderError: LocalizedError {
    var detail: String
    init(_ message: String) { detail = message }
    var errorDescription: String? { detail }
}

let hz = 16_000.0
let mono = AVAudioFormat(standardFormatWithSampleRate: hz, channels: 1)!
let wavSettings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: hz,
    AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
]

func pcm(_ n: Int, format: AVAudioFormat = mono) throws -> AVAudioPCMBuffer {
    guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else {
        throw RecorderError("音频缓冲区分配失败")
    }
    return b
}

enum RecordingSource: String, CaseIterable {
    case meeting = "仅腾讯会议"
    case system = "其他录音（全部系统声音）"
    case microphone = "录音机（仅麦克风）"
}

enum SharedAudio: Equatable {
    case off, application(String, String), system
    var label: String {
        switch self {
        case .off: return "不额外录入"
        case .application(_,let name): return name
        case .system: return "全部系统声音"
        }
    }
    static func isTencent(_ id: String) -> Bool {
        id == "com.tencent.meeting" || id.hasPrefix("com.tencent.meeting.")
    }
    func includes(_ id: String) -> Bool {
        if Self.isTencent(id) { return true }
        switch self {
        case .off: return false
        case .application(let selected,_): return id == selected
        case .system: return true
        }
    }
}

// Both inputs contribute to one timeline on the serial capture queue. Keep a short
// overlap in memory for asynchronous delivery. No temporary or separate audio files.
final class RecordingWriter {
    private let file: AVAudioFile
    private var pending: [Float] = []
    private var written = 0
    private let block = 8192
    private let delay = Int(hz * 2.5)
    private let buffer: AVAudioPCMBuffer
    init(_ url: URL) throws {
        buffer = try pcm(block)
        file = try AVAudioFile(forWriting:url, settings:wavSettings)
    }

    func add(_ audio: AVAudioPCMBuffer, at start: Int) throws {
        let count = Int(audio.frameLength)
        let end = start + count
        guard end > written else { return }
        // Drain long silent gaps in blocks, without allocating a meeting-sized array.
        while start - written >= delay + block { try flush(block) }
        if end > written + pending.count {
            pending.append(contentsOf:repeatElement(0, count:end-written-pending.count))
        }
        let samples = audio.floatChannelData![0]
        for i in max(0,written-start)..<count { pending[start-written+i] += samples[i] }
        while pending.count >= delay + block { try flush(block) }
    }

    private func flush(_ n: Int) throws {
        let used = min(n,pending.count)
        let out = buffer.floatChannelData![0]
        for i in 0..<used { out[i] = max(-1,min(1,pending[i])) }
        if used < n { (out+used).initialize(repeating:0,count:n-used) }
        buffer.frameLength = AVAudioFrameCount(n)
        try file.write(from:buffer)
        pending.removeFirst(used)
        written += n
    }
    func finish(to length: Int) throws {
        defer { file.close() }
        let end = max(length,written + pending.count)
        while written < end { try flush(min(end-written,block)) }
    }
}

final class Track {
    private let writer: RecordingWriter?
    private var converter: AVAudioConverter?
    private var ptsOffset: Double?
    private(set) var frames = 0
    var hasSound = false
    var level: Float = 0
    init(_ writer: RecordingWriter? = nil) { self.writer = writer }
    func resume() { converter = nil; ptsOffset = nil }

    func accept(_ sample: CMSampleBuffer, elapsed: Double, origin: Double) throws {
        let n = sample.numSamples
        guard n > 0, let desc = sample.formatDescription else { return }
        let fmt = AVAudioFormat(cmAudioFormatDescription: desc)
        guard fmt.sampleRate > 0 else { return }
        let input = try pcm(n, format: fmt)
        input.frameLength = AVAudioFrameCount(n)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(n),
                    into: input.mutableAudioBufferList) == noErr else {
            throw RecorderError("无法读取音频，请检查声音设备。")
        }
        if converter?.inputFormat != fmt {
            converter = AVAudioConverter(from: fmt, to: mono)
            converter?.primeMethod = .none
            converter?.downmix = true
        }
        guard let converter else { throw RecorderError("无法转换声音设备的采样率。") }
        let b = try pcm(Int(ceil(Double(n)*hz/fmt.sampleRate)) + 128)
        var sent = false
        var error: NSError?
        let result = converter.convert(to: b, error: &error) { _, status in
            if sent { status.pointee = .noDataNow; return nil }
            sent = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard result != .error else { throw RecorderError("音频转换失败") }
        let count = Int(b.frameLength)
        guard count > 0 else { return }

        let arrival = elapsed - Double(n)/fmt.sampleRate
        let pts = sample.presentationTimeStamp.seconds
        if ptsOffset == nil && pts.isFinite {
            ptsOffset = abs(pts-origin-arrival) < 1 ? -origin : arrival-pts
        }
        let timestamp = pts + (ptsOffset ?? 0)
        let time = timestamp.isFinite && abs(timestamp-arrival) < 2 ? timestamp : arrival
        let target = Int(max(0,time)*hz)
        // Small delivery jitter must not introduce a gap between consecutive packets.
        if target > frames + 800 { frames = target }
        var peak: Float = 0
        vDSP_maxmgv(b.floatChannelData![0], 1, &peak, vDSP_Length(count))
        hasSound = hasSound || peak > 0.0002
        level = max(level, peak)
        try writer?.add(b, at:frames)
        frames += count
    }
}

struct Meter {
    var seconds = 0
    var system: Float = 0
    var mic: Float = 0
    var heard = false
    var micHeard = false
    var micInput = false
    var micAllowed = false
    var systemInput = false
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let folder: URL
    let withMic: Bool
    private let queue = DispatchQueue(label: "local.meeting.audio", qos: .userInitiated)
    private var stream: SCStream?
    private var writer: RecordingWriter?
    private var inputOnly: DeviceInput?
    private var system: Track?
    private var mic: Track?
    private var origin = 0.0
    private var pausedAt: Double?
    private var micInput = false
    private var micAllowed = false
    private var systemInput = false
    private var micEnabled = false
    private var micUntil = 0.0
    private var closed = false
    private var failed = false
    private var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    private var elapsed: Double { max(0, (pausedAt ?? now) - origin) }
    var interrupted: ((String) -> Void)?

    init(folder: URL, mic: Bool) { self.folder = folder; withMic = mic }

    private static func filter(for source: RecordingSource, sharing: SharedAudio) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:false)
        guard let display = content.displays.first else { throw RecorderError("未找到显示器，请解锁 Mac 后重试。") }
        if source == .meeting {
            guard content.applications.contains(where:{SharedAudio.isTencent($0.bundleIdentifier)}) else {
                throw RecorderError("未检测到腾讯会议，请打开腾讯会议并入会后重试，或切换到其他录音。")
            }
            if case let .application(id,name) = sharing,
               !content.applications.contains(where:{$0.bundleIdentifier == id}) {
                throw RecorderError("未找到“"+name+"”，请先打开它或更改本机共享声音。")
            }
            if sharing != .system {
                let apps = content.applications.filter { sharing.includes($0.bundleIdentifier) }
                return SCContentFilter(display:display,including:apps,exceptingWindows:[])
            }
        }
        return SCContentFilter(display:display,excludingWindows:[])
    }

    func updateSharing(_ selection:SharedAudio) async throws {
        let filter = try await Self.filter(for:.meeting,sharing:selection)
        guard let stream = queue.sync(execute:{closed ? nil : self.stream}) else { return }
        try await stream.updateContentFilter(filter)
    }

    private func prepareFile(systemEnabled:Bool) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,
                                               attributes:[.posixPermissions:0o700])
        let output = try RecordingWriter(folder.appendingPathComponent("完整录音.wav"))
        queue.sync {
            writer = output
            if systemEnabled { system = Track(output) }
            if withMic { mic = Track(output) }
            origin = now
        }
    }

    func start(source:RecordingSource, sharing:SharedAudio, deviceID:String) async throws {
        if source == .microphone {
            let input = DeviceInput(queue:queue) { [weak self] sample in
                self?.receive(sample,type:.microphone)
            }
            inputOnly = input
            try prepareFile(systemEnabled:false)
            try input.run(deviceID)
            return
        }
        let filter = try await Self.filter(for:source,sharing:sharing)
        let cfg = SCStreamConfiguration()
        cfg.width = 4; cfg.height = 4
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        cfg.showsCursor = false
        cfg.capturesAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true
        cfg.captureMicrophone = withMic
        if withMic { cfg.microphoneCaptureDeviceID = deviceID }
        let capture = SCStream(filter: filter, configuration: cfg, delegate: self)
        try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        if withMic { try capture.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        try prepareFile(systemEnabled:true)
        stream = capture
        try await capture.startCapture()
        queue.sync { if (system?.frames ?? 0) == 0 && (mic?.frames ?? 0) == 0 { origin = now } }
    }

    func setMic(_ enabled: Bool, following: Bool) {
        queue.async { [self] in
            if micEnabled != enabled || now > micUntil { mic?.resume() }
            micEnabled = enabled
            micUntil = following ? now + 0.6 : .infinity
        }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        receive(sampleBuffer,type:type)
    }
    private func receive(_ sampleBuffer:CMSampleBuffer, type:SCStreamOutputType) {
        guard !closed, !failed, pausedAt == nil, sampleBuffer.isValid else { return }
        do {
            if type == .audio { systemInput = true }
            if type == .microphone {
                micInput = true
                guard micEnabled, now <= micUntil else { return }
                micAllowed = true
            }
            let track = type == .audio ? system : (type == .microphone ? mic : nil)
            try track?.accept(sampleBuffer, elapsed: elapsed, origin: origin)
        } catch {
            failed = true
            interrupted?("录音写入失败。"+error.localizedDescription)
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self, !closed else { return }
            interrupted?("系统中断了录音。"+error.localizedDescription)
        }
    }
    func meter() -> Meter {
        queue.sync {
            let result = Meter(seconds: Int(elapsed), system: system?.level ?? 0, mic: mic?.level ?? 0,
                               heard: system?.hasSound ?? false, micHeard: mic?.hasSound ?? false, micInput:micInput, micAllowed:micAllowed, systemInput:systemInput)
            system?.level = 0; mic?.level = 0
            return result
        }
    }
    func pause(_ value: Bool) {
        queue.sync {
            if value { pausedAt = now }
            else if let start = pausedAt {
                origin += now-start; pausedAt = nil
                system?.resume(); mic?.resume()
            }
        }
    }
    func stop() async throws {
        let length: Int = queue.sync { closed = true; if pausedAt == nil { pausedAt = now }; return Int(elapsed*hz) }
        if let stream { try? await stream.stopCapture() }
        inputOnly?.stop()
        inputOnly = nil
        try queue.sync {
            stream = nil
            defer { writer = nil }
            try writer?.finish(to:failed ? 0 : length)
            guard !failed else { throw RecorderError("请检查磁盘剩余空间和保存目录。") }
        }
    }
}

// Both the meter-only test and voice recorder use the microphone directly.
// This mode requires no screen capture authorization.
final class DeviceInput: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let receive: ((CMSampleBuffer)->Void)?
    private let track = Track()
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private var startTime = 0.0
    init(queue:DispatchQueue = DispatchQueue(label:"local.meeting.test-input"),
         receive:((CMSampleBuffer)->Void)? = nil) {
        self.queue = queue
        self.receive = receive
    }
    func run(_ id:String) throws {
        guard let device = AVCaptureDevice(uniqueID:id) else { throw RecorderError("所选麦克风已断开，请重新选择。") }
        let input = try AVCaptureDeviceInput(device:device)
        guard session.canAddInput(input) else { throw RecorderError("无法打开麦克风。") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw RecorderError("麦克风无法输出声音。") }
        session.addOutput(output)
        output.setSampleBufferDelegate(self,queue:queue)
        startTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        session.startRunning()
        guard session.isRunning else { throw RecorderError("无法启动所选麦克风。") }
    }
    func captureOutput(_ output:AVCaptureOutput,didOutput sample:CMSampleBuffer,from connection:AVCaptureConnection) {
        if let receive { receive(sample); return }
        let time = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try? track.accept(sample,elapsed:time-startTime,origin:startTime)
    }
    func read() -> Float {
        queue.sync { let level = track.level; track.level = 0; return level }
    }
    func stop() {
        session.stopRunning()
        output.setSampleBufferDelegate(nil,queue:nil)
    }
}
