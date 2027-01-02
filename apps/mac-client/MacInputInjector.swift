import AppKit
import CoreGraphics

enum MacPermissions {
    static var hasScreenRecording: Bool {
        CGPreflightScreenCaptureAccess()
    }
    static var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }
    static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }
    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    static func openAccessibilitySettings() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Injects incoming remote keyboard and mouse events into macOS via CGEvent.
/// Tracks all held keys/buttons per session and releases them in reverse order.
final class MacInputInjector {
    var ctrlAsCommand = true

    private var heldKeys: [CGKeyCode] = []
    private var heldButtons: [Int] = []
    private var modifiers: CGEventFlags = []
    private var lastPoint: CGPoint = .zero
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint: CGPoint = .zero
    private var lastClickButton: Int = -1
    private var clickCount: Int64 = 0
    private var wheelRemX: Double = 0
    private var wheelRemY: Double = 0

    static func consumeWheelPixels(dx: Int, dy: Int, remX: inout Double, remY: inout Double) -> (px: Int32, py: Int32) {
        remY += Double(dy) / 1.5
        remX += Double(-dx) / 1.5
        let py = Int32(min(32767.0, max(-32767.0, remY)).rounded(.towardZero))
        let px = Int32(min(32767.0, max(-32767.0, remX)).rounded(.towardZero))
        remY -= Double(py)
        remX -= Double(px)
        return (px, py)
    }

    // Reverse map from PC Scan Set 1 (bit 8 = extended E0) to macOS virtual key code.
    private static let scanToMac: [Int: CGKeyCode] = {
        var map: [Int: CGKeyCode] = [:]
        for (macKey, pcScan) in RemoteKeys.scans {
            map[pcScan] = macKey
        }
        map[0x2A] = 56  // Left Shift
        map[0x36] = 60  // Right Shift
        map[0x38] = 58  // Left Alt -> Option
        map[0x138] = 61 // Right Alt -> Right Option
        map[0x3A] = 57  // Caps Lock
        return map
    }()

    private func macKeyCode(scan: Int, extended: Bool) -> CGKeyCode? {
        let code = extended ? (scan | 0x100) : scan
        switch code {
        case 0x1D: return ctrlAsCommand ? 55 : 59   // Left Ctrl -> Command or Control
        case 0x11D: return ctrlAsCommand ? 54 : 62  // Right Ctrl -> Right Command or Right Control
        case 0x15B: return ctrlAsCommand ? 59 : 55  // Left Win -> Control or Command
        case 0x15C: return ctrlAsCommand ? 62 : 54  // Right Win -> Right Control or Right Command
        default: return Self.scanToMac[code]
        }
    }

    private func modifierFlag(for key: CGKeyCode) -> CGEventFlags? {
        switch key {
        case 55, 54: return .maskCommand
        case 59, 62: return .maskControl
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        default: return nil
        }
    }

    private func displayBounds() -> CGRect {
        CGDisplayBounds(CGMainDisplayID())
    }

