import AppKit
import SwiftUI
import Combine

enum OrbEdge {
    case left, right, top, bottom
}

/// Non-activating borderless floating NSPanel that never steals focus from the
/// remote desktop canvas while still delivering instant trackpad taps/clicks.
private final class FloatingChildPanel: NSPanel {
    let allowKey: Bool
    init(contentRect: NSRect, allowKey: Bool) {
        self.allowKey = allowKey
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = allowKey
        hidesOnDeactivate = true
        level = .floating
        // Strictly bind orb & menu to the remote Space (never bleed onto Mac Desktop Spaces!).
        collectionBehavior = [.fullScreenAuxiliary, .transient]
        isMovable = false
    }
    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { false }
}

/// Pure AppKit orb view: 100% native MacBook Trackpad tap, drag, and hover handling
/// with zero SwiftUI overlay above the video Surface.
private final class OrbCanvasView: NSView {
    var controlling = true { didSet { needsDisplay = true } }
    var docked = true { didSet { needsDisplay = true } }
    var expanded = false { didSet { needsDisplay = true } }
    var edge: OrbEdge = .right { didSet { needsDisplay = true } }

    var onHoverChange: ((Bool) -> Void)?
    var onDragStart: ((NSPoint) -> Void)?
    var onDragMove: ((NSPoint) -> Void)?
    var onDragEnd: ((NSPoint, Bool) -> Void)?

