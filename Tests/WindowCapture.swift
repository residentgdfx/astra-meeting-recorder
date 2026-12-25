import AppKit
import ScreenCaptureKit

// Optional GUI integration test. Only captures this process's own test window.
// To test real typography, optionally supply a local 1640 x 164 px toolbar strip.
@main struct WindowCaptureTest {
    @MainActor static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        guard let screen = NSScreen.screens.first else { throw Failure("No display") }
        let rect = NSRect(x:90,y:155,width:820,height:500)
        let board = NSWindow(contentRect:rect,styleMask:[.borderless],backing:.buffered,defer:false)
        let cover = NSWindow(contentRect:rect.insetBy(dx:-12,dy:-12),styleMask:[.borderless],backing:.buffered,defer:false)
        board.backgroundColor = .white
        cover.backgroundColor = .lightGray
        cover.level = .floating
        board.ignoresMouseEvents = true
        cover.ignoresMouseEvents = true
        let mic = NSTextField(labelWithString:"")
        let video = NSTextField(labelWithString:"开启视频")
        for label in [mic,video] {
            label.font = NSFont.systemFont(ofSize:12)
            label.textColor = .black
            label.frame = NSRect(x:label === mic ? 36:120,y:10,width:70,height:15)
            label.alignment = .center
            board.contentView!.addSubview(label)
        }
        let fixture = NSImageView(frame:NSRect(x:0,y:0,width:820,height:82))
        if CommandLine.arguments.count == 2 {
            let url = URL(fileURLWithPath:CommandLine.arguments[1])
            guard let src = CGImageSourceCreateWithURL(url as CFURL,nil),
                  let image = CGImageSourceCreateImageAtIndex(src,0,nil),
                  image.width == 1640, image.height == 164 else { throw Failure("Unexpected toolbar dimensions") }
            fixture.image = NSImage(cgImage:image,size:fixture.frame.size)
            board.contentView!.addSubview(fixture)
        }
        defer {board.orderOut(nil);cover.orderOut(nil)}
        let width = screen.frame.width
        let positions:[(String,NSPoint)] = [
            ("covered",rect.origin),
            ("left",NSPoint(x:-rect.width/2,y:155)),
            ("right",NSPoint(x:width-rect.width/2,y:155)),
            ("bottom",NSPoint(x:90,y:-rect.height/2))
        ]
        board.orderFrontRegardless()
        // Let the backing store reach WindowServer before hiding the test surface.
        try await Task.sleep(for:.milliseconds(250))
        cover.orderFrontRegardless()
        for (scenario,origin) in positions {
            board.setFrameOrigin(origin)
            for expected in [MicState.speaking,.muted,.speaking,.unknown] {
                // Use unambiguous standard labels to isolate the window capture test
                // from low-confidence OCR of two standalone CJK glyphs. The optional
                // toolbar fixture exercises the client’s actual Chinese open-mic label.
                mic.stringValue = expected == .speaking ? "Mute" : expected == .muted ? "解除静音" : ""
                fixture.isHidden = expected != .speaking
                mic.isHidden = !fixture.isHidden && fixture.image != nil
                video.isHidden = mic.isHidden
                board.displayIfNeeded()
                try await Task.sleep(for:.milliseconds(160))
                let content = try await SCShareableContent.currentProcess
                guard let item = content.windows.first(where:{$0.windowID==CGWindowID(board.windowNumber)}) else {
                    throw Failure("No test window")
                }
                if scenario == "covered" {
                    let ids = NSWindow.windowNumbers(options:[])?.map { $0.uint32Value } ?? []
                    guard cover.frame.contains(board.frame),let front = ids.firstIndex(of:CGWindowID(cover.windowNumber)),
                          let back = ids.firstIndex(of:item.windowID), front < back else { throw Failure("Missing cover") }
                } else {
                    let visible = board.frame.intersection(screen.frame)
                    guard abs(visible.width * visible.height / (rect.width*rect.height)-0.5) < 0.01 else {
                        throw Failure("Window is not half off screen")
                    }
                }
                var state = await MeetingToolbar.read(window:item)
                if expected != .unknown && state == .unknown {
                    // Allow a second frame while WindowServer catches up to the redraw.
                    try await Task.sleep(for:.milliseconds(180))
                    state = await MeetingToolbar.read(window:item)
                }
                guard state == expected else { throw Failure("\(scenario) expected \(expected), got \(state)") }
                print(scenario,state)
            }
        }
    }
    struct Failure:Error {
        let message:String
        init(_ message:String) { self.message = message }
    }
}