    func apply(_ msg: [String: Any]) {
        guard let type = msg["type"] as? String else { return }
        switch type {
        case "move":
            guard let x = (msg["x"] as? NSNumber)?.doubleValue,
                  let y = (msg["y"] as? NSNumber)?.doubleValue,
                  (0...1).contains(x), (0...1).contains(y) else { return }
            let bounds = displayBounds()
            let pt = CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
            postMove(pt)
        case "relative":
            guard let dx = (msg["dx"] as? NSNumber)?.doubleValue,
                  let dy = (msg["dy"] as? NSNumber)?.doubleValue else { return }
            let bounds = displayBounds()
            let current = CGEvent(source: nil)?.location ?? lastPoint
            let next = CGPoint(
                x: min(bounds.maxX - 1, max(bounds.minX, current.x + dx)),
                y: min(bounds.maxY - 1, max(bounds.minY, current.y + dy))
            )
            postMove(next, deltaX: Int64(dx), deltaY: Int64(dy))
        case "button":
            guard let button = (msg["button"] as? NSNumber)?.intValue,
                  (0...4).contains(button),
                  let down = msg["down"] as? Bool else { return }
            if let x = (msg["x"] as? NSNumber)?.doubleValue,
               let y = (msg["y"] as? NSNumber)?.doubleValue,
               (0...1).contains(x), (0...1).contains(y) {
                let bounds = displayBounds()
                lastPoint = CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
            } else {
                lastPoint = CGEvent(source: nil)?.location ?? lastPoint
            }
            postButton(button, down: down, at: lastPoint)
        case "wheel":
            let dx = (msg["dx"] as? NSNumber)?.intValue ?? 0
            let dy = (msg["dy"] as? NSNumber)?.intValue ?? 0
            let (px, py) = Self.consumeWheelPixels(dx: dx, dy: dy, remX: &wheelRemX, remY: &wheelRemY)
            guard px != 0 || py != 0 else { return }
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: py, wheel2: px, wheel3: 0) {
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                ev.flags = modifiers
                ev.post(tap: .cghidEventTap)
            }
        case "key":
            guard let scan = (msg["scan"] as? NSNumber)?.intValue,
                  let down = msg["down"] as? Bool else { return }
            let ext = (msg["extended"] as? Bool) ?? false
            guard let macCode = macKeyCode(scan: scan, extended: ext) else { return }
            postKey(macCode, down: down)
        case "text":
            guard let text = msg["text"] as? String, !text.isEmpty else { return }
            let utf16 = Array(text.utf16)
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        case "release":
            releaseAll()
        default:
            break
        }
    }

    private func postMove(_ pt: CGPoint, deltaX: Int64 = 0, deltaY: Int64 = 0) {
        lastPoint = pt
        let eventType: CGEventType
        let btn: CGMouseButton
        if heldButtons.contains(0) {
            eventType = .leftMouseDragged; btn = .left
        } else if heldButtons.contains(1) {
            eventType = .rightMouseDragged; btn = .right
        } else if let other = heldButtons.last {
            eventType = .otherMouseDragged; btn = CGMouseButton(rawValue: UInt32(other)) ?? .center
        } else {
            eventType = .mouseMoved; btn = .left
        }
        if let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: pt, mouseButton: btn) {
            ev.flags = modifiers
            if deltaX != 0 || deltaY != 0 {
                ev.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
                ev.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
            }
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postButton(_ button: Int, down: Bool, at pt: CGPoint) {
        if down {
            if heldButtons.contains(button) { return }
            heldButtons.append(button)
            let now = CACurrentMediaTime()
            let dist = hypot(pt.x - lastClickPoint.x, pt.y - lastClickPoint.y)
            if button == lastClickButton && (now - lastClickTime) <= NSEvent.doubleClickInterval && dist <= 8 {
                clickCount = min(clickCount + 1, 3)
            } else {
                clickCount = 1
            }
            lastClickTime = now
            lastClickPoint = pt
            lastClickButton = button
        } else {
            guard let idx = heldButtons.firstIndex(of: button) else { return }
            heldButtons.remove(at: idx)
        }
        let type: CGEventType
        let cgBtn: CGMouseButton
        switch button {
        case 0:
            type = down ? .leftMouseDown : .leftMouseUp; cgBtn = .left
        case 1:
            type = down ? .rightMouseDown : .rightMouseUp; cgBtn = .right
        default:
            type = down ? .otherMouseDown : .otherMouseUp; cgBtn = CGMouseButton(rawValue: UInt32(button)) ?? .center
        }
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.flags = modifiers
            ev.setIntegerValueField(.mouseEventClickState, value: max(1, clickCount))
            if button >= 2 {
                ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            }
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postKey(_ key: CGKeyCode, down: Bool) {
        if down {
            if !heldKeys.contains(key) { heldKeys.append(key) }
        } else {
            if let idx = heldKeys.firstIndex(of: key) { heldKeys.remove(at: idx) }
        }
        if let flag = modifierFlag(for: key) {
            if down { modifiers.insert(flag) } else { modifiers.remove(flag) }
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) {
                ev.type = .flagsChanged
                ev.flags = modifiers
                ev.post(tap: .cghidEventTap)
            }
            return
        }
        if let ev = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) {
            ev.flags = modifiers
            ev.post(tap: .cghidEventTap)
        }
    }

    func showDesktop() {
        DispatchQueue.main.async {
            for app in NSWorkspace.shared.runningApplications {
                if app.activationPolicy == .regular && app.bundleIdentifier != "com.apple.finder" && !app.isHidden {
                    app.hide()
                }
            }
        }
    }

    func releaseAll() {
        for btn in heldButtons.reversed() {
            postButton(btn, down: false, at: lastPoint)
        }
        heldButtons.removeAll()
        for key in heldKeys.reversed() {
            postKey(key, down: false)
        }
        heldKeys.removeAll()
        modifiers = []
        wheelRemX = 0
        wheelRemY = 0
    }
}