    private var tracking: NSTrackingArea?
    private var downScreen: NSPoint = .zero
    private var didDrag = false

    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds.insetBy(dx: -4, dy: -4),
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }

    override func mouseDown(with event: NSEvent) {
        downScreen = NSEvent.mouseLocation
        didDrag = false
        onDragStart?(downScreen)
    }

    override func mouseDragged(with event: NSEvent) {
        let cur = NSEvent.mouseLocation
        if hypot(cur.x - downScreen.x, cur.y - downScreen.y) >= 6 {
            didDrag = true
            onDragMove?(cur)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let cur = NSEvent.mouseLocation
        onDragEnd?(cur, didDrag)
        didDrag = false
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        let ring = controlling
            ? NSColor(srgbRed: 0.18, green: 0.39, blue: 0.94, alpha: 1)
            : NSColor(srgbRed: 0.96, green: 0.56, blue: 0.12, alpha: 1)

        if docked && !expanded {
            let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
            let radius = min(rect.width, rect.height) * 0.5
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            NSColor(srgbRed: 0.11, green: 0.15, blue: 0.22, alpha: 0.90).setFill()
            path.fill()
            ring.withAlphaComponent(0.9).setStroke()
            path.lineWidth = 1.6
            path.stroke()

            let horiz = edge == .top || edge == .bottom
            let hw: CGFloat = horiz ? 24 : 3.5
            let hh: CGFloat = horiz ? 3.5 : 24
            let grip = NSRect(x: bounds.midX - hw / 2, y: bounds.midY - hh / 2, width: hw, height: hh)
            NSColor.white.withAlphaComponent(0.82).setFill()
            NSBezierPath(roundedRect: grip, xRadius: 1.75, yRadius: 1.75).fill()
            return
        }

        let rect = bounds.insetBy(dx: 2.5, dy: 2.5)
        let circle = NSBezierPath(ovalIn: rect)
        NSColor(srgbRed: 0.10, green: 0.14, blue: 0.22, alpha: 0.96).setFill()
        circle.fill()
        ring.setStroke()
        circle.lineWidth = 2.6
        circle.stroke()

        let text = expanded ? "×" : "璐"
        let font = expanded ? NSFont.systemFont(ofSize: 22, weight: .bold) : NSFont.systemFont(ofSize: 18, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let sz = (text as NSString).size(withAttributes: attrs)
        let pt = NSPoint(x: bounds.midX - sz.width / 2, y: bounds.midY - sz.height / 2)
        (text as NSString).draw(at: pt, withAttributes: attrs)
    }
}

/// Manages the native AppKit floating orb panel and expanded SwiftUI control panel
/// attached as child windows of the Mac remote desktop window.
final class MacOrbController: ObservableObject {
    @Published var volume: Double = 1.0
    @Published var muted: Bool = false
    @Published var textMode: Bool = false
    @Published var expandedMetrics: Bool = false
    @Published var isFullScreen: Bool = false

    private weak var parentWindow: NSWindow?
    private weak var model: Model?
    private weak var session: Session?
    private var orbPanel: FloatingChildPanel?
    private var menuPanel: FloatingChildPanel?
    private var orbView: OrbCanvasView?
    private var cancellables: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []

    private var edge: OrbEdge = .right
    private var ratio: CGFloat = 0.55 // AppKit y=0 is bottom; 0.55 = near vertical center
    private var docked = true
    private var expanded = false
    private var dragging = false
    private var dragOriginPanel: NSPoint = .zero
    private var dragOriginMouse: NSPoint = .zero
    private var hoverWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?

    private let orbSize: CGFloat = 52
    private let peekW: CGFloat = 16
    private let peekH: CGFloat = 64
    private let panelW: CGFloat = 300
    private var panelH: CGFloat { expandedMetrics ? 560 : 510 }

    func attach(to window: NSWindow, model: Model, session: Session) {
        if parentWindow === window && orbPanel != nil { return }
        detach()
        self.parentWindow = window
        self.model = model
        self.session = session
        self.isFullScreen = window.styleMask.contains(.fullScreen)

        let ov = OrbCanvasView(frame: NSRect(x: 0, y: 0, width: peekW, height: peekH))
        ov.controlling = session.controlling
        ov.docked = true
        ov.expanded = false
        ov.edge = edge
        self.orbView = ov

        let op = FloatingChildPanel(contentRect: NSRect(x: 0, y: 0, width: peekW, height: peekH), allowKey: false)
        op.contentView = ov
        self.orbPanel = op

        let menuView = OrbMenuView(model: model, session: session, controller: self)
        let hosting = FirstClickHostingView(rootView: menuView)
        hosting.sizingOptions = []
        let mp = FloatingChildPanel(contentRect: NSRect(x: 0, y: 0, width: panelW, height: panelH), allowKey: true)
        mp.contentView = hosting
        self.menuPanel = mp

        ov.onHoverChange = { [weak self] inside in self?.handleHover(inside) }
        ov.onDragStart = { [weak self] mousePt in
            guard let self, let op = self.orbPanel else { return }
            self.hoverWork?.cancel()
            self.hideWork?.cancel()
            self.dragOriginMouse = mousePt
            if self.docked {
                self.docked = false
                self.reposition()
            }
            self.dragOriginPanel = op.frame.origin
        }
        ov.onDragMove = { [weak self] mousePt in
            guard let self, let op = self.orbPanel, let parent = self.parentWindow else { return }
            if !self.dragging {
                self.dragging = true
                if self.expanded { self.collapse(reDock: false) }
            }
            let pf = parent.frame
            let dx = mousePt.x - self.dragOriginMouse.x
            let dy = mousePt.y - self.dragOriginMouse.y
            let nx = min(max(pf.minX, self.dragOriginPanel.x + dx), pf.maxX - self.orbSize)
            let ny = min(max(pf.minY, self.dragOriginPanel.y + dy), pf.maxY - self.orbSize)
            op.setFrame(NSRect(x: nx, y: ny, width: self.orbSize, height: self.orbSize), display: true)
        }
        ov.onDragEnd = { [weak self] mousePt, dragged in
            guard let self else { return }
            if dragged {
                self.dragging = false
                self.snapToNearestEdge(mousePt)
                self.docked = true
                self.reposition()
                self.focusCanvas()
            } else {
                self.dragging = false
                self.toggleExpanded()
            }
        }

        window.addChildWindow(op, ordered: .above)
        reposition()
        op.orderFront(nil)

        session.$controlling.receive(on: RunLoop.main).sink { [weak self] ctl in
            self?.orbView?.controlling = ctl
        }.store(in: &cancellables)
        $expandedMetrics.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.reposition() }
        }.store(in: &cancellables)

        let nc = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            let obs = nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                guard let self, let w = self.parentWindow else { return }
                self.isFullScreen = w.styleMask.contains(.fullScreen)
                self.reposition()
            }
            observers.append(obs)
        }
    }

    func detach() {
        hoverWork?.cancel()
        hideWork?.cancel()
        cancellables.removeAll()
        for obs in observers { NotificationCenter.default.removeObserver(obs) }
        observers.removeAll()
        if let parent = parentWindow {
            if let mp = menuPanel { parent.removeChildWindow(mp) }
            if let op = orbPanel { parent.removeChildWindow(op) }
        }
        menuPanel?.orderOut(nil)
        menuPanel?.close()
        menuPanel = nil
        orbPanel?.orderOut(nil)
        orbPanel?.close()
        orbPanel = nil
        orbView = nil
        parentWindow = nil
        expanded = false
        docked = true
    }

    func toggleExpanded() {
        if expanded {
            collapse(reDock: true)
        } else {
            expand()
        }
    }

    func expand() {
        guard let parent = parentWindow, let mp = menuPanel else { return }
        hoverWork?.cancel()
        hideWork?.cancel()
        expanded = true
        docked = false
        orbView?.expanded = true
        orbView?.docked = false
        reposition()
        if mp.parent == nil {
            parent.addChildWindow(mp, ordered: .above)
        }
        mp.orderFront(nil)
    }

    func collapse(reDock: Bool = true) {
        hoverWork?.cancel()
        hideWork?.cancel()
        expanded = false
        if reDock { docked = true }
        orbView?.expanded = false
        orbView?.docked = docked
        if let parent = parentWindow, let mp = menuPanel {
            parent.removeChildWindow(mp)
            mp.orderOut(nil)
        }
        reposition()
        focusCanvas()
    }

    func setHiddenForSpaceSwitch(_ hidden: Bool) {
        guard let op = orbPanel else { return }
        if hidden {
            if expanded { collapse(reDock: true) }
            op.orderOut(nil)
            menuPanel?.orderOut(nil)
        } else {
            reposition()
            op.orderFront(nil)
        }
    }

    func focusCanvas() {
        guard let parent = parentWindow, let session else { return }
        parent.makeKey()
        if session.controlling {
            parent.makeFirstResponder(session.surface.input)
        }
    }

    private func handleHover(_ inside: Bool) {
        guard !dragging else { return }
        if inside {
            hideWork?.cancel()
            if docked && !expanded {
                hoverWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.dragging else { return }
                    self.docked = false
                    self.orbView?.docked = false
                    self.reposition()
                }
                hoverWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            }
        } else {
            hoverWork?.cancel()
            if !expanded && !docked {
                hideWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.expanded, !self.dragging else { return }
                    self.docked = true
                    self.orbView?.docked = true
                    self.reposition()
                }
                hideWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
            }
        }
    }

    private func snapToNearestEdge(_ pt: NSPoint) {
        guard let pf = parentWindow?.frame else { return }
        let dL = abs(pt.x - pf.minX)
        let dR = abs(pf.maxX - pt.x)
        let dB = abs(pt.y - pf.minY)
        let dT = abs(pf.maxY - pt.y)
        let m = min(dL, dR, dB, dT)
        if m == dR {
            edge = .right
            ratio = clamp((pt.y - pf.minY) / max(1, pf.height), min: 0.08, max: 0.92)
        } else if m == dL {
            edge = .left
            ratio = clamp((pt.y - pf.minY) / max(1, pf.height), min: 0.08, max: 0.92)
        } else if m == dT {
            edge = .top
            ratio = clamp((pt.x - pf.minX) / max(1, pf.width), min: 0.08, max: 0.92)
        } else {
            edge = .bottom
            ratio = clamp((pt.x - pf.minX) / max(1, pf.width), min: 0.08, max: 0.92)
        }
        orbView?.edge = edge
    }

    func reposition() {
        guard let parent = parentWindow, let op = orbPanel else { return }
        let pf = parent.frame
        guard pf.width >= 120 && pf.height >= 120 else { return }

        let isDocked = docked && !expanded && !dragging
        let horiz = edge == .top || edge == .bottom
        let w = isDocked ? (horiz ? peekH : peekW) : orbSize
        let h = isDocked ? (horiz ? peekW : peekH) : orbSize
        let margin: CGFloat = isDocked ? 0 : 12

        var ox: CGFloat
        var oy: CGFloat
        switch edge {
        case .right:
            ox = pf.maxX - w - margin
            oy = pf.minY + (pf.height - h) * ratio
        case .left:
            ox = pf.minX + margin
            oy = pf.minY + (pf.height - h) * ratio
        case .top:
            ox = pf.minX + (pf.width - w) * ratio
            oy = pf.maxY - h - margin
        case .bottom:
            ox = pf.minX + (pf.width - w) * ratio
            oy = pf.minY + margin
        }
        ox = clamp(ox, min: pf.minX, max: pf.maxX - w)
        oy = clamp(oy, min: pf.minY, max: pf.maxY - h)

        op.setFrame(NSRect(x: ox, y: oy, width: w, height: h), display: true)
        orbView?.frame = NSRect(x: 0, y: 0, width: w, height: h)
        orbView?.docked = isDocked
        orbView?.expanded = expanded
        orbView?.edge = edge
        orbView?.needsDisplay = true

        if expanded, let mp = menuPanel {
            let mh = panelH
            var mx: CGFloat
            var my: CGFloat
            switch edge {
            case .right:
                mx = ox - panelW - 10
                my = oy + h / 2 - mh / 2
            case .left:
                mx = ox + w + 10
                my = oy + h / 2 - mh / 2
            case .top:
                mx = ox + w / 2 - panelW / 2
                my = oy - mh - 10
            case .bottom:
                mx = ox + w / 2 - panelW / 2
                my = oy + h + 10
            }
            mx = clamp(mx, min: pf.minX + 10, max: max(pf.minX + 10, pf.maxX - panelW - 10))
            my = clamp(my, min: pf.minY + 10, max: max(pf.minY + 10, pf.maxY - mh - 10))
            mp.setFrame(NSRect(x: mx, y: my, width: panelW, height: mh), display: true)
        }
    }

    private func clamp(_ v: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        Swift.min(hi, Swift.max(lo, v))
    }
}

