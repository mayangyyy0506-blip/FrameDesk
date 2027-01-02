import AppKit

// A Command equivalent can consume the matching key-up before the responder
// chain sees it. Handle releases in this window only, while the canvas owns focus.
final class DeskWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp, event.modifierFlags.contains(.command),
           let input = firstResponder as? RemoteInput, input.enabled {
            input.keyUp(with:event)
            return
        }
        // Guarantee mouse-up is never lost if the pointer drifted onto the
        // toolbar or window border while dragging.
        if [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type),
           let input = firstResponder as? RemoteInput, input.enabled, input.isButtonHeld {
            super.sendEvent(event)
            input.reconcileMouseButtons()
            return
        }
        super.sendEvent(event)
    }
}

// Physical macOS virtual keys to PC scan set 1. Bit 8 represents an E0 prefix
// internally only. Never derive a physical shortcut from a translated character.
struct RemoteKeys {
    static let scans: [UInt16: Int] = [
        // A S D F H G Z X C V ISO B Q W E R Y T
        0:0x1E, 1:0x1F, 2:0x20, 3:0x21, 4:0x23, 5:0x22, 6:0x2C, 7:0x2D,
        8:0x2E, 9:0x2F, 10:0x56, 11:0x30, 12:0x10, 13:0x11, 14:0x12,
        15:0x13, 16:0x15, 17:0x14,
        // Number row
        18:0x02, 19:0x03, 20:0x04, 21:0x05, 22:0x07, 23:0x06, 24:0x0D,
        25:0x0A, 26:0x08, 27:0x0C, 28:0x09, 29:0x0B,
        // Remaining alphanumeric, return, tab, space, grave, backspace, escape
        30:0x1B, 31:0x18, 32:0x16, 33:0x1A, 34:0x17, 35:0x19, 36:0x1C,
        37:0x26, 38:0x24, 39:0x28, 40:0x25, 41:0x27, 42:0x2B, 43:0x33,
        44:0x35, 45:0x31, 46:0x32, 47:0x34, 48:0x0F, 49:0x39, 50:0x29,
        51:0x0E, 53:0x01,
        // Keypad
        65:0x53, 67:0x37, 69:0x4E, 71:0x145, 75:0x135, 76:0x11C,
        78:0x4A, 81:0x59, 82:0x52, 83:0x4F, 84:0x50, 85:0x51,
        86:0x4B, 87:0x4C, 88:0x4D, 89:0x47, 91:0x48, 92:0x49,
        // F1...F20
        122:0x3B, 120:0x3C, 99:0x3D, 118:0x3E, 96:0x3F, 97:0x40,
        98:0x41, 100:0x42, 101:0x43, 109:0x44, 103:0x57, 111:0x58,
        105:0x64, 107:0x65, 113:0x66, 106:0x67, 64:0x68, 79:0x69,
        80:0x6A, 90:0x6B,
        // Menu, insert, home, page up, forward delete, end, page down, arrows
        110:0x15D, 114:0x152, 115:0x147, 116:0x149, 117:0x153, 119:0x14F,
        121:0x151, 123:0x14B, 124:0x14D, 125:0x150, 126:0x148
    ]

    private var keys: [UInt16: Int] = [:]
    private var modifiers: Set<Int> = []
    private var buttons: [Int: Int] = [:]
    var dragging: Bool { !buttons.isEmpty }

    static func packet(_ scan: Int, _ down: Bool) -> [String: Any] {
        ["type":"key", "scan":scan & 0xff, "extended":scan & 0x100 != 0, "down":down]
    }

    mutating func key(_ code: UInt16, down: Bool, repeated: Bool = false) -> [String: Any]? {
        if down {
            guard let scan = Self.scans[code] else { return nil }
            // Ignore OS repeats for keys held outside the session or since a reset.
            guard repeated == (keys[code] != nil) else { return nil }
            keys[code] = scan
            return Self.packet(scan, true)
        }
        guard let scan = keys.removeValue(forKey: code) else { return nil }
        return Self.packet(scan, false)
    }

