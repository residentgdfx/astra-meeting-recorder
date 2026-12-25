import Foundation

struct RecordingStorage {
    static var standard: URL {
        FileManager.default.urls(for:.musicDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("会议录音",isDirectory:true)
    }
    private struct Preferences:Codable {
        let current:String
        let history:[String]
    }
    private let settingsFile:URL
    private var preferences:Preferences
    let home: URL

    init(defaults:UserDefaults = .standard, home:URL = standard, settingsFile: URL? = nil) {
        self.home = home
        let file = settingsFile ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("local.meetingrecorder.Mac/Storage.json")
        self.settingsFile = file
        // Migrate the previous version's preference without changing the user's selection.
        if let data = try? Data(contentsOf:file), let saved = try? JSONDecoder().decode(Preferences.self,from:data) {
            preferences = saved
        } else {
            preferences = Preferences(current:defaults.string(forKey:"recordingPath") ?? home.path,
                                      history:defaults.stringArray(forKey:"recordingHistory") ?? [])
        }
    }
    var root:URL { URL(fileURLWithPath:preferences.current,isDirectory:true) }
    var locations:[URL] {
        var seen = Set<String>()
        return ([preferences.current] + preferences.history + [home.path])
            .filter { seen.insert($0).inserted }.map { URL(fileURLWithPath:$0,isDirectory:true) }
    }
    mutating func select(_ url:URL) throws {
        let selected = url.standardizedFileURL
        try check(selected)
        let next = Preferences(current:selected.path,history:locations.map(\.path).filter{$0 != selected.path})
        try FileManager.default.createDirectory(at:settingsFile.deletingLastPathComponent(),
                                                withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(next).write(to:settingsFile,options:.atomic)
        preferences = next
    }
    func folder(for date:Date, source:RecordingSource) -> URL {
        let df = DateFormatter()
        df.locale = Locale(identifier:"en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return root.appendingPathComponent(df.string(from:date)+(source == .meeting ? " 腾讯会议" : source == .system ? " 系统录音" : " 麦克风录音"),isDirectory:true)
    }
    func check(_ url:URL) throws {
        let files = FileManager.default
        if url.standardizedFileURL.path == home.standardizedFileURL.path {
            try files.createDirectory(at:home,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        }
        var folder:ObjCBool = false
        guard files.fileExists(atPath:url.path,isDirectory:&folder),folder.boolValue else {
            throw RecorderError("保存位置不可用。请连接对应磁盘，或点“更改”选择其他文件夹。")
        }
        let test = url.appendingPathComponent(".recorder-"+UUID().uuidString)
        do {
            try Data().write(to:test,options:.withoutOverwriting)
            try files.removeItem(at:test)
        } catch { throw RecorderError("所选文件夹无法写入，请确认访问权限或更改保存位置。") }
    }
    func recordings(excluding current:URL?) -> [URL] {
        let files = FileManager.default
        return locations.flatMap { base -> [URL] in
            let children = (try? files.contentsOfDirectory(at:base,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)) ?? []
            return children.filter { dir in
                dir.path != current?.path && dir.lastPathComponent.range(of:"^[0-9]{4}-[0-9]{2}-[0-9]{2} ",options:.regularExpression) != nil &&
                (files.fileExists(atPath:dir.appendingPathComponent("完整录音.wav").path) ||
                 files.fileExists(atPath:dir.appendingPathComponent("会议声音.wav").path))
            }
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}
