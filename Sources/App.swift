import SwiftUI
import AVFoundation

private let ink = Color(rgb:0x1C223F)
private let muted = Color(rgb:0x656C86)
private let iris = Color(rgb:0x5847DD)
private let edge = Color(rgb:0xE7E8F2)
private let sea = Color(rgb:0x097E62)
private let red = Color(rgb:0xD53C60)
private let brand = LinearGradient(colors:[Color(rgb:0x4984FF),Color(rgb:0x684BEE),Color(rgb:0x8D54F5)],
                                   startPoint:.topLeading,endPoint:.bottomTrailing)

extension Color {
    init(rgb:Int) {
        self.init(red:Double(rgb >> 16 & 255)/255,green:Double(rgb >> 8 & 255)/255,blue:Double(rgb & 255)/255)
    }
}

@MainActor class AppDelegate: NSObject, NSApplicationDelegate {
    let session = Session()
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if session.stage != .ready {
            let alert = NSAlert()
            alert.messageText = "录音尚未结束"
            alert.informativeText = "请先停止录音并等待保存，再退出应用。"
            alert.runModal()
            return .terminateCancel
        }
        if !session.jobs.isEmpty {
            let alert = NSAlert()
            alert.messageText = "正在生成文字稿"
            alert.informativeText = "请等待转写完成后退出。可以关闭窗口，转写会在后台继续。"
            alert.runModal()
            return .terminateCancel
        }
        return .terminateNow
    }
}

#if !PREVIEW
@main struct MeetingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("会议录音",id:"recorder") { MainView(model:delegate.session) }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
            .commands { CommandGroup(replacing:.newItem) {} }
        MenuBarExtra {
            Controls(model:delegate.session)
        } label: { MenuIcon(model:delegate.session) }
    }
}

