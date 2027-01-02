import AppKit
import CoreGraphics

struct MacDisplayAdaptResult {
    let width: Int
    let height: Int
    let exactAspect: Bool
    let privacyActive: Bool
    let privacyNote: String
}

private struct SavedMacDisplayMode: Codable {
    let displayID: UInt32
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
}

/// Manages Mac controlled-side resolution adaptation (matching the remote controller's
/// aspect ratio & crisp resolution, with automatic restore on disconnect or crash recovery)
/// plus a zero-capture black privacy curtain excluded from ScreenCaptureKit.
final class MacDisplayManager {
    private let restoreURL: URL
    private var originalMode: CGDisplayMode?
    private var originalDisplayID: CGDirectDisplayID = 0
    private var curtainWindows: [NSWindow] = []
    private var privacyEnabled = false
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    var onEmergencyBreakout: (() -> Void)?

    init(stateDir: URL) {
        self.restoreURL = stateDir.appendingPathComponent("mac-display-restore.json")
    }

    deinit {
        restore()
    }

    var curtainWindowNumbers: Set<CGWindowID> {
        Set(curtainWindows.compactMap { win in
            win.windowNumber > 0 ? CGWindowID(win.windowNumber) : nil
        })
    }

    var isPrivacyActive: Bool { privacyEnabled }

