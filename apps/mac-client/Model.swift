import SwiftUI
import Combine

enum Page: String, CaseIterable {
    case home = "连接设备", quality = "画面与声音", keys = "键盘与鼠标", help = "连接指南"
    var symbol: String {
        switch self {
        case .home: return "display"
        case .quality: return "slider.horizontal.3"
        case .keys: return "keyboard"
        case .help: return "questionmark.circle"
        }
    }
}
enum Preset: String, CaseIterable, Codable {
    case native = "自适应流畅", ultra120 = "120帧 丝滑", fast = "极速", normal = "1080p", clear = "2K 高清", design = "4K 超清", animate = "高码率", custom = "自定义"

    /// Computes a crisp, low-latency resolution matching the Mac display's exact aspect ratio
    /// (e.g. 1680×1050 on 16:10 MacBook, ~1680×944 on 16:9 display) so Windows UI & fonts
    /// appear ~15% larger and match Mac's natural visual comfort while keeping ultra-low latency.
    static func adaptiveMacSize(maxLongEdge: Int = 1680) -> (Int, Int) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let safeTop = screen?.safeAreaInsets.top ?? 0
        let logicalW = max(640.0, Double(screen?.frame.width ?? 1440))
        let logicalH = max(360.0, Double((screen?.frame.height ?? 900) - safeTop))
        let long = max(logicalW, logicalH)
        let scale = Double(maxLongEdge) / long
        var w = Int((logicalW * scale).rounded()) & ~1
        var h = Int((logicalH * scale).rounded()) & ~1
        w = max(1280, min(maxLongEdge, w))
        h = max(720, min(maxLongEdge, h))
        return (w, h)
    }

    var quality: Quality {
        switch self {
        case .native:
            let (w, h) = Self.adaptiveMacSize(maxLongEdge: 1680)
            return Quality(Width: w, Height: h, FPS: 60, Kbps: 14000)
        case .ultra120:
            let (w, h) = Self.adaptiveMacSize(maxLongEdge: 1680)
            return Quality(Width: w, Height: h, FPS: 120, Kbps: 24000)
        case .fast: return Quality(Width:1280,Height:720,FPS:60,Kbps:8000)
        case .normal,.custom: return Quality()
        case .clear: return Quality(Width:2560,Height:1440,FPS:60,Kbps:24000)
        case .design: return Quality(Width:3840,Height:2160,FPS:60,Kbps:36000)
        case .animate: return Quality(Width:1920,Height:1080,FPS:60,Kbps:22000)
        }
    }
    var detail: String {
        switch self {
        case .native:return "按 Mac 屏幕比例自适应 60fps（约 1680×1050 · 14Mbps），字体大小舒适且超低延迟跟手。"
        case .ultra120:return "自适应比例 + 120fps 高刷丝滑模式，适合高刷显示器与动作游戏。"
        case .fast:return "优先降低传输负载，适合带宽有限的网络。"
        case .normal:return "兼顾文字清晰度与响应速度，适合日常操作。"
        case .clear:return "保留更多纹理和界面细节，适合 2K 显示器。"
        case .design:return "最高 4K 60fps 空间分辨率，细节零损失。"
        case .animate:return "为高动态游戏和连续拖拽增加码率，使用 60 fps 目标。"
        case .custom:return "分别指定传输尺寸上限、帧率与目标码率。"
        }
    }
}
let mappings = ["Mac 习惯","Windows 键位","专业 3D","自定义"]
struct Options: Codable {
    var preset = Preset.native
    var custom = Quality()
    var audio = true
    var mode = 2
    var sensitivity = 1.0
    var commandCtrl = true
    var optionCtrl = false
    var winCtrlAsCommand = true
    var relayEnabled = false
    var relayURL = ""
    var turnURL = ""
    var turnUser = ""
    var turnPass = ""
    var publicTCPPort = 0
    var quality: Quality { preset == .custom ? custom : preset.quality }

    enum CodingKeys: String, CodingKey {
        case preset, custom, audio, mode, sensitivity, commandCtrl, optionCtrl, winCtrlAsCommand
        case relayEnabled, relayURL, turnURL, turnUser, turnPass, publicTCPPort
    }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preset = (try? c.decode(Preset.self, forKey: .preset)) ?? .native
        custom = (try? c.decode(Quality.self, forKey: .custom)) ?? Quality()
        audio = (try? c.decode(Bool.self, forKey: .audio)) ?? true
        mode = (try? c.decode(Int.self, forKey: .mode)) ?? 2
        sensitivity = (try? c.decode(Double.self, forKey: .sensitivity)) ?? 1.0
        commandCtrl = (try? c.decode(Bool.self, forKey: .commandCtrl)) ?? true
        optionCtrl = (try? c.decode(Bool.self, forKey: .optionCtrl)) ?? false
        winCtrlAsCommand = (try? c.decode(Bool.self, forKey: .winCtrlAsCommand)) ?? true
        relayEnabled = (try? c.decode(Bool.self, forKey: .relayEnabled)) ?? false
        relayURL = (try? c.decode(String.self, forKey: .relayURL)) ?? ""
        turnURL = (try? c.decode(String.self, forKey: .turnURL)) ?? ""
        turnUser = (try? c.decode(String.self, forKey: .turnUser)) ?? ""
        turnPass = (try? c.decode(String.self, forKey: .turnPass)) ?? ""
        publicTCPPort = (try? c.decode(Int.self, forKey: .publicTCPPort)) ?? 0
    }
}