#endif
struct MenuIcon: View {
    @ObservedObject var model: Session
    var body: some View {
        if model.active {
            Label(duration(model.meter.seconds),systemImage:model.stage == .paused ? "pause.circle" : "record.circle.fill")
                .monospacedDigit().labelStyle(.titleAndIcon)
        } else { Image(systemName:"waveform.circle") }
    }
}
struct Controls: View {
    @ObservedObject var model: Session
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button("显示会议录音") {
            openWindow(id:"recorder")
            NSApp.activate(ignoringOtherApps:true)
        }
        if model.active {
            Text(duration(model.meter.seconds))
            Button(model.stage == .paused ? "继续录音" : "暂停录音") { model.togglePause() }
            if model.withMic && model.source != .microphone {
                Picker("麦克风",selection:$model.micMode) {
                    if model.tencent { Text("跟随会议开麦").tag(MicMode.follow) }
                    Text("持续录制").tag(MicMode.on)
                    Text("关闭麦克风录音").tag(MicMode.off)
                }
            }
            if model.tencent { SharingMenu(model:model,menuBar:true) }
            Button("停止并保存") { model.stop() }
        }
        if !model.jobs.isEmpty { Text(model.progress) }
        Button("打开录音文件夹") { model.open(model.root) }
        Divider()
        Button("退出会议录音") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
private struct SharingMenu: View {
    @ObservedObject var model: Session
    var menuBar = false
    @ViewBuilder func item(_ option:SharedAudio, _ text:String) -> some View {
        Button { model.selectSharing(option) } label: {
            if model.sharing == option { Label(text,systemImage:"checkmark") }
            else { Text(text) }
        }
    }
    var body: some View {
        Menu {
            item(.off,"不额外录入")
            item(.system,"全部系统声音（含通知音）")
            Divider()
            Section("选择播放声音的应用") {
                ForEach(model.sharingApps.keys.sorted { (model.sharingApps[$0] ?? "") < (model.sharingApps[$1] ?? "") },id:\.self) { id in
                    let name = model.sharingApps[id] ?? id
                    item(.application(id,name),name)
                }
            }
            Divider()
            Button("刷新应用列表") { model.refreshApps() }
        } label: {
            let name = model.switching ? "正在切换…" : model.sharing.label
            Text((menuBar ? "本机共享声音 · " : "") + (name.count > 16 ? String(name.prefix(15))+"…" : name))
                .font(.system(size:13))
        }.menuStyle(.borderlessButton).fixedSize()
         .disabled(model.switching || !(model.stage == .ready || model.active))
         .help("选择自己共享时播放声音的应用。该应用的所有窗口都将录入，直到手动关闭或结束录音。")
    }
}

struct MainView: View {
    @ObservedObject var model: Session
    var status: String {
        switch model.stage {
        case .ready: return model.testing ? "麦克风试音" : "准备就绪"
        case .starting: return model.startingText
        case .recording: return "正在录音"
        case .paused: return "已暂停"
        case .saving: return "正在保存"
        }
    }
    var hint: String {
        if model.stage == .paused { return "已暂停写入，系统录音指示灯仍会显示" }
        if model.testing { return "对着麦克风说几句话，试音不会保存。" }
        if model.active && model.meter.seconds >= 3 && model.withMic && !model.meter.micInput {
            return "麦克风未返回音频，请停止后换一个输入设备并试音。"
        }
        if model.active && model.meter.seconds >= 4 && !model.meter.micHeard &&
            (model.micMode == .on || model.micState == .speaking) {
            return "已允许录麦，但还没有声音。请检查麦克风或换设备试音。"
        }
        if model.source == .microphone { return "只录所选麦克风，可随时暂停、继续。停止后保存一份完整录音。" }
        if model.source == .system {
            return model.micMode == .on ? "录入全部系统声音和麦克风，包括通知音。建议戴耳机。" : "录入全部系统声音，包括通知音。需要旁白时请开启麦克风。"
        }
        if model.active && model.meter.seconds >= 8 && !model.meter.heard && model.micMode == .off {
            return "尚未收到播放声音。单人试录可开启麦克风。"
        }
        if model.micMode == .follow {
            if model.active {
                switch model.micState {
                case .speaking: return model.meter.micHeard ? "已录到麦克风声音。" : "已检测到开麦，等待麦克风声音。"
                case .muted: return "已检测到静音，暂不录入麦克风。"
                case .unknown: return "未读到开麦状态，暂不录麦。请展开会议工具栏。"
                }
            }
            return "对方共享的声音随会议录入。自己共享时，选择播放应用，并在腾讯会议勾选「同时共享电脑声音」。"
        }
        if model.micMode == .on {
            if model.active && model.meter.seconds >= 12 && !model.meter.micHeard {
                return "尚未检测到麦克风声音，请检查输入设备"
            }
            return "会议内静音时也会录到自己。建议戴耳机，减少回声。"
        }
        return "麦克风已关闭，只录会议和所选共享声音。"
    }
    var uncertain:Bool { model.stage == .recording && model.micMode == .follow && model.micState == .unknown }
    var body: some View {
        VStack(spacing:0) {
            header
            recorder
            VStack(spacing:0) {
                settings
                library
            }.padding(.horizontal,22)
        }
        .frame(width:564)
        .padding(.bottom,18)
        .background {
            ZStack(alignment:.top) {
                Color(rgb:0xF6F7FC)
                LinearGradient(colors:[Color(rgb:0xEBECFF),Color(rgb:0xF1F3FF),Color(rgb:0xF6F7FC)],
                               startPoint:.top,endPoint:.bottom).frame(height:360)
                RadialGradient(colors:[Color(rgb:0xD6EDFF),.clear],center:.leading,startRadius:0,endRadius:265)
                    .frame(height:320).opacity(0.88)
                RadialGradient(colors:[Color(rgb:0xEBDFFF),.clear],center:.trailing,startRadius:0,endRadius:270)
                    .frame(height:320)
            }
            .mask(LinearGradient(stops:[.init(color:.black,location:0),.init(color:.black,location:0.30),
                 .init(color:.clear,location:0.43)],startPoint:.top,endPoint:.bottom))
            .background(Color(rgb:0xF6F7FC)).ignoresSafeArea()
        }
        .preferredColorScheme(.light).foregroundStyle(ink).tint(iris)
        .buttonStyle(.plain)
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in model.refresh(); model.refreshDevices(); model.refreshApps() }
        .alert(item:$model.notice) { n in
            if let pane = n.settings {
                return Alert(title:Text("需要系统权限"),message:Text(n.message),
                    primaryButton:.default(Text("打开系统设置")) {
                        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_"+pane) {
                            NSWorkspace.shared.open(url)
                        }
                    },secondaryButton:.cancel(Text("稍后")))
            }
            return Alert(title:Text("会议录音"),message:Text(n.message),dismissButton:.default(Text("知道了")))
        }
    }

    var header: some View {
        HStack(spacing:9) {
            HStack(spacing:2.5) {
                ForEach([9,18,27,14,21,10],id:\.self) { h in
                    Capsule().frame(width:3.6,height:CGFloat(h))
                }
            }.foregroundStyle(brand)
            Text("会议录音").font(.system(size:19,weight:.bold))
            if let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String {
                Text("v"+version).font(.system(size:11,weight:.medium,design:.rounded)).foregroundStyle(iris)
                    .padding(.horizontal,7).frame(height:19).background(iris.opacity(0.075),in:Capsule())
            }
            Spacer()
            Button { model.open(model.root) } label: {
                HStack(spacing:6) {
                    Image(systemName:"folder").font(.system(size:13,weight:.medium))
                    Text("打开文件夹").font(.system(size:12,weight:.medium))
                }.padding(.horizontal,12).frame(height:29)
                 .background(.white.opacity(0.57),in:Capsule())
                 .overlay(Capsule().stroke(.white.opacity(0.84)))
            }.help(model.root.path)
        }.padding(.horizontal,24).padding(.top,6).frame(height:52)
    }

    var recorder:some View {
        ZStack {
            Ribbon().frame(height:168).offset(y:-8).allowsHitTesting(false)
            VStack(spacing:0) {
                HStack(spacing:7) {
                    let dot = model.stage == .recording ? red : model.stage == .paused ? Color.orange : Color(rgb:0x18B493)
                    Circle().fill(dot).frame(width:7,height:7)
                        .background(Circle().fill(dot.opacity(0.14)).padding(-3))
                    Text(status).font(.system(size:13,weight:.medium)).foregroundStyle(muted)
                }.frame(height:20)
                Text(duration(model.meter.seconds)).font(.system(size:55,weight:.medium,design:.rounded))
                    .monospacedDigit().tracking(0.8).frame(height:70)
                ZStack {
                    if model.active || model.testing {
                        LiveWave(samples:model.bars,probe:model.testing ? model.probeLevel : nil)
                            .frame(width:211,height:17).offset(y:-3)
                    }
                }.frame(height:30)
                HStack(spacing:12) {
                    if model.active {
                        Button { model.togglePause() } label: {
                            Label(model.stage == .paused ? "继续" : "暂停",systemImage:model.stage == .paused ? "play.fill" : "pause.fill")
                                .frame(width:103,height:43).background(.white,in:Capsule())
                        }.foregroundStyle(iris)
                        Button { model.stop() } label: {
                            Label("停止并保存",systemImage:"stop.fill").foregroundStyle(.white)
                                .frame(width:150,height:43).background(red,in:Capsule())
                        }
                    } else {
                        Button { model.start() } label: {
                            HStack(spacing:9) {
                                if model.stage == .ready {
                                    Image(systemName:"record.circle").font(.system(size:19,weight:.semibold))
                                } else { ProgressView().controlSize(.small).colorScheme(.dark) }
                                Text(model.stage == .ready ? "开始录音" : status)
                            }.padding(.horizontal,25).frame(minWidth:164,minHeight:45)
                             .foregroundStyle(.white).background(brand,in:Capsule())
                             .overlay(Capsule().stroke(.white.opacity(0.32),lineWidth:1))
                             .shadow(color:iris.opacity(0.22),radius:10,y:5)
                        }.disabled(model.stage != .ready || model.testing)
                    }
                }.font(.system(size:15,weight:.semibold))
            }
        }.frame(height:199)
    }

    var settings:some View {
        VStack(spacing:0) {
            VStack(spacing:0) {
                configRow("speaker.wave.2","录音来源") {
                    if model.active && model.source != .microphone {
                        Text(model.meter.heard ? "已收到" : "等待声音").font(.caption).foregroundStyle(muted)
                        Level(value:model.stage == .recording ? model.meter.system : 0)
                    }
                    Choice(label:model.tencent && model.sharing != .off ? "腾讯会议 ＋ 共享声音" : model.source.rawValue,
                           selection:$model.source,options:RecordingSource.allCases.map{($0,$0.rawValue)})
                        .disabled(model.stage != .ready || model.testing)
                }
                rule
                if model.tencent {
                    configRow("rectangle.on.rectangle","本机共享声音") {
                        Text(model.sharing == .off ? "自己共享时选择" : model.sharing == .system ? "含通知音，结束共享后请关闭" : "含该应用所有窗口，分享后请关闭")
                            .font(.system(size:11)).foregroundStyle(model.sharing == .off ? muted : iris)
                        SharingMenu(model:model)
                    }
                    rule
                }
                if model.source != .microphone {
                    configRow("mic","我的麦克风") {
                        if model.active && model.micMode == .follow {
                            Text(model.micState == .speaking ? "已开麦" : model.micState == .muted ? "已静音" : "未录麦")
                                .font(.caption).foregroundStyle(uncertain ? .orange : sea)
                        }
                        if model.active && model.withMic { Level(value:model.stage == .recording ? model.meter.mic : 0) }
                        Choice(label:model.micMode.rawValue,selection:$model.micMode,
                               options:MicMode.allCases.filter{model.tencent || $0 != .follow}.map{($0,$0.rawValue)})
                            .disabled(model.stage != .ready && !(model.active && model.withMic))
                    }
                    rule
                }
                configRow("waveform","输入设备") {
                    if model.source == .microphone && model.active { Level(value:model.stage == .recording ? model.meter.mic : 0) }
                    else if model.testing { Level(value:model.probeLevel) }
                    else if !model.probeResult.isEmpty && model.stage == .ready {
                        Text(model.probeResult).foregroundStyle(muted).font(.caption).lineLimit(1)
                    }
                    Button(model.testing ? "试音中" : "试音") { model.testInput() }
                        .buttonStyle(SoftButton()).disabled(model.stage != .ready || model.testing)
                    Choice(label:inputName,selection:$model.inputID,
                           options:[("","默认 · "+model.defaultName)] + model.devices.map{($0.uniqueID,$0.localizedName)})
                        .onChange(of:model.inputID) { _,_ in model.probeResult = "" }
                        .disabled(model.stage != .ready || model.testing)
                }
                rule
                configRow("person.2","自动转写并区分说话人") {
                    Toggle("自动转写",isOn:$model.automatic).labelsHidden().toggleStyle(.switch)
                        .controlSize(.small).tint(iris).disabled(model.stage != .ready)
                }
                rule
                storageRow
            }.padding(.horizontal,17).padding(.vertical,3)
            HStack(spacing:7) {
                Image(systemName:uncertain ? "exclamationmark.triangle" : "info.circle")
                Text(hint).lineLimit(2).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:0)
                if uncertain {
                    Button("手动录麦") {
                        let alert = NSAlert()
                        alert.messageText = "本次持续录制麦克风？"
                        alert.informativeText = "在腾讯会议里静音后仍会录入你的声音。可随时在“我的麦克风”中关闭。"
                        alert.addButton(withTitle:"持续录制")
                        alert.addButton(withTitle:"取消")
                        if alert.runModal() == .alertFirstButtonReturn { model.micMode = .on }
                    }.buttonStyle(SoftButton())
                }
            }.font(.system(size:12)).foregroundStyle(uncertain ? Color(rgb:0xA94E09) : muted)
             .padding(.horizontal,18).frame(height:39).background(uncertain ? Color.orange.opacity(0.09) : iris.opacity(0.038))
        }.surface()
    }
    var inputName:String {
        if model.inputID.isEmpty { return "默认 · " + model.defaultName }
        return model.devices.first{$0.uniqueID == model.inputID}?.localizedName ?? "已断开，请重选"
    }
    func configRow<Content:View>(_ icon:String,_ title:String,@ViewBuilder content:()->Content) -> some View {
        HStack(spacing:10) {
            Image(systemName:icon).font(.system(size:15,weight:.medium)).foregroundStyle(iris).frame(width:20)
            Text(title).font(.system(size:13.5,weight:.medium)).fixedSize()
            Spacer(minLength:3)
            content()
        }.frame(height:36)
    }
    var rule:some View { Rectangle().fill(edge).frame(height:0.6).padding(.leading,30) }
    var storageRow:some View {
        configRow("folder","保存位置") {
            if model.folderChanged {
                Label("已生效",systemImage:"checkmark.circle.fill").font(.caption).foregroundStyle(sea).fixedSize()
            }
            Button { model.open(model.root) } label: {
                Text((model.root.path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size:13)).lineLimit(1).truncationMode(.middle).foregroundStyle(muted)
            }.help(model.root.path)
            Button("更改") { model.changeFolder() }.buttonStyle(SoftButton()).disabled(model.stage != .ready)
            if model.root.path != model.storage.home.path {
                Menu {
                    Button("恢复默认位置") { model.changeFolder(reset:true) }
                    Divider()
                    ForEach(model.storage.locations.filter{$0.path != model.root.path && $0.path != model.storage.home.path},id:\.self) { url in
                        Button(url.path) {
                            do { try model.selectFolder(url) }
                            catch { model.notice = Notice(message:error.localizedDescription) }
                        }
                    }
                } label:{ Image(systemName:"ellipsis.circle").foregroundStyle(muted) }
                .smallMenu().disabled(model.stage != .ready).help("切换保存位置")
            }
        }
    }
    var library:some View {
        VStack(spacing:10) {
            HStack(spacing:8) {
                Text("最近录音").font(.system(size:16,weight:.semibold))
                if !model.recent.isEmpty {
                    Text(String(model.recent.count)).font(.system(size:11,weight:.medium,design:.rounded))
                        .foregroundStyle(muted).padding(.horizontal,6).frame(height:17)
                        .background(edge,in:Capsule())
                }
                Spacer()
                if !model.jobs.isEmpty {
                    ProgressView().controlSize(.small)
                    Text(model.progress).foregroundStyle(iris)
                } else { Text(model.message).foregroundStyle(muted).lineLimit(1) }
            }.padding(.horizontal,2).font(.system(size:12)).frame(height:21)
            ZStack {
                if model.recent.isEmpty {
                    VStack(spacing:9) {
                        Image(systemName:"waveform").font(.system(size:24)).foregroundStyle(iris.opacity(0.65))
                        Text("录音和文字稿会显示在这里").foregroundStyle(muted)
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing:0) {
                            ForEach(model.recent,id:\.self) { dir in
                                RecordingRow(model:model,dir:dir)
                            }
                        }
                    }
                }
            }.frame(maxWidth:.infinity).frame(height:141).surface()
        }.padding(.top,18)
    }
}