    mutating func button(_ number: Int, down: Bool, middle: Bool) -> [[String: Any]] {
        guard (0...4).contains(number) else { return [] }
        var out: [[String: Any]] = []
        if down {
            // Self-heal if a previous mouse-up was lost: release stale state before pressing again.
            if let stale = buttons.removeValue(forKey: number) {
                if !buttons.values.contains(stale) {
                    out.append(["type":"button", "button":stale, "down":false])
                }
            }
            let target = number == 0 && middle ? 2 : number
            let held = buttons.values.contains(target)
            buttons[number] = target
            if !held {
                out.append(["type":"button", "button":target, "down":true])
            }
            return out
        } else {
            // Fn can be released before the mouse button.
            guard let saved = buttons.removeValue(forKey: number) else { return [] }
            if !buttons.values.contains(saved) {
                out.append(["type":"button", "button":saved, "down":false])
            }
            return out
        }
    }

    // Reconcile tracked button state against the OS live pressedMouseButtons bitmask.
    mutating func reconcileButtons(pressedMask: Int) -> [[String: Any]] {
        guard !buttons.isEmpty else { return [] }
        var out: [[String: Any]] = []
        let staleNumbers = buttons.keys.filter { (pressedMask & (1 << $0)) == 0 }
        for number in staleNumbers.sorted() {
            if let saved = buttons.removeValue(forKey: number), !buttons.values.contains(saved) {
                out.append(["type":"button", "button":saved, "down":false])
            }
        }
        return out
    }

    mutating func update(_ flags: NSEvent.ModifierFlags, commandAsControl: Bool,
                         optionAsControl: Bool) -> [[String: Any]] {
        var desired = Set<Int>()
        // IOKit/hidsystem/IOLLEvent.h, NX_DEVICE*KEYMASK. Some keyboards only
        // supply the generic flag. In that case use the left variant.
        func pair(_ flag: NSEvent.ModifierFlags, _ l: UInt, _ r: UInt, _ left: Int, _ right: Int) {
            guard flags.contains(flag) else { return }
            if flags.rawValue & l != 0 || flags.rawValue & r == 0 { desired.insert(left) }
            if flags.rawValue & r != 0 { desired.insert(right) }
        }
        pair(.control, 1, 0x2000, 0x1D, 0x11D)
        pair(.shift, 2, 4, 0x2A, 0x36)
        pair(.command, 8, 0x10, commandAsControl ? 0x1D : 0x15B, commandAsControl ? 0x11D : 0x15C)
        pair(.option, 0x20, 0x40, optionAsControl ? 0x1D : 0x38, optionAsControl ? 0x11D : 0x138)
        // When Command and Control map to the same key, only release it once.
        let up = modifiers.subtracting(desired).sorted().map { Self.packet($0, false) }
        let down = desired.subtracting(modifiers).sorted().map { Self.packet($0, true) }
        modifiers = desired
        return up + down
    }
}

struct PointerTransform {
    // Coordinates are measured in the view's flipped (top-left origin) space,
    // which matches the fitted or aspect-filled video presented by VideoPlane.
    static func position(_ p: CGPoint, canvas: CGRect, frame: CGSize, dragging: Bool, fill: Bool = false) -> CGPoint? {
        guard frame.width > 0, frame.height > 0, canvas.width > 0, canvas.height > 0 else { return nil }
        let fit = fill ? max(canvas.width / frame.width, canvas.height / frame.height)
                       : min(canvas.width / frame.width, canvas.height / frame.height)
        let w = frame.width * fit, h = frame.height * fit
        let u = (p.x - canvas.midX) / w + 0.5, v = (p.y - canvas.midY) / h + 0.5
        guard u.isFinite, v.isFinite, dragging || (u >= 0 && v >= 0 && u <= 1 && v <= 1) else { return nil }
        return CGPoint(x: min(1, max(0, u)), y: min(1, max(0, v)))
    }
}

struct PointerAccumulator {
    private var x: Double = 0, y: Double = 0
    var hasPending: Bool { abs(x) >= 1 || abs(y) >= 1 }
    mutating func add(_ dx: Double, _ dy: Double) {
        guard dx.isFinite, dy.isFinite else { return }
        x += dx
        y += dy
    }

    mutating func take(_ type: String) -> [String: Any]? {
        let dx = Int(min(32767, max(-32767, x)))
        let dy = Int(min(32767, max(-32767, y)))
        guard dx != 0 || dy != 0 else { return nil }
        x -= Double(dx)
        y -= Double(dy)
        return ["type":type, "dx":dx, "dy":dy]
    }
}