final class Model: ObservableObject {
    @Published var page = Page.home
    @Published var address = ""
    @Published var code = ""
    @Published var requestMutualTrust = true
    @Published var notification = ""
    @Published var problem = false
    @Published var session: Session?
    @Published var reconnectingMessage = ""
    @Published var localAddresses: [String] = []
    @Published var selectedLocalIP = ""
    private var retryWork: DispatchWorkItem?
    private var retryCount = 0
    private var activeTarget: ConnectTarget?
    private var initFinished = false
    @Published var options = Options() {
        didSet {
            guard initFinished else { return }
            if let bytes = try? JSONEncoder().encode(options) { UserDefaults.standard.set(bytes, forKey:"options") }
            if let session { apply(session.surface.input) }
            host.ctrlAsCommand = options.winCtrlAsCommand
            host.manualPublicTCPPort = UInt16(clamping: max(0, min(65535, options.publicTCPPort)))
            host.configureRelay(url: options.relayURL, turnURL: options.turnURL, turnUser: options.turnUser, turnPass: options.turnPass, enabled: options.relayEnabled)
        }
    }
    @Published var recent = UserDefaults.standard.stringArray(forKey:"recent") ?? []
    let trustStore: TrustStore
    let host: MacHost
    private var cancellables: Set<AnyCancellable> = []

    init(trustStore: TrustStore = TrustStore(), startHost: Bool = true) {
        self.trustStore = trustStore
        self.host = MacHost(store: trustStore)
        if let data = UserDefaults.standard.data(forKey:"options"),
           let v = try? JSONDecoder().decode(Options.self,from:data),
           mappings.indices.contains(v.mode), v.custom.valid { options = v }
        host.ctrlAsCommand = options.winCtrlAsCommand
        host.manualPublicTCPPort = UInt16(clamping: max(0, min(65535, options.publicTCPPort)))
        host.externalBusy = { [weak self] in self?.session != nil }

        trustStore.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        host.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        refreshLocalAddresses()
        initFinished = true
        if startHost && ProcessInfo.processInfo.environment["FRAMEDESK_MODE"] == nil,
           let first = localAddresses.first {
            selectedLocalIP = first
            host.startListening(ip: first)
            host.configureRelay(url: options.relayURL, turnURL: options.turnURL, turnUser: options.turnUser, turnPass: options.turnPass, enabled: options.relayEnabled)
        }
    }

    func refreshLocalAddresses() {
        localAddresses = TrustStore.localIPv4Addresses()
        if selectedLocalIP.isEmpty || !localAddresses.contains(selectedLocalIP) {
            selectedLocalIP = localAddresses.first ?? ""
        }
    }

    func selectLocalIP(_ ip: String) {
        selectedLocalIP = ip
        if !ip.isEmpty && host.allowIncoming {
            host.startListening(ip: ip)
            host.configureRelay(url: options.relayURL, turnURL: options.turnURL, turnUser: options.turnUser, turnPass: options.turnPass, enabled: options.relayEnabled)
        }
    }

    func copyLocalInvite() {
        guard !host.inviteString.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(host.inviteString, forType: .string)
        show("已复制本机完整邀请，在对方设备粘贴后即可发起连接。")
    }

    func apply(_ input: RemoteInput) {
        input.mode = options.mode
        input.sensitivity = options.sensitivity
        input.commandAsControl = options.commandCtrl
        input.optionAsControl = options.optionCtrl
    }
    func splitInvite(_ text: String) {
        if let sep = text.firstIndex(of:"#") {
            address = String(text[..<sep]).trimmingCharacters(in:.whitespacesAndNewlines)
            code = String(text[text.index(after:sep)...]).trimmingCharacters(in:.whitespacesAndNewlines)
        }
    }
    func pasted() {
        guard let text = NSPasteboard.general.string(forType:.string),
              let invite = try? Invitation(address:text,code:"") else {
            show("剪贴板中没有可用的完整邀请，请在对方设备点击“复制完整邀请”。",error:true)
            return
        }
        address = invite.endpoint
        code = invite.pin
        show("已粘贴邀请，请核对主机地址。")
    }
    func show(_ text:String,error:Bool=false) {problem = error; notification = text}