private extension View {
    func surface() -> some View {
        self.background(.white).clipShape(RoundedRectangle(cornerRadius:17))
            .overlay(RoundedRectangle(cornerRadius:17).stroke(Color(rgb:0xDDE1F1).opacity(0.74),lineWidth:0.8))
            .shadow(color:Color(rgb:0x424976).opacity(0.05),radius:8,y:3)
    }
    func smallMenu() -> some View {
        menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }
}

private struct SoftButton:ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration:Configuration) -> some View {
        configuration.label.font(.system(size:12,weight:.medium)).fixedSize()
            .foregroundStyle(iris).padding(.horizontal,10).frame(height:24)
            .background(iris.opacity(configuration.isPressed ? 0.18 : 0.078),in:RoundedRectangle(cornerRadius:8))
            .opacity(enabled ? 1 : 0.5)
    }
}
private struct Choice<T:Hashable>:View {
    let label:String
    @Binding var selection:T
    let options:[(T,String)]
    var body:some View {
        Menu {
            ForEach(options.indices,id:\.self) { index in
                let option = options[index]
                Button { selection = option.0 } label: {
                    if selection == option.0 { Label(option.1,systemImage:"checkmark") }
                    else { Text(option.1) }
                }
            }
        } label: {
            Text(label.count > 16 ? String(label.prefix(7)) + "…" + String(label.suffix(7)) : label)
                .font(.system(size:13)).lineLimit(1)
        }.menuStyle(.borderlessButton).fixedSize().tint(Color(rgb:0x4C5270)).help(label)
    }
}
private struct Level: View {
    let value:Float
    var body:some View {
        HStack(spacing:2) {
            ForEach(0..<10,id:\.self) { i in
                Capsule().fill(sqrt(value)*16 > Float(i) ? sea : edge).frame(width:3,height:11)
            }
        }
    }
}