/// A transparent, session-local responder above the aspect-fit video. No
/// event taps, global monitors or accessibility privileges are needed.
final class RemoteInput: NSView, NSTextInputClient {
    var send: (([String: Any]) -> Void)?
    var isChannelCongested: (() -> Bool)?
    var onUnlock: (() -> Void)?
    var onTopCenterHover: ((Bool) -> Void)?
    var onToggleFullscreen: (() -> Void)?
    var onCanvasClick: (() -> Void)?
    var fillMode = false
    var isButtonHeld: Bool { state.dragging }
    var remoteCursorShape: String = "arrow" {
        didSet {
            if oldValue != remoteCursorShape && !locked {
                applyCursorShape()
            }
        }
    }
    private var inTopCenter = false
    private var trackingAreaRef: NSTrackingArea?
    private var buttonDownAt: [Int: Double] = [:]
    private var delayedUpWork: [Int: DispatchWorkItem] = [:]
    private var delayedUpPackets: [Int: [[String: Any]]] = [:]
    private let minClickDwell: Double = 0.012 // 12ms crisp dwell guarantees MacBook Trackpad tap-to-click registers in games & Win32 UI
    var videoSize: CGSize = .zero {
        didSet { if oldValue != .zero && videoSize != oldValue { releaseAll() } }
    }
    var enabled = false {
        willSet { if !newValue && enabled { releaseAll() } }
    }
    var mode = 0 {
        didSet { if oldValue != mode { releaseAll() } }
    }
    var textMode = false {
        didSet { if oldValue != textMode { releaseAll() } }
    }
    var commandAsControl = true {
        didSet { if oldValue != commandAsControl && mode == 3 { releaseAll() } }
    }
    var optionAsControl = false {
        didSet { if oldValue != optionAsControl && mode == 3 { releaseAll() } }
    }
    var sensitivity: Double = 1
    var relative: Bool {
        get { locked }
        set {
            guard newValue != locked else { return }
            if newValue { lockPointer() } else { releaseAll() }
        }
    }

    private var locked = false
    private var previousPointer: CGPoint?
    private var state = RemoteKeys()
    private var pending: CGPoint?
    private var lastSentMove: CGPoint?
    private var movement = PointerAccumulator()
    private var wheel = PointerAccumulator()
    private var timer: Timer?
    private var lastMoveFlushAt: Double = 0
    private var wheelTimer: Timer?
    private var lastWheelFlushAt: Double = 0
    private var composing = ""
    private var selection = NSRange(location: 0, length: 0)
    private var commandEvent: NSEvent?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { enabled }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { enabled }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if !locked && enabled {
            applyCursorShape()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if enabled && !locked { applyCursorShape() }
    }

    private func applyCursorShape() {
        guard !locked else { return }
        Self.nsCursor(for: remoteCursorShape).set()
    }

    static func nsCursor(for shape: String) -> NSCursor {
        switch shape {
        case "ibeam": return .iBeam
        case "hand": return .pointingHand
        case "crosshair": return .crosshair
        case "resizeNS": return .resizeUpDown
        case "resizeEW": return .resizeLeftRight
        case "move": return .openHand
        case "notAllowed": return .operationNotAllowed
        default: return .arrow
        }
    }

