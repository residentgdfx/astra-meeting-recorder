import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

enum MicMode: String, CaseIterable {
    case follow = "跟随会议开麦"
    case on = "持续录制"
    case off = "关闭麦克风录音"
}
enum MicState: Equatable {
    case speaking, muted, unknown

    // "Mute" is an action, so the microphone is currently open.
    static func action(_ raw: String) -> MicState {
        let text = raw.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        let base = text.components(separatedBy:CharacterSet(charactersIn:"(（[【\t\n⌘")).first?
            .trimmingCharacters(in:.whitespaces) ?? ""
        switch base {
        case "静音","静音麦克风","关闭麦克风","闭麦","靜音","關閉麥克風","mute","mute audio","mute microphone":
            return .speaking
        case "解除静音","取消静音","打开麦克风","开启麦克风","开麦","申请解除静音","申请发言","解除靜音",
             "開啟麥克風","unmute","unmute audio","unmute microphone":
            return .muted
        default: return .unknown
        }
    }
}

// Restrict local recognition to the Tencent toolbar. Never save or transmit an image.
enum MeetingToolbar {
    // Use window coordinates throughout. With a cropped sourceRect, even a single-window
    // snapshot can lose the off-screen part of the toolbar. Ask WindowServer for the
    // unclipped window, then pass only the bottom strip to Vision, never the desktop.
    static func read(window: SCWindow, onToolbar: (() -> Void)? = nil) async -> MicState {
        let size = window.frame.size
        guard size.width >= 320, size.height >= 52, !Task.isCancelled else { return .unknown }
        let filter = SCContentFilter(desktopIndependentWindow:window)
        let cfg = SCStreamConfiguration()
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        cfg.ignoreGlobalClipSingleWindow = true
        cfg.includeChildWindows = true
        let scale = min(2, 5120 / max(size.width,size.height))
        cfg.width = Int((size.width * scale).rounded())
        cfg.height = Int((size.height * scale).rounded())
        guard let frame = try? await SCScreenshotManager.captureImage(contentFilter:filter,configuration:cfg),
              !Task.isCancelled else { return .unknown }
        let height = min(frame.height,Int((82 * CGFloat(frame.height) / size.height).rounded(.up)))
        // Screen sharing may move the controls into a floating top toolbar.
        for y in [frame.height-height,0] {
            let strip = CGRect(x:0,y:y,width:frame.width,height:height)
            guard let image = frame.cropping(to:strip) else { continue }
            let state = recognize(image,onToolbar:onToolbar)
            if state != .unknown || frame.height == height { return state }
        }
        return .unknown
    }

    static func recognize(_ image:CGImage, onToolbar: (() -> Void)? = nil) -> MicState {
        if image.width > 720 {
            // Full-width OCR can drop a short label. Overlap slices so neighbouring
            // controls are seen together even when the toolbar is centred.
            for x in stride(from:0,to:image.width-280,by:420) {
                guard !Task.isCancelled else { return .unknown }
                let rect = CGRect(x:x,y:0,width:min(720,image.width-x),height:image.height)
                if let tile = image.cropping(to:rect) {
                    let state = recognize(tile,onToolbar:onToolbar)
                    if state != .unknown { return state }
                }
            }
            return .unknown
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans","en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.04
        do { try VNImageRequestHandler(cgImage:image).perform([request]) }
        catch { return .unknown }
        var buttons = [(String,CGRect)]()
        for item in request.results ?? [] {
            guard let text = item.topCandidates(1).first, text.confidence >= 0.55 else { continue }
            let label = text.string.replacingOccurrences(of:" ",with:"").lowercased()
            buttons.append((label,item.boundingBox))
        }
        return interpret(buttons,onToolbar:onToolbar)
    }

    static func interpret(_ buttons:[(String,CGRect)], onToolbar: (() -> Void)? = nil) -> MicState {
        // Require another meeting control on the same row to avoid matching chat messages.
        let peers:Set<String> = ["开启视频","关闭视频","打开视频","开始视频","開啟視頻","關閉視頻",
            "共享屏幕","共享屏","共享螢幕","停止共享","新的共享","暂停共享","结束共享","startvideo","stopvideo","sharescreen","聊天","应用"]
        let controls = buttons.filter { peers.contains($0.0) }
        if controls.contains(where:{ name,box in
            controls.contains { $0.0 != name && abs($0.1.midY-box.midY) < 0.09 }
        }) { onToolbar?() }
        var result = MicState.unknown
        for (label,box) in buttons where box.midY < 0.62 {
            let state = MicState.action(label)
            guard state != .unknown, buttons.contains(where: { other,rect in
                peers.contains(other) && rect.midX > box.midX && abs(rect.midY-box.midY) < 0.09
            }) else { continue }
            if state == .muted { return .muted }
            if box.minX < 0.025 { continue } // A clipped unmute label may look like mute.
            result = state
        }
        return result
    }
}

final class TencentMicMonitor: @unchecked Sendable {
    private(set) var sawControls = false
    private var cached: AXUIElement?
    private var lastScan: TimeInterval = -10
    private var task: Task<Void,Never>?
    private var windows:[SCWindow] = []
    private var lastWindows = -10.0
    private var selectedID: CGWindowID?
    private let update: (MicState) -> Void
    init(update:@escaping (MicState)->Void) { self.update = update }