private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct OrbMenuView: View {
    @ObservedObject var model: Model
    @ObservedObject var session: Session
    @ObservedObject var controller: MacOrbController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 1. BIG RED DISCONNECT BUTTON AT TOP
            Button {
                controller.collapse()
                if controller.isFullScreen { session.surface.window?.toggleFullScreen(nil) }
                model.cancelReconnectAndExit("已断开连接")
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "power").font(.system(size: 14, weight: .bold))
                    Text("结束远程（断开连接）").font(.system(size: 14, weight: .bold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 42)
                .background(
                    LinearGradient(
                        colors: [Color(red: 0.88, green: 0.16, blue: 0.16), Color(red: 0.74, green: 0.10, blue: 0.12)],
                        startPoint: .leading, endPoint: .trailing
                    ),
                    in: RoundedRectangle(cornerRadius: 11)
                )
            }
            .buttonStyle(.plain)

            // 2. Manual Control / View-Only Toggle (NEVER auto-cancelled)
            sectionHeader("键鼠控制（切画质绝不取消）")
            if session.canControl {
                Button {
                    session.setControl(!session.controlling, manual: true)
                    controller.focusCanvas()
                } label: {
                    HStack {
                        Image(systemName: session.controlling ? "cursorarrow.click.2" : "eye.fill")
                        Text(session.controlling ? "键鼠控制：已开启（点此切仅观看）" : "仅观看模式（防误触 · 点此启用）")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).frame(height: 36)
                    .background(session.controlling ? blue : Color.orange.opacity(0.85), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)

                Button {
                    session.setLock(!session.locked)
                    controller.collapse()
                } label: {
                    HStack {
                        Image(systemName: session.locked ? "lock.fill" : "gamecontroller.fill")
                        Text(session.locked ? "游戏相对鼠标：已锁定" : "游戏相对鼠标（3D 视角可开启）")
                            .font(.system(size: 12))
                        Spacer()
                    }
                    .foregroundColor(.white.opacity(0.92))
                    .padding(.horizontal, 12).frame(height: 32)
                    .background(session.locked ? blue.opacity(0.75) : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(!session.controlling)
            } else {
                Label("对方仅授予观看权限", systemImage: "eye")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
            }

            // 3. Audio controls
            sectionHeader("远端声音控制（\(controller.muted ? "已静音" : "\(Int((controller.volume * 100).rounded()))%")）")
            HStack(spacing: 10) {
                Button {
                    controller.muted.toggle()
                    session.volume(controller.muted ? 0 : controller.volume)
                } label: {
                    Image(systemName: (controller.muted || controller.volume <= 0.01) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 30)
                        .background((controller.muted || controller.volume <= 0.01) ? Color.red.opacity(0.7) : blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                Slider(value: $controller.volume, in: 0...1)
                    .onChange(of: controller.volume) { _, v in
                        if v > 0.01 && controller.muted { controller.muted = false }
                        session.volume(controller.muted ? 0 : v)
                    }
            }
            .disabled(!session.canHear)
            .opacity(session.canHear ? 1 : 0.45)

            // 4. Quality & Frame Rate (includes 120fps ultra-smooth!)
            sectionHeader("画质与帧率（实时切换不掉鼠标）")
            let presets: [(String, Quality)] = [
                ("原生 60帧", Preset.native.quality),
                ("120帧 丝滑", Preset.ultra120.quality),
                ("4K 超清", Preset.design.quality),
                ("2K 60帧", Preset.clear.quality),
                ("1080p", Preset.normal.quality),
                ("720p流畅", Preset.fast.quality),
            ]
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(presets, id: \.0) { item in
                    let active = session.quality == item.1
                    Button {
                        session.adjust(item.1)
                        controller.focusCanvas()
                    } label: {
                        Text(item.0)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity).frame(height: 29)
                            .background(active ? blue : Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
            }

            // 5. Display, Privacy, Fullscreen, Metrics
            sectionHeader("画面适配与隐私")
            HStack(spacing: 6) {
                pillButton(
                    title: session.fillMode ? "铺满无黑边" : "等比清晰",
                    icon: session.fillMode ? "rectangle.arrowtriangle.2.outward" : "aspectratio",
                    active: !session.fillMode
                ) {
                    session.fillMode.toggle()
                    controller.focusCanvas()
                }
                pillButton(
                    title: session.privacyActive ? "隐私息屏：开" : "隐私息屏：关",
                    icon: session.privacyActive ? "eye.slash.fill" : "eye",
                    active: session.privacyActive
                ) {
                    session.setPrivacy(!session.privacyActive)
                    controller.focusCanvas()
                }
            }
            HStack(spacing: 6) {
                pillButton(
                    title: controller.isFullScreen ? "退出全屏" : "进入全屏",
                    icon: controller.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    active: false
                ) {
                    session.surface.window?.toggleFullScreen(nil)
                    controller.collapse()
                }
                pillButton(
                    title: controller.expandedMetrics ? "隐藏延迟" : "\(session.metrics.shown) fps",
                    icon: "chart.bar.xaxis",
                    active: controller.expandedMetrics
                ) {
                    controller.expandedMetrics.toggle()
                }
            }

            // 6. Shortcuts & Text Mode
            sectionHeader("快捷键与剪贴板（文字自动同步）")
            HStack(spacing: 6) {
                miniAction("Alt+Tab") { sendChord(0x38, 0x0f); controller.collapse() }
                miniAction("Win 键") { sendChord(0x15b); controller.collapse() }
                miniAction("任务管理") { sendChord(0x1d, 0x2a, 0x01); controller.collapse() }
                miniAction(controller.textMode ? "实体键" : "文字") {
                    controller.textMode.toggle()
                    session.surface.input.textMode = controller.textMode
                    controller.focusCanvas()
                }
            }

            if controller.expandedMetrics {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(Int(session.size.width))×\(Int(session.size.height))  ·  RTT \(session.metrics.rtt)  ·  \(session.metrics.bitrate)")
                    Text("解码 \(session.metrics.decoding)  ·  上屏 \(session.metrics.presenting)  ·  丢包 \(session.metrics.lost)")
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(.white.opacity(0.76))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(red: 0.085, green: 0.11, blue: 0.17).opacity(0.96), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.14), lineWidth: 1))
        .environment(\.colorScheme, .dark)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.white.opacity(0.62))
            .padding(.top, 2)
    }

    private func pillButton(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11))
                Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity).frame(height: 30)
            .background(active ? blue.opacity(0.88) : Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func miniAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 28)
                .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }

    private func sendChord(_ keys: Int...) {
        guard session.controlling else { return }
        session.surface.input.releaseAll()
        for k in keys { session.send(RemoteKeys.packet(k, true)) }
        for k in keys.reversed() { session.send(RemoteKeys.packet(k, false)) }
        controller.focusCanvas()
    }
}
