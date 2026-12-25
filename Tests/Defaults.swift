import AppKit
@main struct DefaultsTest {
    @MainActor static func main() {
        let key = "test.recorder."+UUID().uuidString
        let defaults = UserDefaults(suiteName:key)!
        defer { defaults.removePersistentDomain(forName:key) }
        let s = Session(defaults:defaults)
        precondition(s.tencent && s.micMode == .follow && s.automatic)
        precondition(MeetingCheck.result(mic:.follow,state:.unknown,sawControls:false,confirmed:false) == .missing)
        precondition(MeetingCheck.result(mic:.follow,state:.unknown,sawControls:true,confirmed:false) == .unknownMic)
        precondition(MeetingCheck.result(mic:.off,state:.unknown,sawControls:true,confirmed:false) == .ready)
        precondition(MeetingCheck.result(mic:.on,state:.unknown,sawControls:false,confirmed:true) == .ready)
        precondition(MeetingCheck.result(mic:.follow,state:.muted,sawControls:false,confirmed:false) == .ready)
        let browser = SharedAudio.application("test.browser","浏览器")
        precondition(browser.includes("com.tencent.meeting") && browser.includes("test.browser"))
        precondition(!browser.includes("test.chat") && !SharedAudio.off.includes("test.browser"))
        precondition(SharedAudio.off.includes("com.tencent.meeting.helper"))
        s.selectSharing(browser)
        precondition(s.sharing == browser)
        s.source = .system
        precondition(s.micMode == .off && s.sharing == .off)
        s.micMode = .on
        s.source = .meeting
        precondition(s.micMode == .follow)
        s.source = .system
        precondition(s.micMode == .on)
        s.source = .microphone
        precondition(s.micMode == .on)
        let restored = Session(defaults:defaults)
        precondition(restored.source == .microphone && restored.micMode == .on)
        restored.source = .meeting
        precondition(restored.micMode == .follow && restored.sharing == .off)
        precondition(MicState.action("静音 (⌘D)") == .speaking)
        precondition(MicState.action("解除静音（⌘D）") == .muted)
        precondition(MicState.action("Unmute") == .muted)
        precondition(MicState.action("全体静音") == .unknown)
        precondition(MicState.action("静音某位参会人") == .unknown)
        precondition(MicState.action("") == .unknown)
        print("通过：默认仅腾讯会议、跟随开麦、自动转写；识别静音、解除静音和未知按钮。")
    }
}
