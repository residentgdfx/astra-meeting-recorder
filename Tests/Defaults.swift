import AppKit
@main struct DefaultsTest {
    @MainActor static func main() {
        let s = Session()
        precondition(s.tencent && s.micMode == .follow && s.automatic)
        precondition(MicState.action("静音 (⌘D)") == .speaking)
        precondition(MicState.action("解除静音（⌘D）") == .muted)
        precondition(MicState.action("Unmute") == .muted)
        precondition(MicState.action("全体静音") == .unknown)
        precondition(MicState.action("静音某位参会人") == .unknown)
        precondition(MicState.action("") == .unknown)
        print("通过：默认仅腾讯会议、跟随开麦、自动转写；识别静音、解除静音和未知按钮。")
    }
}