    func start() {
        task = Task.detached(priority:.userInitiated) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let state = await self.sample()
                if Task.isCancelled { return }
                self.update(state)
                try? await Task.sleep(nanoseconds:180_000_000)
            }
        }
    }
    func stop() { task?.cancel(); task = nil }
    deinit { stop() }

    // Called serially. A missing accessibility tree is common with custom meeting controls.
    func sample() async -> MicState {
        let accessible = read()
        if accessible != .unknown { return accessible }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastWindows > 2 {
            lastWindows = now
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:false) else {
                windows = []
                return .unknown
            }
            windows = content.windows.filter {
                $0.owningApplication?.bundleIdentifier == "com.tencent.meeting" &&
                $0.frame.width >= 320 && $0.frame.height >= 52
            }.sorted { a,b in
                if a.windowID == b.windowID { return false }
                if a.windowID == selectedID { return true }
                if b.windowID == selectedID { return false }
                if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
                return a.frame.width*a.frame.height > b.frame.width*b.frame.height
            }
        }
        for window in windows.prefix(3) {
            guard !Task.isCancelled else { return .unknown }
            let state = await MeetingToolbar.read(window:window) { self.sawControls = true }
            if state != .unknown {
                selectedID = window.windowID
                return state
            }
        }
        return .unknown
    }

    private func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value:CFTypeRef?
        guard AXUIElementCopyAttributeValue(el,name as CFString,&value) == .success else { return nil }
        return value
    }
    private func state(_ el: AXUIElement) -> MicState {
        guard (attr(el,kAXEnabledAttribute) as? Bool) != false else { return .unknown }
        var found = MicState.unknown
        for key in [kAXTitleAttribute,kAXDescriptionAttribute,kAXHelpAttribute] {
            guard let text = attr(el,key) as? String else { continue }
            let value = MicState.action(text)
            if value == .unknown { continue }
            if found != .unknown && found != value { return .unknown }
            found = value
        }
        return found
    }
    private func read() -> MicState {
        guard AXIsProcessTrusted() else { cached = nil; return .unknown }
        let now = ProcessInfo.processInfo.systemUptime
        if let el = cached, now-lastScan < 4 {
            let current = state(el)
            if current != .unknown { return current }
            cached = nil
        }
        if cached == nil && now-lastScan < 0.85 { return .unknown }
        lastScan = now
        cached = nil
        let clients = NSRunningApplication.runningApplications(withBundleIdentifier:"com.tencent.meeting")
        for app in clients {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax,0.1)
            var nodes = attr(ax,kAXWindowsAttribute) as? [AXUIElement] ?? []
            if let bar = attr(ax,kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() {
                nodes.insert(bar as! AXUIElement,at:0)
            }
            var index = 0
            var found: (AXUIElement,MicState)?
            while index < nodes.count && index < 380 {
                let el = nodes[index]; index += 1
                let role = attr(el,kAXRoleAttribute) as? String ?? ""
                switch role {
                case kAXButtonRole,kAXMenuItemRole,kAXCheckBoxRole,kAXMenuButtonRole:
                    let result = state(el)
                    if result != .unknown {
                        if let match = found, match.1 != result { return .unknown }
                        found = (el,result)
                    }
                    if role != kAXMenuItemRole { continue }
                case kAXTableRole,kAXListRole,kAXRowRole,kAXOutlineRole,kAXTextAreaRole,kAXTextFieldRole,
                     kAXStaticTextRole,kAXScrollAreaRole,"AXWebArea": continue
                default: break
                }
                if let children = attr(el,kAXChildrenAttribute) as? [AXUIElement] {
                    nodes.append(contentsOf:children.prefix(380))
                }
            }
            if let found { cached = found.0; return found.1 }
        }
        return .unknown
    }
}
