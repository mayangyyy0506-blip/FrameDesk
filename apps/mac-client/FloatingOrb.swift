import SwiftUI

enum OrbEdge {
    case left, right, top, bottom
}

/// Edge-docking floating orb menu for Mac remote sessions.
/// Docks half-hidden to any screen edge, pops out smoothly after 0.25s hover
/// (preventing accidental triggers during gaming), and expands a full control panel.
struct FloatingOrbOverlay: View {
    @ObservedObject var model: Model
    @ObservedObject var session: Session
    @Binding var volume: Double
    @Binding var muted: Bool
    @Binding var textMode: Bool
    @Binding var expandedMetrics: Bool
    @Binding var isFullScreen: Bool

    @State private var edge: OrbEdge = .right
    @State private var ratio: CGFloat = 0.45
    @State private var docked = true
    @State private var open = false
    @State private var dragging = false
    @State private var dragPos: CGPoint = .zero
    @State private var hoverWork: DispatchWorkItem?
    @State private var hideWork: DispatchWorkItem?
    @State private var hoveringOrb = false
    @State private var hoveringPanel = false

    private let orbSize: CGFloat = 50
    private let peekW: CGFloat = 14
    private let peekH: CGFloat = 62
    private let panelW: CGFloat = 292

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let pos = dragging ? dragPos : anchoredPosition(in: size)

            ZStack {
                // Tap outside panel to collapse and return keyboard/mouse focus to remote canvas
                if open {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            collapse()
                        }
                }

                // Expanded control panel
                if open {
                    panel
                        .frame(width: panelW)
                        .position(panelPosition(orbPos: pos, in: size))
                        .onHover { inside in
                            hoveringPanel = inside
                            if inside { hideWork?.cancel() }
                        }
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                }

