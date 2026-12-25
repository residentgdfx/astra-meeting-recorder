import AppKit
@main struct ToolbarTest {
    static func main() {
        let box = CGRect(x:0.1,y:0.2,width:0.04,height:0.1)
        let other = ("开启视频",box.offsetBy(dx:0.07,dy:0.01))
        precondition(MeetingToolbar.interpret([("静音",box),other]) == .speaking)
        precondition(MeetingToolbar.interpret([("解除静音",box),other]) == .muted)
        precondition(MeetingToolbar.interpret([("静音",box)]) == .unknown)
        precondition(MeetingToolbar.interpret([("静音",box.offsetBy(dx:0,dy:0.4)),other]) == .unknown)
        var sawControls = false
        let share = ("暂停共享",box.offsetBy(dx:0.35,dy:0))
        precondition(MeetingToolbar.interpret([("解除静音",box),share]) == .muted)
        precondition(MeetingToolbar.interpret([other,share],onToolbar:{sawControls=true}) == .unknown)
        precondition(sawControls)
        if CommandLine.arguments.count > 1 {
            let src = CGImageSourceCreateWithURL(URL(fileURLWithPath:CommandLine.arguments[1]) as CFURL,nil)!
            let image = CGImageSourceCreateImageAtIndex(src,0,nil)!
            let b = image.cropping(to:CGRect(x:0,y:1032,width:1778,height:164))!
            let state = MeetingToolbar.recognize(b)
            print("腾讯会议按钮识别",state)
            precondition(state == .speaking)
        }
        print("开麦、静音、非工具栏文字测试通过")
    }
}
