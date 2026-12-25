import Foundation
import AVFoundation

@main struct StorageTest {
    static func main() throws {
        if CommandLine.arguments.count == 3 {
            let folder = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
            let expected = CommandLine.arguments[2]
            let stored = RecordingStorage(home:folder.appendingPathComponent("默认"),
                                          settingsFile:folder.appendingPathComponent("app/Storage.json"))
            precondition(stored.root.path == expected)
            precondition(stored.folder(for:Date(),source:.meeting).deletingLastPathComponent().path == expected)
            print("独立进程读回上次选择",stored.root.lastPathComponent)
            return
        }
        let key = "local.meetingrecorder.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName:key)!
        defer { defaults.removePersistentDomain(forName:key) }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        let home = temp.appendingPathComponent("默认")
        let settings = temp.appendingPathComponent("app/Storage.json")
        let other = temp.appendingPathComponent("新 路径")
        let third = temp.appendingPathComponent("会议二")
        for url in [home,other,third] {
            try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        }
        defer { try? FileManager.default.removeItem(at:temp) }
        defaults.set(other.path,forKey:"recordingPath")
        var store = RecordingStorage(defaults:defaults,home:home,settingsFile:settings)
        precondition(store.root.path == other.path)
        for (i,location) in [third,other,home].enumerated() {
            try store.select(location)
            let dir = store.folder(for:Date(),source:.meeting)
            precondition(dir.deletingLastPathComponent().path == location.path)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
            let wav = dir.appendingPathComponent(i == 0 ? "会议声音.wav" : "完整录音.wav")
            let writer = try RecordingWriter(wav)
            try writer.finish(to:1600)
            let saved = try AVAudioFile(forReading:wav)
            precondition(saved.length == 1600)
            precondition(store.recordings(excluding:nil).count == i+1)
            let process = Process()
            process.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
            process.arguments = [temp.path,location.path]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
        let missing = temp.appendingPathComponent("断开")
        do { try store.select(missing); fatalError("accepted unavailable location") } catch {}
        precondition(store.root.path == home.path && !FileManager.default.fileExists(atPath:missing.path))
        print("即时写入、跨进程读取、路径迁移、历史、路径缺失、恢复默认均通过")
    }
}