                // Floating Orb / Edge Handle
                orbView
                    .position(pos)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { value in
                                let dist = hypot(value.translation.width, value.translation.height)
                                if dist > 5 {
                                    if !dragging {
                                        dragging = true
                                        docked = false
                                        open = false
                                        hoverWork?.cancel()
                                        hideWork?.cancel()
                                    }
                                    dragPos = CGPoint(
                                        x: min(max(orbSize / 2, value.location.x), size.width - orbSize / 2),
                                        y: min(max(orbSize / 2, value.location.y), size.height - orbSize / 2)
                                    )
                                }
                            }
                            .onEnded { value in
                                let dist = hypot(value.translation.width, value.translation.height)
                                if dragging && dist > 5 {
                                    snapToEdge(point: dragPos, in: size)
                                    dragging = false
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                        docked = true
                                    }
                                    focusCanvas()
                                } else {
                                    dragging = false
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                        open.toggle()
                                        docked = !open
                                    }
                                    if !open { focusCanvas() }
                                }
                            }
                    )
                    .onHover { inside in
                        hoveringOrb = inside
                        if inside {
                            hideWork?.cancel()
                            if docked && !open {
                                hoverWork?.cancel()
                                let work = DispatchWorkItem {
                                    withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                                        docked = false
                                    }
                                }
                                hoverWork = work
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
                            }
                        } else {
                            hoverWork?.cancel()
                            if !open && !dragging {
                                scheduleDock()
                            }
                        }
                    }
            }
            .frame(width: size.width, height: size.height)
        }
        .ignoresSafeArea()
    }

    private var orbView: some View {
        let isDockedVisual = docked && !open && !dragging
        let horizontalEdge = edge == .top || edge == .bottom
        let w = isDockedVisual ? (horizontalEdge ? peekH : peekW) : orbSize
        let h = isDockedVisual ? (horizontalEdge ? peekW : peekH) : orbSize
        let ringColor: Color = session.controlling ? blue : Color.orange

        return ZStack {
            if isDockedVisual {
                Capsule()
                    .fill(Color(red: 0.11, green: 0.14, blue: 0.21).opacity(0.88))
                    .overlay(Capsule().stroke(ringColor.opacity(0.85), lineWidth: 1.5))
                    .overlay(
                        Capsule()
                            .fill(Color.white.opacity(0.75))
                            .frame(width: horizontalEdge ? 24 : 3.5, height: horizontalEdge ? 3.5 : 24)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
            } else {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.12, green: 0.16, blue: 0.25), Color(red: 0.08, green: 0.11, blue: 0.18)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                    .overlay(Circle().stroke(ringColor, lineWidth: 2.5))
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                    .overlay(
                        Group {
                            if open {
                                Image(systemName: "xmark")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.white)
                            } else {
                                Text("璐")
                                    .font(.system(size: 18, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                            }
                        }
                    )
            }
        }
        .frame(width: w, height: h)
        .contentShape(Rectangle().inset(by: -6))
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 1. BIG RED DISCONNECT BUTTON AT TOP
            Button {
                collapse()
                if isFullScreen { session.surface.window?.toggleFullScreen(nil) }
                session.finish()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "power")
                        .font(.system(size: 14, weight: .bold))
                    Text("结束远程（断开连接）")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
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
                    focusCanvas()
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
                    collapse()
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

            // 3. Audio controls (Mute + Slider)
            sectionHeader("远端声音控制（\(muted ? "已静音" : "\(Int((volume * 100).rounded()))%")）")
            HStack(spacing: 10) {
                Button {
                    muted.toggle()
                    session.volume(muted ? 0 : volume)
                } label: {
                    Image(systemName: (muted || volume <= 0.01) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 30)
                        .background((muted || volume <= 0.01) ? Color.red.opacity(0.7) : blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                Slider(value: $volume, in: 0...1)
                    .onChange(of: volume) { _, v in
                        if v > 0.01 && muted { muted = false }
                        session.volume(muted ? 0 : v)
                    }
            }
            .disabled(!session.canHear)
            .opacity(session.canHear ? 1 : 0.45)

            // 4. Quality / Resolution (never cancels control)
            sectionHeader("画质与分辨率（实时切换不掉鼠标）")
            let presets: [(String, Quality)] = [
                ("原生高清", Preset.native.quality),
                ("2K 60帧", Preset.clear.quality),
                ("4K 超清", Preset.design.quality),
                ("1080p", Preset.normal.quality),
                ("720p流畅", Preset.fast.quality),
            ]
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(presets, id: \.0) { item in
                    let active = session.quality == item.1
                    Button {
                        session.adjust(item.1)
                        focusCanvas()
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
                    focusCanvas()
                }
                pillButton(
                    title: session.privacyActive ? "隐私息屏：开" : "隐私息屏：关",
                    icon: session.privacyActive ? "eye.slash.fill" : "eye",
                    active: session.privacyActive
                ) {
                    session.setPrivacy(!session.privacyActive)
                    focusCanvas()
                }
            }
            HStack(spacing: 6) {
                pillButton(
                    title: isFullScreen ? "退出全屏" : "进入全屏",
                    icon: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    active: false
                ) {
                    session.surface.window?.toggleFullScreen(nil)
                    collapse()
                }
                pillButton(
                    title: expandedMetrics ? "隐藏延迟" : "\(session.metrics.shown) fps",
                    icon: "chart.bar.xaxis",
                    active: expandedMetrics
                ) {
                    expandedMetrics.toggle()
                }
            }

            // 6. Shortcuts & Keymap
            sectionHeader("快捷键与键位")
            HStack(spacing: 6) {
                miniAction("Alt+Tab") { sendChord(0x38, 0x0f); collapse() }
                miniAction("Win 键") { sendChord(0x15b); collapse() }
                miniAction("任务管理") { sendChord(0x1d, 0x2a, 0x01); collapse() }
                miniAction(textMode ? "实体键" : "文字") {
                    textMode.toggle()
                    session.surface.input.textMode = textMode
                    focusCanvas()
                }
            }

            if expandedMetrics {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(Int(session.size.width))×\(Int(session.size.height))  ·  RTT \(session.metrics.rtt)  ·  \(session.metrics.bitrate)")
                    Text("解码 \(session.metrics.decoding)  ·  丢包 \(session.metrics.lost)  ·  丢帧 \(session.metrics.dropped)")
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(.white.opacity(0.76))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(Color(red: 0.085, green: 0.11, blue: 0.17).opacity(0.96), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 22, y: 8)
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
        focusCanvas()
    }

    private func anchoredPosition(in size: CGSize) -> CGPoint {
        let isDockedVisual = docked && !open
        let margin: CGFloat = isDockedVisual ? (peekW / 2) : (orbSize / 2 + 12)
        switch edge {
        case .right:
            return CGPoint(x: size.width - margin, y: clamp(size.height * ratio, min: 48, max: max(48, size.height - 48)))
        case .left:
            return CGPoint(x: margin, y: clamp(size.height * ratio, min: 48, max: max(48, size.height - 48)))
        case .top:
            return CGPoint(x: clamp(size.width * ratio, min: 64, max: max(64, size.width - 64)), y: margin)
        case .bottom:
            return CGPoint(x: clamp(size.width * ratio, min: 64, max: max(64, size.width - 64)), y: size.height - margin)
        }
    }

    private func panelPosition(orbPos: CGPoint, in size: CGSize) -> CGPoint {
        let estH: CGFloat = expandedMetrics ? 530 : 480
        var px = orbPos.x - panelW / 2 - orbSize / 2 - 14
        var py = orbPos.y
        switch edge {
        case .left:
            px = orbPos.x + panelW / 2 + orbSize / 2 + 14
        case .right:
            px = orbPos.x - panelW / 2 - orbSize / 2 - 14
        case .top:
            px = orbPos.x
            py = orbPos.y + estH / 2 + orbSize / 2 + 14
        case .bottom:
            px = orbPos.x
            py = orbPos.y - estH / 2 - orbSize / 2 - 14
        }
        px = clamp(px, min: panelW / 2 + 14, max: max(panelW / 2 + 14, size.width - panelW / 2 - 14))
        py = clamp(py, min: estH / 2 + 14, max: max(estH / 2 + 14, size.height - estH / 2 - 14))
        return CGPoint(x: px, y: py)
    }

    private func snapToEdge(point: CGPoint, in size: CGSize) {
        let dL = point.x
        let dR = size.width - point.x
        let dT = point.y
        let dB = size.height - point.y
        let m = min(dL, dR, dT, dB)
        if m == dR {
            edge = .right
            ratio = clamp(point.y / max(1, size.height), min: 0.08, max: 0.92)
        } else if m == dL {
            edge = .left
            ratio = clamp(point.y / max(1, size.height), min: 0.08, max: 0.92)
        } else if m == dT {
            edge = .top
            ratio = clamp(point.x / max(1, size.width), min: 0.08, max: 0.92)
        } else {
            edge = .bottom
            ratio = clamp(point.x / max(1, size.width), min: 0.08, max: 0.92)
        }
    }

    private func scheduleDock() {
        hideWork?.cancel()
        let work = DispatchWorkItem {
            guard !hoveringOrb && !hoveringPanel && !open && !dragging else { return }
            withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                docked = true
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
    }

    private func collapse() {
        hoverWork?.cancel()
        hideWork?.cancel()
        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
            open = false
            docked = true
        }
        focusCanvas()
    }

    private func focusCanvas() {
        if session.controlling {
            session.surface.window?.makeFirstResponder(session.surface.input)
        }
    }

    private func clamp(_ v: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        Swift.min(hi, Swift.max(lo, v))
    }
}
