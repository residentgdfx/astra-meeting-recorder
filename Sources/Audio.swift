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

// Both tracks share the same monotonic timeline. Write incrementally, including silent gaps.
final class Track {
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var ptsOffset: Double?
    private(set) var frames = 0
    var hasSound = false
    var level: Float = 0
    init() {} // Meter only, no file is created.
    init(_ url: URL) throws {
        file = try AVAudioFile(forWriting: url, settings: wavSettings)
    }
    func resume() { converter = nil; ptsOffset = nil }
    func close() { file?.close(); file = nil }

    func pad(to end: Int) throws {
        guard end > frames else { return }
        let b = try pcm(min(end - frames, 16_000))
        b.floatChannelData![0].initialize(repeating: 0, count: Int(b.frameCapacity))
        while frames < end {
            b.frameLength = AVAudioFrameCount(min(Int(b.frameCapacity), end - frames))
            try file?.write(from: b)
            frames += Int(b.frameLength)
        }
    }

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
        if target > frames + 800 { try pad(to: target) }
        var peak: Float = 0
        vDSP_maxmgv(b.floatChannelData![0], 1, &peak, vDSP_Length(count))
        hasSound = hasSound || peak > 0.0002
        level = max(level, peak)
        try file?.write(from: b)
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

    func start(tencent: Bool, deviceID: String) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let display = content.displays.first else { throw RecorderError("未找到显示器，请解锁 Mac 后重试。") }
        let filter: SCContentFilter
        if tencent {
            let apps = content.applications.filter {
                $0.bundleIdentifier == "com.tencent.meeting" || $0.bundleIdentifier.hasPrefix("com.tencent.meeting.")
            }
            guard !apps.isEmpty else {
                throw RecorderError("请先打开腾讯会议客户端，或改选“全部系统声音”。")
            }
            filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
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
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        system = try Track(folder.appendingPathComponent("会议声音.wav"))
        if withMic { mic = try Track(folder.appendingPathComponent("麦克风.wav")) }
        stream = capture
        origin = now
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
        stream = nil
        try queue.sync {
            defer { system?.close(); mic?.close() }
            guard !failed else { throw RecorderError("请检查磁盘剩余空间和保存目录。") }
            let end = max(length, system?.frames ?? 0, mic?.frames ?? 0)
            try system?.pad(to: end)
            try mic?.pad(to: end)
        }
    }
}

// Save a convenient combined file in addition to the original independent tracks.
func mix(_ dir: URL) throws {
    let a = try AVAudioFile(forReading: dir.appendingPathComponent("会议声音.wav"))
    let b = try AVAudioFile(forReading: dir.appendingPathComponent("麦克风.wav"))
    let output = try AVAudioFile(forWriting: dir.appendingPathComponent("完整录音.wav"), settings: wavSettings)
    let x = try pcm(16384), y = try pcm(16384)
    while a.framePosition < a.length {
        try a.read(into: x)
        try b.read(into: y)
        let n = Int(x.frameLength)
        if n == 0 { break }
        let u = x.floatChannelData![0], v = y.floatChannelData![0]
        for i in 0..<min(n,Int(y.frameLength)) { u[i] = max(-1, min(1, (u[i]+v[i])*0.85)) }
        try output.write(from: x)
    }
    output.close()
}

// Probe the selected physical input without recording, playing or saving audio.
final class InputProbe: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label:"local.meeting.test-input")
    private let track = Track()
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private var startTime = 0.0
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