    /// Restores display mode if a previous MacHost session terminated unexpectedly.
    func recoverPending() {
        guard let data = try? Data(contentsOf: restoreURL),
              let saved = try? JSONDecoder().decode(SavedMacDisplayMode.self, from: data) else { return }
        defer { try? FileManager.default.removeItem(at: restoreURL) }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: kCFBooleanTrue as Any] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(saved.displayID, opts) as? [CGDisplayMode] else { return }
        if let match = modes.first(where: {
            $0.width == saved.width && $0.height == saved.height &&
            $0.pixelWidth == saved.pixelWidth && $0.pixelHeight == saved.pixelHeight &&
            abs($0.refreshRate - saved.refreshRate) < 1.5
        }) ?? modes.first(where: { $0.pixelWidth == saved.pixelWidth && $0.pixelHeight == saved.pixelHeight }) {
            applyMode(match, to: saved.displayID)
        }
    }

    func prepare(targetWidth: Int, targetHeight: Int, privacy: Bool) -> MacDisplayAdaptResult {
        let mainID = CGMainDisplayID()
        let current = CGDisplayCopyDisplayMode(mainID)
        if originalMode == nil, let current {
            originalMode = current
            originalDisplayID = mainID
            let snap = SavedMacDisplayMode(
                displayID: mainID,
                width: current.width,
                height: current.height,
                pixelWidth: current.pixelWidth,
                pixelHeight: current.pixelHeight,
                refreshRate: current.refreshRate
            )
            if let data = try? JSONEncoder().encode(snap) {
                try? data.write(to: restoreURL, options: .atomic)
            }
        }

        var activeW = current?.pixelWidth ?? Int(CGDisplayPixelsWide(mainID))
        var activeH = current?.pixelHeight ?? Int(CGDisplayPixelsHigh(mainID))
        var exactAspect = true

        if targetWidth >= 640 && targetHeight >= 360 {
            let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: kCFBooleanTrue as Any] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(mainID, opts) as? [CGDisplayMode] {
                if let (chosen, exact) = Self.selectBestMode(modes: modes, targetW: targetWidth, targetH: targetHeight) {
                    exactAspect = exact
                    if chosen.pixelWidth != activeW || chosen.pixelHeight != activeH ||
                        chosen.width != (current?.width ?? 0) || chosen.height != (current?.height ?? 0) {
                        if applyMode(chosen, to: mainID) {
                            activeW = chosen.pixelWidth
                            activeH = chosen.pixelHeight
                        }
                    }
                }
            }
        }

        let (privActive, privNote) = setPrivacy(privacy)
        installBreakoutMonitor()
        return MacDisplayAdaptResult(
            width: activeW,
            height: activeH,
            exactAspect: exactAspect,
            privacyActive: privActive,
            privacyNote: privNote
        )
    }

    @discardableResult
    func setPrivacy(_ enabled: Bool) -> (Bool, String) {
        if !enabled {
            privacyEnabled = false
            removeCurtains()
            return (false, "Mac 屏幕已恢复亮屏显示")
        }
        privacyEnabled = true
        showCurtains()
        return (true, "Mac 已开启防采集黑幕息屏（按 Control+Option+F10 随时亮屏并断开）")
    }

    func restore() {
        removeBreakoutMonitor()
        privacyEnabled = false
        removeCurtains()
        if let orig = originalMode, originalDisplayID != 0 {
            let dispID = originalDisplayID
            let applied = applyMode(orig, to: dispID)
            originalMode = nil
            originalDisplayID = 0
            // Verify mode actually restored; retry once after 120ms if CoreGraphics was busy during teardown.
            let cur = CGDisplayCopyDisplayMode(dispID)
            if !applied || cur?.pixelWidth != orig.pixelWidth || cur?.pixelHeight != orig.pixelHeight {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.originalMode == nil else { return }
                    _ = self.applyMode(orig, to: dispID)
                }
            }
        }
        try? FileManager.default.removeItem(at: restoreURL)
    }

    @discardableResult
    private func applyMode(_ mode: CGDisplayMode, to displayID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private func showCurtains() {
        removeCurtains()
        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.title = "LuXianPrivacyCurtain"
            win.backgroundColor = .black
            win.isOpaque = true
            win.hasShadow = false
            win.level = .screenSaver
            win.ignoresMouseEvents = true
            win.sharingType = .none
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.setFrame(screen.frame, display: true)
            win.orderFrontRegardless()
            curtainWindows.append(win)
        }
    }

    private func removeCurtains() {
        let wins = curtainWindows
        curtainWindows.removeAll()
        for win in wins {
            win.orderOut(nil)
            win.close()
        }
    }

    private func installBreakoutMonitor() {
        removeBreakoutMonitor()
        let handler: (NSEvent) -> Void = { [weak self] ev in
            // Control + Option + F10 (keyCode 109) immediately restores Mac display and ends session.
            if ev.keyCode == 109 && ev.modifierFlags.contains([.control, .option]) {
                DispatchQueue.main.async {
                    self?.restore()
                    self?.onEmergencyBreakout?()
                }
            }
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler)
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            handler(ev)
            return ev
        }
    }

    private func removeBreakoutMonitor() {
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
    }

    /// Selects the sharpest desktop-usable CGDisplayMode matching the controller's aspect ratio
    /// and target pixel size (preferring HiDPI modes & >= 60Hz, never choosing stretched/blurry low modes).
    static func selectBestMode(modes: [CGDisplayMode], targetW: Int, targetH: Int) -> (CGDisplayMode, Bool)? {
        // Keep Mac's crisp native landscape mode when controlled by a portrait phone.
        guard targetW >= targetH else { return nil }
        let usable = modes.filter { $0.isUsableForDesktopGUI() && $0.pixelWidth >= 1024 && $0.pixelHeight >= 600 }
        guard !usable.isEmpty, targetW > 0, targetH > 0 else { return nil }
        let targetRatio = Double(targetW) / Double(targetH)
        let targetPixels = Double(targetW * targetH)

        let exact = usable.filter { m in
            let r = Double(m.pixelWidth) / Double(m.pixelHeight)
            return abs(r - targetRatio) / targetRatio <= 0.018
        }

        func pick(_ pool: [CGDisplayMode]) -> CGDisplayMode? {
            pool.min { a, b in
                score(a, targetRatio: targetRatio, targetPixels: targetPixels, targetW: targetW, targetH: targetH) <
                score(b, targetRatio: targetRatio, targetPixels: targetPixels, targetW: targetW, targetH: targetH)
            }
        }
        if let best = pick(exact) { return (best, true) }
        if let best = pick(usable) { return (best, false) }
        return nil
    }

    private static func score(_ m: CGDisplayMode, targetRatio: Double, targetPixels: Double, targetW: Int, targetH: Int) -> Double {
        let r = Double(m.pixelWidth) / Double(m.pixelHeight)
        let ratioErr = abs(r - targetRatio) / targetRatio
        let pixels = Double(m.pixelWidth * m.pixelHeight)
        var scaleErr = abs(log(max(1, pixels) / max(1, targetPixels)))
        if m.pixelWidth < targetW && m.pixelHeight < targetH {
            scaleErr *= 1.4
        }
        let hiDPIBonus = m.pixelWidth > m.width ? -0.08 : 0.0
        let hzPenalty = (m.refreshRate > 0 && m.refreshRate < 58) ? 0.25 : 0.0
        return ratioErr * 12.0 + scaleErr + hzPenalty + hiDPIBonus
    }
}