    func start() {
        guard session == nil else {return}
        if host.isBusy {
            show("本机正在被远程控制，请先断开当前共享后再发起对外连接。", error: true)
            return
        }
        guard options.quality.valid else {show("请先在画面设置中检查自定义参数。",error:true);return}
        do {
            let invite = try Invitation(address:address,code:code)
            launch(target: .invite(invite, requestTrust: requestMutualTrust))
            address = invite.endpoint
            code = ""
        } catch { show(error.localizedDescription,error:true) }
    }

    func connectTrusted(_ device: TrustedDevice) {
        guard session == nil else {return}
        if host.isBusy {
            show("本机正在被远程控制，请先断开当前共享后再发起对外连接。", error: true)
            return
        }
        guard options.quality.valid else {show("请先在画面设置中检查自定义参数。",error:true);return}
        do {
            let ep = try EndpointAddress(device.endpoint)
            launch(target: .trusted(device, ep))
        } catch {
            show("已信任设备的地址无效，请更新该设备的局域网地址。", error: true)
        }
    }

    func updateTrustedAddress(_ device: TrustedDevice, address raw: String) -> Bool {
        do {
            let ep = try EndpointAddress(raw)
            trustStore.updateEndpoint(pubKey: device.pubKey, endpoint: ep.endpoint)
            show("已更新 \(device.name) 的地址为 \(ep.endpoint)（身份仍由设备公钥校验）。")
            return true
        } catch {
            show(error.localizedDescription, error: true)
            return false
        }
    }

    func revokeTrusted(_ device: TrustedDevice) {
        trustStore.revoke(pubKey: device.pubKey)
        show("已撤销对 \(device.name) 的信任，下次连接需重新输入控制码。")
    }

    func cancelReconnectAndExit(_ message: String = "已断开连接") {
        retryWork?.cancel()
        retryWork = nil
        retryCount = 0
        activeTarget = nil
        reconnectingMessage = ""
        if let s = session {
            s.finish(message, userInitiated: true)
        }
        session = nil
        page = .home
        code = ""
        show(message, error: false)
    }

    private func launch(target: ConnectTarget, isRetry: Bool = false) {
        retryWork?.cancel()
        retryWork = nil
        if !isRetry {
            retryCount = 0
            reconnectingMessage = ""
        }
        activeTarget = target
        guard let connection = Session(target: target, store: trustStore, quality: options.quality, audio: options.audio) else {
            show("无法使用 Metal 显示画面。", error: true)
            return
        }
        apply(connection.surface.input)
        connection.onStage = { [weak self, weak connection] stage in
            guard let self, let connection, self.session === connection else { return }
            if stage == .live {
                self.retryCount = 0
                self.reconnectingMessage = ""
                self.recent = Array(([target.endpoint] + self.recent.filter { $0 != target.endpoint }).prefix(4))
                UserDefaults.standard.set(self.recent, forKey: "recent")
            } else if stage == .ended {
                let inTest = ProcessInfo.processInfo.environment["FRAMEDESK_MODE"] != nil
                if !inTest && !connection.endedByUserOrPeer {
                    // Case 1: First-click transient startup glitch -> seamless silent retry up to 2 times.
                    if !connection.wasLive && self.retryCount < 2 {
                        self.retryCount += 1
                        let attempt = self.retryCount
                        self.reconnectingMessage = "正在自动重试建立连接（第 \(attempt) 次）…"
                        let work = DispatchWorkItem { [weak self] in
                            guard let self, self.activeTarget != nil else { return }
                            self.launch(target: target, isRetry: true)
                        }
                        self.retryWork = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(attempt) * 0.4, execute: work)
                        return
                    }
                    // Case 2: Resident trusted session hit unexpected Wi-Fi blip/sleep -> silent auto-reconnect!
                    if connection.wasLive && target.isTrusted {
                        self.retryCount += 1
                        let attempt = self.retryCount
                        let delays = [1.0, 2.0, 4.0, 6.0]
                        let wait = delays[min(attempt - 1, delays.count - 1)]
                        self.reconnectingMessage = "网络波动，正在无感自动重连（第 \(attempt) 次）…"
                        let work = DispatchWorkItem { [weak self] in
                            guard let self, self.activeTarget != nil else { return }
                            self.launch(target: target, isRetry: true)
                        }
                        self.retryWork = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
                        return
                    }
                }
                self.retryWork?.cancel()
                self.retryWork = nil
                self.retryCount = 0
                self.activeTarget = nil
                self.reconnectingMessage = ""
                self.session = nil
                self.page = .home
                self.code = ""
                self.show(connection.reason.isEmpty ? "已断开连接" : connection.reason, error: !connection.reason.isEmpty)
            }
        }
        session = connection
        show("")
        connection.start()
    }

    func forget() {
        recent = []
        UserDefaults.standard.removeObject(forKey:"recent")
    }
}
