import AppKit
import ApplicationServices

// Debug: which scroll method moves a Chromium / Electron transcript from the background?
extension Reader {
    /// `--debug-chat-scroll "pid@3,pidwin@6,key@9,hid@12"`: tries one method per step (each scrolls down) and logs how far the page anchor moved.
    /// pid: pixel wheel posted to the process; pidwin: the same with window-under-pointer fields and a scroll phase; key: arrow-down presses to the
    /// process; line: line-unit wheel to the process; hid: wheel on the HID tap at the transcript centre (needs the window on top).
    static func debugChatScroll(_ mode: String) {
        guard let t = Reader.shared.target, let s = ScrollTracker.shared.latest else { appLog("debug-chat-scroll: no target / tracker"); return }
        let before = AXFirefox.anchorY()
        let p = CGPoint(x: s.viewport.midX, y: s.viewport.midY)
        switch mode {
        case "key": for _ in 0..<3 { Reader.postKey(125, pid: t.pid); Thread.sleep(forTimeInterval: 0.016) }
        case "hid":
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -120, wheel2: 0, wheel3: 0); e?.location = p; e?.post(tap: .cghidEventTap)
        case "hidwarp":
            let saved = CGEvent(source: nil)?.location ?? p
            CGWarpMouseCursorPosition(p)
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -120, wheel2: 0, wheel3: 0); e?.location = p; e?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.1)
            CGWarpMouseCursorPosition(saved)
        case "line":
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0); e?.location = p; e?.postToPid(t.pid)
        case "pidwin":
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -120, wheel2: 0, wheel3: 0) {
                e.location = p
                e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(t.windowID))
                e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(t.windowID))
                e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
                e.postToPid(t.pid)
            }
        default:
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -120, wheel2: 0, wheel3: 0) {
                e.location = p; e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); e.postToPid(t.pid)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            let after = AXFirefox.anchorY()
            appLog("debug-chat-scroll: \(mode): anchor \(before.map { Int($0) } ?? -1) -> \(after.map { Int($0) } ?? -1)")
        }
    }
}