private struct RecordingRow:View {
    @ObservedObject var model:Session
    let dir:URL
    @State private var length = ""
    @State private var hover = false
    private var queued:Bool { model.jobs.contains(where:{$0.url == dir}) }
    private var done:Bool { model.exists(dir,"文字稿.txt") }
    private var audio:URL { dir.appendingPathComponent(model.exists(dir,"完整录音.wav") ? "完整录音.wav" : "会议声音.wav") }
    private var parts:[String] { dir.lastPathComponent.components(separatedBy:" ") }
    private var title:String {
        guard parts.count > 2 else { return dir.lastPathComponent }
        return parts.dropFirst(2).joined(separator:" ")
    }
    private var time:String {
        guard parts.count > 2 else { return "" }
        return parts[0].replacingOccurrences(of:"-",with:"/")+"  "+parts[1].replacingOccurrences(of:".",with:":")
    }
    var body:some View {
        HStack(spacing:12) {
            Button { model.open(audio) } label: {
                Image(systemName:"play.fill").font(.system(size:11))
                    .offset(x:1).foregroundStyle(hover ? .white : iris)
                    .frame(width:29,height:29).background(hover ? iris : Color(rgb:0xEFEDFF),in:Circle())
            }.help("播放录音")
            Text(title).font(.system(size:13,weight:.medium)).lineLimit(1)
            Text(time).monospacedDigit().foregroundStyle(muted).font(.system(size:12))
            Spacer(minLength:0)
            Text(length).font(.system(size:12,weight:.medium,design:.rounded)).monospacedDigit().foregroundStyle(muted)
            if queued { Text("转写中").foregroundStyle(muted).font(.caption) }
            else {
                Button {
                    if done { model.open(dir.appendingPathComponent("文字稿.txt")) }
                    else { model.enqueue(dir) }
                } label: {
                    HStack(spacing:4) {
                        Image(systemName:done ? "doc.text" : "text.bubble")
                        Text(done ? "文字稿" : "转写")
                    }.font(.system(size:12,weight:.medium)).foregroundStyle(iris).frame(width:59)
                }
            }
            Button { model.open(dir) } label:{ Image(systemName:"folder").foregroundStyle(muted) }
                .help("查看录音和字幕")
            Menu {
                Button("自动判断人数并转写") { model.enqueue(dir) }
                Menu(model.exists(dir,"会议声音.wav") && model.exists(dir,"麦克风.wav") ? "指定对端人数" : "指定说话人总数") {
                    ForEach(1...12,id:\.self) { n in
                        Button("\(n) 人") { model.enqueue(dir,count:n) }
                    }
                }
            } label: { Image(systemName:"ellipsis").foregroundStyle(muted) }
                .smallMenu().disabled(queued).help("转写选项")
        }.padding(.horizontal,16).frame(height:47)
         .background(hover ? iris.opacity(0.034) : Color.clear)
         .overlay(alignment:.bottom) { Rectangle().fill(edge).frame(height:0.6).padding(.leading,56) }
         .onHover { hover = $0 }
         .task(id:dir) {
            let url = audio
            length = await Task.detached(priority:.utility) {
                guard let f = try? AVAudioFile(forReading:url), f.processingFormat.sampleRate > 0 else { return "" }
                let t = Int(Double(f.length)/f.processingFormat.sampleRate)
                return t >= 3600 ? duration(t) : String(duration(t).suffix(5))
            }.value
         }
    }
}