    private var active: Bool {
        enabled && videoSize.width > 0 && videoSize.height > 0 &&
        !isHiddenOrHasHiddenAncestor && NSApp.isActive &&
        window?.isKeyWindow == true && window?.firstResponder === self
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let old = window, old !== newWindow {
            releaseAll()
            NotificationCenter.default.removeObserver(self)
            NSWorkspace.shared.notificationCenter.removeObserver(self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                     NSWindow.willMiniaturizeNotification, NSWindow.willBeginSheetNotification] {
            center.addObserver(self, selector: #selector(lostFocus), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(gainedFocus), name: NSWindow.didBecomeKeyNotification, object: window)
        for name in [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification] {
            center.addObserver(self, selector: #selector(lostFocus), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(lostFocus),
            name: NSWorkspace.willSleepNotification, object: nil)
    }

    @objc private func lostFocus(_ notification: Notification) { releaseAll() }
    @objc private func gainedFocus(_ notification: Notification) {
        if enabled && !isHiddenOrHasHiddenAncestor {
            window?.makeFirstResponder(self)
        }
    }

    override func resignFirstResponder() -> Bool {
        releaseAll()
        return super.resignFirstResponder()
    }

    override func viewDidHide() {
        super.viewDidHide()
        releaseAll()
    }

    func releaseAll() {
        for (_, work) in delayedUpWork { work.cancel() }
        delayedUpWork.removeAll()
        delayedUpPackets.removeAll()
        buttonDownAt.removeAll()
        timer?.invalidate()
        timer = nil
        wheelTimer?.invalidate()
        wheelTimer = nil
        pending = nil
        lastSentMove = nil
        lastMoveFlushAt = 0
        lastWheelFlushAt = 0
        movement = PointerAccumulator()
        wheel = PointerAccumulator()
        state = RemoteKeys()
        if hasMarkedText() {
            unmarkText()
            inputContext?.discardMarkedText()
        }
        if enabled { send?(["type":"release"]) }
        if locked {
            locked = false
            CGAssociateMouseAndMouseCursorPosition(1)
            if let previousPointer, NSApp.isActive { CGWarpMouseCursorPosition(previousPointer) }
            previousPointer = nil
            NSCursor.unhide()
            onUnlock?()
        }
    }

    private func lockPointer() {
        guard enabled, let window, window.makeFirstResponder(self), active,
              let first = NSScreen.screens.first, !visibleRect.isEmpty else {
            onUnlock?()
            return
        }
        releaseAll()
        // Lock over the video so that button events cannot hit a toolbar.
        let center = CGPoint(x: visibleRect.midX, y: visibleRect.midY)
        let target = window.convertPoint(toScreen: convert(center, to: nil))
        let quartz = CGPoint(x: target.x, y: first.frame.maxY - target.y)
        let previous = CGEvent(source: nil)?.location
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            onUnlock?()
            return
        }
        guard CGWarpMouseCursorPosition(quartz) == .success else {
            CGAssociateMouseAndMouseCursorPosition(1)
            onUnlock?()
            return
        }
        previousPointer = previous
        locked = true
        NSCursor.hide()
    }

    private func modifiers(_ flags: NSEvent.ModifierFlags) {
        // IME Shift/Option state stays local while composing text.
        let effective: NSEvent.ModifierFlags = textMode && flags.intersection([.control,.command]).isEmpty ? [] : flags
        let changes = state.update(effective, commandAsControl: mode == 3 ? commandAsControl : mode != 1,
                                   optionAsControl: mode == 3 && optionAsControl)
        for packet in changes { send?(packet) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard active else { return }
        flush()
        modifiers(event.modifierFlags)
        if event.keyCode == 57 && !textMode {
            send?(RemoteKeys.packet(0x3A, true))
            send?(RemoteKeys.packet(0x3A, false))
        }
    }

    private func localShortcut(_ event: NSEvent) -> Bool {
        let mask = event.modifierFlags
        if mask.contains([.control, .option]) && event.keyCode == 36 {
            releaseAll()
            return true
        }
        if mask.contains([.control, .option]) && event.keyCode == 3 { // Ctrl+Option+F
            onToggleFullscreen?()
            return true
        }
        return false
    }

    private func reserved(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        guard flags.contains(.command) else { return false }
        // Keep Quit, Close, Hide, Minimize, app/window switching and native
        // fullscreen available even when forwarding other Command shortcuts.
        return [12,13,4,46,48,50].contains(event.keyCode) || (flags.contains(.control) && event.keyCode == 3)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard active else { return false }
        if localShortcut(event) { return true }
        guard event.modifierFlags.contains(.command), !reserved(event),
              RemoteKeys.scans[event.keyCode] != nil else { return false }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard active, !localShortcut(event), !reserved(event) else { return }
        flush()
        modifiers(event.modifierFlags)
        let key = event.keyCode
        if textMode && event.modifierFlags.intersection([.command,.control]).isEmpty &&
            (hasMarkedText() || key < 51 && ![36,48].contains(key)) {
            commandEvent = event
            interpretKeyEvents([event])
            commandEvent = nil
        } else if let packet = state.key(key, down: true, repeated: event.isARepeat) {
            send?(packet)
        }
    }

    override func keyUp(with event: NSEvent) {
        guard active else { return }
        flush()
        if let packet = state.key(event.keyCode, down: false) { send?(packet) }
        modifiers(event.modifierFlags)
    }

    func mapPoint(windowPoint: CGPoint, dragging: Bool) -> CGPoint? {
        let p = convert(windowPoint, from: nil)
        return PointerTransform.position(p, canvas: bounds, frame: videoSize, dragging: dragging, fill: fillMode)
    }

    private func position(_ event: NSEvent, dragging: Bool) -> CGPoint? {
        mapPoint(windowPoint: event.locationInWindow, dragging: dragging)
    }

    private func updateTopCenterHover(_ event: NSEvent) {
        guard !locked else {
            if inTopCenter { inTopCenter = false; onTopCenterHover?(false) }
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        let inside = p.y >= 0 && p.y <= 14 && abs(p.x - bounds.midX) <= 84
        if inside != inTopCenter {
            inTopCenter = inside
            onTopCenterHover?(inside)
        }
    }

    func reconcileMouseButtons() {
        // Don't prematurely reconcile while a MacBook Trackpad tap-to-click dwell timer is completing.
        guard enabled, state.dragging, delayedUpWork.isEmpty else { return }
        let mask = NSEvent.pressedMouseButtons
        for packet in state.reconcileButtons(pressedMask: mask) {
            send?(packet)
        }
    }

    private func motion(_ event: NSEvent) {
        updateTopCenterHover(event)
        if state.dragging { reconcileMouseButtons() }
        if !active && enabled && NSApp.isActive && window?.isKeyWindow == true && !isHiddenOrHasHiddenAncestor {
            let p = convert(event.locationInWindow, from: nil)
            if bounds.contains(p) {
                window?.makeFirstResponder(self)
            }
        }
        guard active else { return }
        if locked {
            let scale = sensitivity.isFinite ? min(10, max(0.05, sensitivity)) : 1
            movement.add(event.deltaX * scale, event.deltaY * scale)
        } else {
            guard let p = position(event, dragging: state.dragging) else { return }
            pending = p
        }
        // Leading-edge 0ms dispatch for trackpad/mouse drags; 2ms pacing during active drag (4ms hover) for ultra-tight window dragging.
        let minGap = state.dragging ? 0.002 : 0.004
        let now = CACurrentMediaTime()
        if (now - lastMoveFlushAt) >= minGap && !(isChannelCongested?() ?? false) {
            flushMoveOnly()
        } else if timer == nil {
            let wait = max(0.001, minGap - min(minGap, now - lastMoveFlushAt))
            let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushMoveOnly() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    private func flushMoveOnly() {
        timer?.invalidate()
        timer = nil
        guard active else { return }
        var sentAny = false
        if let point = pending {
            pending = nil
            lastSentMove = point
            sentAny = true
            send?(["type":"move", "x":point.x, "y":point.y])
        }
        if let packet = movement.take("relative") {
            sentAny = true
            send?(packet)
        }
        if sentAny {
            lastMoveFlushAt = CACurrentMediaTime()
        }
    }

    private func flush() {
        flushMoveOnly()
        flushWheel(force: true)
    }

    private func flushWheel(force: Bool) {
        wheelTimer?.invalidate()
        wheelTimer = nil
        guard active else { return }
        guard wheel.hasPending else { return }
        let now = CACurrentMediaTime()
        let sinceLast = now - lastWheelFlushAt
        if !force && (sinceLast < 0.008 || (isChannelCongested?() ?? false)) {
            let wait = sinceLast < 0.008 ? max(0.002, 0.008 - sinceLast) : 0.008
            let t = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushWheel(force: false) }
            }
            RunLoop.main.add(t, forMode: .common)
            wheelTimer = t
            return
        }
        if let point = pending {
            pending = nil
            lastSentMove = point
            send?(["type":"move", "x":point.x, "y":point.y])
        }
        if let packet = wheel.take("wheel") {
            lastWheelFlushAt = now
            send?(packet)
        }
    }

    static func preciseWheelDelta(_ delta: Double) -> Double {
        guard delta.isFinite, delta != 0 else { return 0 }
        let sign = delta < 0 ? -1.0 : 1.0
        let mag = abs(delta)
        // Pure 1:1 linear precision up to 6pt/frame for line-accurate text alignment;
        // smoothly strip macOS's built-in non-linear trackpad acceleration above 6pt/frame.
        let linearized = mag <= 6.0 ? mag : (6.0 + pow(mag - 6.0, 0.75) * 1.35)
        return sign * linearized * 2.35
    }

    private func flushDelayedUp(for button: Int) {
        if let work = delayedUpWork.removeValue(forKey: button) {
            work.cancel()
        }
        if let pkts = delayedUpPackets.removeValue(forKey: button) {
            for pkt in pkts { send?(pkt) }
        }
    }

    private func mouseButton(_ event: NSEvent, down: Bool) {
        if down {
            onCanvasClick?()
        }
        if down && enabled {
            if window?.isKeyWindow == false { window?.makeKey() }
            if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        }
        let btnNum = event.buttonNumber
        if !down && !active {
            // Always release a held remote button even if focus/responder changed mid-click.
            flushDelayedUp(for: btnNum)
            if enabled && state.dragging {
                for packet in state.button(btnNum, down: false, middle: false) {
                    send?(packet)
                }
            }
            return
        }
        guard active else { return }
        var clickPoint: CGPoint?
        if !locked {
            let point = position(event, dragging: !down && state.dragging)
            if down && point == nil { return }
            clickPoint = point
            pending = point
        }
        flush()
        modifiers(event.modifierFlags)
        if down {
            // If a rapid double-tap arrives while the first tap's 16ms dwell is pending, flush the first up first!
            flushDelayedUp(for: btnNum)
            buttonDownAt[btnNum] = CACurrentMediaTime()
            let packets = state.button(btnNum, down: true,
                                       middle: mode == 2 && event.modifierFlags.contains(.function))
            for var packet in packets {
                if let clickPoint {
                    packet["x"] = clickPoint.x
                    packet["y"] = clickPoint.y
                }
                send?(packet)
            }
            return
        }

        // Button UP: honor 16ms minimum dwell for MacBook Trackpad light tap-to-click so Windows/games never miss 1-3ms taps.
        var packets = state.button(btnNum, down: false,
                                   middle: mode == 2 && event.modifierFlags.contains(.function))
        for idx in packets.indices {
            if let clickPoint {
                packets[idx]["x"] = clickPoint.x
                packets[idx]["y"] = clickPoint.y
            }
        }
        guard !packets.isEmpty else { return }
        let elapsed = CACurrentMediaTime() - (buttonDownAt.removeValue(forKey: btnNum) ?? 0)
        if elapsed >= 0 && elapsed < minClickDwell {
            let delay = minClickDwell - elapsed
            delayedUpPackets[btnNum] = packets
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.delayedUpWork.removeValue(forKey: btnNum)
                if let pkts = self.delayedUpPackets.removeValue(forKey: btnNum) {
                    for pkt in pkts { self.send?(pkt) }
                }
            }
            delayedUpWork[btnNum] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            for pkt in packets { send?(pkt) }
        }
    }

    override func mouseMoved(with event: NSEvent) { motion(event) }
    override func mouseDragged(with event: NSEvent) { motion(event) }
    override func rightMouseDragged(with event: NSEvent) { motion(event) }
    override func otherMouseDragged(with event: NSEvent) { motion(event) }
    override func mouseDown(with event: NSEvent) { mouseButton(event, down: true) }
    override func mouseUp(with event: NSEvent) { mouseButton(event, down: false) }
    override func rightMouseDown(with event: NSEvent) { mouseButton(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { mouseButton(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { mouseButton(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { mouseButton(event, down: false) }

    override func scrollWheel(with event: NSEvent) {
        guard active else { return }
        if event.hasPreciseScrollingDeltas {
            // Drop synthetic post-lift macOS inertia so remote text stops immediately
            // where fingers stop/lift instead of double-coasting on Windows smooth scroll.
            if !event.momentumPhase.isEmpty { return }
            if event.phase == .ended || event.phase == .cancelled {
                flushWheel(force: true)
                wheel = PointerAccumulator()
                return
            }
            if event.phase == .began || event.phase == .mayBegin {
                wheel = PointerAccumulator()
            }
        }
        if !locked {
            guard let p = position(event, dragging: state.dragging) else { return }
            if let last = lastSentMove {
                if hypot(p.x - last.x, p.y - last.y) > 0.0002 {
                    pending = p
                }
            } else {
                pending = p
            }
        }
        if pending != nil || movement.hasPending {
            flush()
        }
        modifiers(event.modifierFlags)
        if event.hasPreciseScrollingDeltas {
            wheel.add(Self.preciseWheelDelta(-event.scrollingDeltaX),
                      Self.preciseWheelDelta(event.scrollingDeltaY))
        } else {
            wheel.add(-event.scrollingDeltaX * 120.0, event.scrollingDeltaY * 120.0)
        }
        flushWheel(force: false)
    }

	// Text mode is explicit for Latin typing. For CJK voice dictation (e.g. WeChat Input Method),
    // stream committed/revised Unicode characters live even without toggling text mode, without leaking raw pinyin.
    private static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { sc in
            let v = sc.value
            return (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3000 && v <= 0x303F) || (v >= 0xFF00 && v <= 0xFFEF)
        }
    }
    private static func hasRawPinyinTail(_ s: String) -> Bool {
        guard let range = s.range(of: #"[a-zA-Z']{2,}$"#, options: .regularExpression) else { return false }
        return !range.isEmpty
    }
    private var imeLastSent = ""

    static func voiceIMEPacketDiff(previous: String, next: String, isFinal: Bool) -> (backspaces: Int, delta: String)? {
        if !isFinal && (!containsCJK(next) || hasRawPinyinTail(next)) { return nil }
        if next == previous { return nil }
        let prevChars = Array(previous)
        let nextChars = Array(next)
        var prefix = 0
        let limit = min(prevChars.count, nextChars.count)
        while prefix < limit && prevChars[prefix] == nextChars[prefix] { prefix += 1 }
        return (prevChars.count - prefix, String(nextChars[prefix...]))
    }

    private func emitIMETextDiff(_ value: String, isFinal: Bool) {
        guard let diff = Self.voiceIMEPacketDiff(previous: imeLastSent, next: value, isFinal: isFinal) else { return }
        for _ in 0..<diff.backspaces {
            send?(RemoteKeys.packet(0x0E, true))
            send?(RemoteKeys.packet(0x0E, false))
        }
        if !diff.delta.isEmpty {
            for part in Self.chunks(diff.delta) { send?(["type": "text", "text": part]) }
        }
        imeLastSent = value
    }

    static func chunks(_ value: String) -> [String] {
        var result = [String](), current = ""
        var units = 0
        for scalar in value.unicodeScalars where scalar.value != 0 {
            let count = scalar.value > 0xFFFF ? 2 : 1
            if units + count > 512 {
                result.append(current)
                current = ""
                units = 0
            }
            current.unicodeScalars.append(scalar)
            units += count
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private func plain(_ value: Any) -> String {
        (value as? NSAttributedString)?.string ?? (value as? String) ?? ""
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let value = plain(string)
        guard active && (textMode || Self.containsCJK(value)) else { return }
        emitIMETextDiff(value, isFinal: true)
        unmarkText()
    }

    override func doCommand(by selector: Selector) {
        if let event = commandEvent, active, textMode {
            if let packet = state.key(event.keyCode, down: true, repeated: event.isARepeat) { send?(packet) }
        } else { super.doCommand(by: selector) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let value = plain(string)
        guard active && (textMode || Self.containsCJK(value)) else { return }
        composing = value
        selection = selectedRange
        needsDisplay = true
        emitIMETextDiff(value, isFinal: false)
    }

    func unmarkText() {
        composing = ""
        imeLastSent = ""
        selection = NSRange(location: 0, length: 0)
        needsDisplay = true
    }

    func selectedRange() -> NSRange { selection }
    func hasMarkedText() -> Bool { !composing.isEmpty }
    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: composing.utf16.count) : NSRange(location: NSNotFound, length: 0)
    }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let valid = Range(range, in: composing) else { return nil }
        actualRange?.pointee = range
        return NSAttributedString(string: String(composing[valid]))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    private var markedRect: NSRect {
        NSRect(x: 16, y: max(4, bounds.height - 58), width: max(1, bounds.width - 32), height: 30)
    }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        var caret = markedRect
        caret.size.width = 1
        return window.convertToScreen(convert(caret, to: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hasMarkedText() else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font:NSFont.systemFont(ofSize: 15), .foregroundColor:NSColor.white]
        var rect = markedRect
        rect.size.width = min(rect.width, (composing as NSString).size(withAttributes: attrs).width + 20)
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
        (composing as NSString).draw(in: rect.insetBy(dx: 9, dy: 5), withAttributes: attrs)
    }
}
