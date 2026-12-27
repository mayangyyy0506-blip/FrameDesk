import SwiftUI

private struct ScreenView: NSViewRepresentable {
    let surface: Surface
    func makeNSView(context: Context) -> Surface { surface }
    func updateNSView(_ nsView: Surface, context: Context) {}
}

struct Workspace: View {
    @ObservedObject var model: Model
    @ObservedObject var session: Session
    @StateObject private var orbController = MacOrbController()
    @State private var didAutoFullScreen = false

    var body: some View {
        ZStack {
            // Pure full-bleed Metal video canvas with ZERO SwiftUI overlay blocking trackpad/mouse hitTest!
            ScreenView(surface: session.surface)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            // Non-blocking status toast
            VStack {
                if session.switching || !session.qualityNote.isEmpty {
                    Text(session.switching ? "正在切换画质（鼠标控制保持开启）…" : session.qualityNote)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.vertical, 8).padding(.horizontal, 16)
                        .background(.black.opacity(0.82), in: Capsule())
                        .padding(.top, 18)
                }
                Spacer()
                if session.locked {
                    Text("游戏相对鼠标已锁定    ·    按 Control + Option + Return 释放")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.vertical, 7).padding(.horizontal, 16)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, 16)
                }
            }
            .allowsHitTesting(false)

            // Connecting / Approval / Auto-Reconnecting waiting view with BIG RED cancel button
            if session.stage != .live {
                Color(nsColor: .windowBackgroundColor)
                VStack(spacing: 22) {
                    Image(nsImage: Brand.logo)
                    Text(!model.reconnectingMessage.isEmpty ? model.reconnectingMessage : title)
                        .font(.system(size: 24, weight: .bold))
                    Text(session.peerName == session.target.endpoint ? session.target.endpoint : "\(session.peerName)  ·  \(session.target.endpoint)")
                        .font(.body.monospaced()).foregroundStyle(.secondary)
                    if session.stage == .approving {
                        if session.target.isTrusted {
                            ProgressView().controlSize(.small)
                            Text("正在通过设备公钥核验已信任设备，无需输入控制码…").foregroundStyle(.secondary)
                        } else {
                            Text(session.digits)
                                .font(.system(size: 30, weight: .semibold, design: .monospaced))
                                .foregroundStyle(highlight)
                                .padding(.horizontal, 26).padding(.vertical, 16)
                                .background(blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                            Text(session.target.requestTrust
                                 ? "请在对方设备核对这组确认码并批准，确认后双方将建立双向信任（下次免码直连）。"
                                 : "请在对方设备核对这组确认码并批准（本次为单次连接，不保存信任）。")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Button {
                        if session.surface.window?.styleMask.contains(.fullScreen) == true {
                            session.surface.window?.toggleFullScreen(nil)
                        }
                        model.cancelReconnectAndExit("已取消连接")
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "xmark.circle.fill")
                            Text("取消连接")
                        }
                        .frame(width: 220)
                    }
                    .buttonStyle(DangerButton())
                }
            }
        }
        .background(Color.black)
        .onAppear {
            session.surface.input.onToggleFullscreen = {
                session.surface.window?.toggleFullScreen(nil)
            }
            session.surface.input.onCanvasClick = {
                orbController.collapse(reDock: true)
            }
            if session.stage == .live, let win = session.surface.window {
                attachOrbIfNeeded(win)
            }
        }
        .onDisappear {
            orbController.detach()
            restorePresentationOptions()
        }
        .onChange(of: session.stage) { _, newStage in
            if newStage == .live {
                if let win = session.surface.window {
                    attachOrbIfNeeded(win)
                    if !didAutoFullScreen && ProcessInfo.processInfo.environment["FRAMEDESK_MODE"] == nil {
                        didAutoFullScreen = true
                        if !win.styleMask.contains(.fullScreen) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                if session.stage == .live && !win.styleMask.contains(.fullScreen) {
                                    win.toggleFullScreen(nil)
                                }
                            }
                        }
                    }
                }
            } else if newStage == .ended {
                orbController.detach()
                restorePresentationOptions()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if (note.object as? NSWindow) === session.surface.window {
                // Hide macOS menu bar & Dock in fullscreen for true native-PC immersion.
                NSApp.presentationOptions = [.fullScreen, .autoHideMenuBar, .autoHideDock]
                orbController.isFullScreen = true
                orbController.reposition()
                focus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if (note.object as? NSWindow) === session.surface.window {
                restorePresentationOptions()
                orbController.isFullScreen = false
                orbController.reposition()
                focus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard let win = note.object as? NSWindow, win === session.surface.window else { return }
            updateSpaceResidency(window: win)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            guard let win = session.surface.window else { return }
            updateSpaceResidency(window: win, forceBackground: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard let win = session.surface.window else { return }
            updateSpaceResidency(window: win)
        }
    }

    private func updateSpaceResidency(window: NSWindow, forceBackground: Bool = false) {
        guard session.stage == .live else { return }
        let visible = !forceBackground && NSApp.isActive && window.occlusionState.contains(.visible)
        if !visible {
            session.setBackgroundResident(true)
            orbController.setHiddenForSpaceSwitch(true)
            restorePresentationOptions()
        } else {
            session.setBackgroundResident(false)
            orbController.setHiddenForSpaceSwitch(false)
            if window.styleMask.contains(.fullScreen) {
                NSApp.presentationOptions = [.fullScreen, .autoHideMenuBar, .autoHideDock]
            }
            window.makeKey()
            focus()
        }
    }

    private func attachOrbIfNeeded(_ win: NSWindow) {
        guard ProcessInfo.processInfo.environment["FRAMEDESK_MODE"] == nil else { return }
        orbController.attach(to: win, model: model, session: session)
    }

    private func restorePresentationOptions() {
        if !NSApp.presentationOptions.isEmpty {
            NSApp.presentationOptions = []
        }
    }

    private var title: String {
        switch session.stage {
        case .preparing: return "正在准备连接"
        case .approving: return session.target.isTrusted ? "正在免码直连" : "等待对方确认"
        case .connecting: return "正在接收第一帧"
        default: return "正在断开"
        }
    }

    private func focus() {
        if session.controlling { session.surface.window?.makeFirstResponder(session.surface.input) }
    }
}
