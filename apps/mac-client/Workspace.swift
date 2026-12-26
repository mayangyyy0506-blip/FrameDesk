import SwiftUI

private struct ScreenView: NSViewRepresentable {
    let surface: Surface
    func makeNSView(context: Context) -> Surface { surface }
    func updateNSView(_ nsView: Surface, context: Context) {}
}

struct Workspace: View {
    @ObservedObject var model: Model
    @ObservedObject var session: Session
    @State private var expanded = false
    @State private var volume = 1.0
    @State private var textMode = false
    @State private var isFullScreen = false
    @State private var barVisible = false
    @State private var hoveringBar = false
    @State private var didAutoFullScreen = false
    @State private var showWork: DispatchWorkItem?
    @State private var hideWork: DispatchWorkItem?

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                if !isFullScreen {
                    bar
                }
                ScreenView(surface: session.surface)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        if session.switching || !session.qualityNote.isEmpty {
                            Text(session.switching ? "正在切换画质，已暂停键鼠操作" : session.qualityNote)
                                .foregroundColor(.white).padding(.vertical, 8).padding(.horizontal, 14)
                                .background(.black.opacity(0.8), in: Capsule()).padding(.top, isFullScreen ? 56 : 16)
                                .allowsHitTesting(false)
                        }
                    }
                if expanded && !isFullScreen { monitor }
                if session.locked {
                    Text("相对鼠标已锁定    ·    按 Control + Option + Return 释放")
                        .foregroundStyle(.white).padding(.vertical, 6)
                }
            }
            .background(Color.black)

            // Fullscreen immersive floating top-center trigger & auto-hiding toolbar
            if isFullScreen && session.stage == .live {
                if barVisible {
                    VStack(spacing: 0) {
                        bar
                        if expanded { monitor }
                    }
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 4)
                    .onHover { inside in
                        hoveringBar = inside
                        if inside {
                            hideWork?.cancel()
                        } else {
                            scheduleHide()
                        }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    // Subtle top-center pull-tab: does not block browser tabs on left/right.
                    Capsule()
                        .fill(Color.white.opacity(0.32))
                        .frame(width: 58, height: 4)
                        .padding(.top, 5)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 6)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            revealBar()
                        }
                }
            }

            if session.stage != .live {
                Color(nsColor: .windowBackgroundColor)
                VStack(spacing: 22) {
                    Image(nsImage: Brand.logo)
                    Text(title).font(.system(size: 23, weight: .semibold))
                    Text(session.peerName == session.target.endpoint ? session.target.endpoint : "\(session.peerName)  ·  \(session.target.endpoint)")
                        .font(.body.monospaced()).foregroundStyle(.secondary)
                    if session.stage == .approving {
                        if session.target.isTrusted {
                            ProgressView().controlSize(.small)
                            Text("正在通过设备公钥核验已信任设备，无需输入控制码…").foregroundStyle(.secondary)
                        } else {
                            Text(session.digits).font(.system(size: 29, weight: .medium, design: .monospaced)).foregroundStyle(highlight)
                                .padding(.horizontal, 25).padding(.vertical, 16)
                                .background(blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                            Text(session.target.requestTrust
                                 ? "请在对方设备核对这组确认码并批准，确认后双方将建立双向信任（下次免码直连）。"
                                 : "请在对方设备核对这组确认码并批准（本次为单次连接，不保存信任）。")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Button("取消连接") { session.finish("已取消连接") }.controlSize(.large)
                }
            }
        }
        .onAppear {
            isFullScreen = session.surface.window?.styleMask.contains(.fullScreen) == true
            session.surface.input.onToggleFullscreen = {
                session.surface.window?.toggleFullScreen(nil)
            }
            session.surface.input.onTopCenterHover = { inside in
                guard isFullScreen else { return }
                if inside {
                    hideWork?.cancel()
                    if !barVisible {
                        showWork?.cancel()
                        let work = DispatchWorkItem {
                            revealBar()
                        }
                        showWork = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
                    }
                } else {
                    showWork?.cancel()
                    if barVisible && !hoveringBar {
                        scheduleHide()
                    }
                }
            }
        }
        .onChange(of: session.stage) { _, newStage in
            if newStage == .live && !didAutoFullScreen && ProcessInfo.processInfo.environment["FRAMEDESK_MODE"] == nil {
                didAutoFullScreen = true
                if let win = session.surface.window, !win.styleMask.contains(.fullScreen) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        if session.stage == .live && !win.styleMask.contains(.fullScreen) {
                            win.toggleFullScreen(nil)
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if (note.object as? NSWindow) === session.surface.window {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isFullScreen = true
                    barVisible = false
                }
                focus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if (note.object as? NSWindow) === session.surface.window {
                showWork?.cancel()
                hideWork?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) {
                    isFullScreen = false
                    barVisible = false
                }
                focus()
            }
        }
    }

    private func revealBar() {
        showWork?.cancel()
        hideWork?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            barVisible = true
        }
    }

    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem {
            guard !hoveringBar else { return }
            withAnimation(.easeIn(duration: 0.18)) {
                barVisible = false
            }
            focus()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private var title: String {
        switch session.stage {
        case .preparing: return "正在准备连接"
        case .approving: return session.target.isTrusted ? "正在免码直连" : "等待对方确认"
        case .connecting: return "正在接收第一帧"
        default: return "正在断开"
        }
    }

    private var bar: some View {
        HStack(spacing: 13) {
            if session.canControl {
                Button(session.controlling ? "暂停控制" : "接管键鼠") {
                    session.setControl(!session.controlling, manual: true)
                }.buttonStyle(.borderedProminent).disabled(session.switching)
            } else {
                Label("仅观看", systemImage: "eye")
            }
            Button {
                session.setPrivacy(!session.privacyActive)
                focus()
            } label: {
                Label(session.privacyActive ? "已息屏" : "隐私息屏", systemImage: session.privacyActive ? "eye.slash.fill" : "eye")
            }
            .foregroundColor(session.privacyActive ? Color(red: 0.48, green: 0.88, blue: 0.65) : .white.opacity(0.85))
            .help(session.privacyNote.isEmpty ? "切换被控端零驱动隐私黑幕" : session.privacyNote)
            Button {
                session.fillMode.toggle()
                focus()
            } label: {
                Image(systemName: session.fillMode ? "rectangle.arrowtriangle.2.outward" : "aspectratio")
            }
            .help(session.fillMode ? "当前：铺满无黑边（点击切回完整比例）" : "当前：完整比例（点击铺满无黑边）")
            Menu {
                Text("当前目标   \(session.quality.summary)")
                Text("接收画面   \(Int(session.size.width)) × \(Int(session.size.height)) px")
                if session.coalescedDisplays > 1 {
                    Text("已自动归拢 \(session.coalescedDisplays) 块屏幕为单屏")
                }
                Divider()
                ForEach(Preset.allCases, id: \.self) { preset in
                    let q = preset == .custom ? model.options.custom : preset.quality
                    Button("\(preset.rawValue)     \(q.summary)") {
                        session.adjust(q)
                    }.disabled(!q.valid || q == session.quality)
                }
                Divider()
                Text("只改本次传输，切换后需重新接管键鼠")
            } label: { Label("画质", systemImage: "slider.horizontal.3") }
                .fixedSize().disabled(session.switching)
            Menu {
                Picker("键位", selection: $model.options.mode) {
                    ForEach(mappings.indices, id: \.self) { idx in Text(mappings[idx]).tag(idx) }
                }
                Button(textMode ? "使用实体键位" : "开启文字输入") {
                    textMode.toggle()
                    session.surface.input.textMode = textMode
                    focus()
                }
                Divider()
                Button("发送 Alt + Tab") { sendChord(0x38, 0x0f) }
                Button("发送 Ctrl + W") { sendChord(0x1d, 0x11) }
                Button("发送 Windows 键") { sendChord(0x15b) }
            } label: { Label(textMode ? "文字输入" : mappings[model.options.mode], systemImage: "keyboard") }
                .fixedSize().disabled(!session.controlling)
            Button {
                session.setLock(!session.locked)
            } label: { Image(systemName: session.locked ? "lock.fill" : "computermouse") }
                .help("相对鼠标模式，按 Control + Option + Return 退出").disabled(!session.controlling)
            if session.canHear {
                HStack(spacing: 7) {
                    Button { volume = volume > 0 ? 0 : 1 } label: { Image(systemName: volume > 0 ? "speaker.wave.2" : "speaker.slash") }
                    Slider(value: $volume, in: 0...1).frame(width: 68)
                }.onChange(of: volume) { _, v in session.volume(v) }
            } else if !session.audioNote.isEmpty {
                Image(systemName: "speaker.badge.exclamationmark").foregroundColor(.orange).help(session.audioNote)
            }
            Spacer(minLength: 2)
            Button { expanded.toggle(); focus() } label: {
                Label("\(session.metrics.shown) fps", systemImage: "chart.bar.xaxis").monospacedDigit()
            }.help("实时性能")
            Button { session.surface.window?.toggleFullScreen(nil) } label: {
                Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }.help("全屏（Control + Option + F）")
            Button("断开") {
                if isFullScreen { session.surface.window?.toggleFullScreen(nil) }
                session.finish()
            }.foregroundColor(Color(red: 1, green: 0.46, blue: 0.42))
        }
        .buttonStyle(.plain)
        .padding(.leading, isFullScreen ? 22 : 84)
        .padding(.trailing, 20)
        .frame(height: 50)
        .background(Color(red: 0.095, green: 0.12, blue: 0.17).opacity(isFullScreen ? 0.94 : 1))
        .environment(\.colorScheme, .dark)
    }

    private func focus() {
        if session.controlling { session.surface.window?.makeFirstResponder(session.surface.input) }
    }

    private func sendChord(_ keys: Int...) {
        guard session.controlling else { return }
        session.surface.input.releaseAll()
        for k in keys { session.send(RemoteKeys.packet(k, true)) }
        for k in keys.reversed() { session.send(RemoteKeys.packet(k, false)) }
        focus()
    }

    private var monitor: some View {
        let m = session.metrics
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("局域网直连   ·   " + session.mediaInfo)
                Spacer()
                Text(session.audioNote.isEmpty ? (session.canHear ? "Opus · \(m.audioPackets) 包" : "无音频") : "系统声音不可用")
            }.foregroundColor(.white.opacity(0.75))
            HStack(spacing: 12) {
                cell("网络 RTT", m.rtt)
                cell("消息往返", m.echo)
                cell("视频码率", m.bitrate)
                cell("接收 / 解码 / 上屏 fps", "\(m.receive) / \(m.decoded) / \(m.shown)")
                cell("平均解码", m.decoding)
                cell("绘制到显示", m.presenting)
                cell("抖动", m.jitter)
                cell("累计丢包", m.lost)
                cell("丢帧", m.dropped)
            }
        }.font(.system(size: 11)).padding(.vertical, 11).padding(.horizontal, 18)
            .background(Color(red: 0.11, green: 0.14, blue: 0.19))
    }

    private func cell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).foregroundColor(.white.opacity(0.63))
            Text(value).monospacedDigit().foregroundColor(.white)
        }.lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: label.contains("/") ? 190 : 100, alignment: .leading)
    }
}