private struct LiveWave:View {
    let samples:[Float]
    let probe:Float?
    var body:some View {
        Canvas { ctx,size in
            let step = size.width/CGFloat(samples.count)
            for (i,v) in samples.enumerated() {
                let amplitude = probe.map { $0 * (0.6 + 0.4*sin(Float(i)*0.65)) } ?? v
                let h = max(2,min(1,CGFloat(sqrt(amplitude))*2.5)*size.height)
                let bar = CGRect(x:CGFloat(i)*step,y:(size.height-h)/2,width:1.7,height:h)
                ctx.fill(Path(roundedRect:bar,cornerRadius:1),with:.color(iris.opacity(0.65)))
            }
        }
    }
}

// A static, tapered ribbon frames the clock. The central meter uses live samples only.
private struct Ribbon:View {
    var body:some View {
        Canvas { ctx,size in
            let w = size.width
            for side in 0...1 {
                let left = side == 0
                let origin = CGPoint(x:left ? 0 : w,y:0)
                let end = CGPoint(x:left ? 153 : w-153,y:0)
                let tones:[Color] = left ? [Color(rgb:0x2DABFF),Color(rgb:0x6071FF),Color(rgb:0x936AFF)]
                                          : [Color(rgb:0xCE77FC),Color(rgb:0x8F60FD),Color(rgb:0x6581FF)]
                for i in 0...44 {
                    let t = CGFloat(i)/44
                    func point(_ x:CGFloat,_ y:CGFloat) -> CGPoint {
                        CGPoint(x:left ? x : w-x,y:left ? y : 169-y)
                    }
                    var path = Path()
                    path.move(to:point(-8,43+95*t))
                    path.addCurve(to:point(78,80-33*t),
                                  control1:point(28,14+160*t),control2:point(50,106-85*t))
                    path.addCurve(to:point(158,94+3*t),
                                  control1:point(106,54+19*t),control2:point(104,143-70*t))
                    let grad = Gradient(stops:[
                        .init(color:tones[0].opacity(0.44),location:0),
                        .init(color:tones[1].opacity(0.62),location:0.42),
                        .init(color:tones[2].opacity(0.25),location:0.70),
                        .init(color:tones[2].opacity(0),location:1)
                    ])
                    ctx.stroke(path,with:.linearGradient(grad,startPoint:origin,endPoint:end),lineWidth:0.68)
                }
            }
        }
    }
}
