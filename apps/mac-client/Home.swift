import SwiftUI
import Combine
import CoreImage.CIFilterBuiltins

private struct QRCodeView: View {
    let text: String
    var size: CGFloat = 132
    private let context = CIContext()

    var body: some View {
        if let img = render() {
            Image(nsImage: img)
                .interpolation(.none)
                .resizable()
                .frame(width: size, height: size)
                .padding(8)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func render() -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

let blue = Color(red:0.18,green:0.37,blue:0.92)
private func adaptive(_ light: NSColor,_ dark: NSColor) -> Color {
    Color(nsColor:NSColor(name:nil) { appearance in
        appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ? dark:light
    })
}
let highlight = adaptive(NSColor(srgbRed:0.16,green:0.33,blue:0.83,alpha:1),NSColor(srgbRed:0.47,green:0.68,blue:1,alpha:1))
private let board = adaptive(.white,NSColor(srgbRed:0.124,green:0.152,blue:0.206,alpha:1))
private let base = adaptive(NSColor(srgbRed:0.964,green:0.972,blue:0.986,alpha:1),NSColor(srgbRed:0.076,green:0.094,blue:0.135,alpha:1))
private let line = Color.primary.opacity(0.10)

struct DeskRoot: View {
    @ObservedObject var model: Model
    var body: some View {
        Group {
            if let session = model.session {
                Workspace(model:model,session:session).id(ObjectIdentifier(session))
            } else {
                HStack(spacing:0) {
                    sidebar
                    ZStack {
                        base
                        switch model.page {
                        case .home: ConnectionForm(model:model)
                        case .quality: PictureSettings(options:$model.options)
                        case .keys: KeySettings(options:$model.options)
                        case .help: Instructions()
                        }
                    }.frame(maxWidth:.infinity,maxHeight:.infinity)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if let version = Bundle.main.object(forInfoDictionaryKey: "LuXianVersion") as? String {
                            Text("v" + version)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.trailing, 18).padding(.vertical, 6)
                                .background(base)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
        }.tint(blue).ignoresSafeArea()
    }
    private var sidebar: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:12) {
                Image(nsImage:Brand.logo)
                VStack(alignment:.leading,spacing:2) {
                    Text("璐线").font(.system(size:21,weight:.bold))
                    Text("LuXian").font(.system(size:12,weight:.medium,design:.rounded)).opacity(0.7)
                }
            }.padding(.leading,10).padding(.bottom,32)
            ForEach(Page.allCases,id:\.self) { item in
                Button {
                    model.page = item
                    model.show("")
                } label:{
                    HStack(spacing:12) {
                        Image(systemName:item.symbol).font(.system(size:16,weight:.medium)).frame(width:22)
                        Text(item.rawValue).font(.system(size:14,weight:.medium))
                        Spacer()
                    }.foregroundColor(.white.opacity(model.page == item ? 1:0.76))
                        .padding(.horizontal,13).frame(height:42)
                        .background(RoundedRectangle(cornerRadius:10).fill(model.page == item ? blue : Color.clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if !model.trustStore.devices.isEmpty {
                HStack {
                    Text("已信任设备").font(.caption)
                    Spacer()
                    Text("\(model.trustStore.devices.count)").font(.caption).opacity(0.75)
                }.opacity(0.65).padding(.horizontal,14).padding(.top,22)
                ForEach(model.trustStore.devices.prefix(5)) { device in
                    Button {
                        model.page = .home
                        model.connectTrusted(device)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.shield.fill").foregroundStyle(Color(red: 0.42, green: 0.86, blue: 0.62)).font(.system(size: 12))
                            Text(device.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Spacer()
                        }
                    }.buttonStyle(.plain).padding(.horizontal,14).frame(height:28)
                }
            } else if !model.recent.isEmpty {
                HStack {
                    Text("最近连接").font(.caption)
                    Spacer()
                    Button("清除"){model.forget()}.buttonStyle(.plain).font(.caption)
                }.opacity(0.65).padding(.horizontal,14).padding(.top,25)
                ForEach(model.recent, id:\.self){ endpoint in
                    Button {
                        model.address = endpoint;model.code = "";model.page = .home;model.show("请输入对方的新控制码。")
                    } label:{
                        Label(endpoint,systemImage:"desktopcomputer").font(.system(size:12,design:.monospaced)).lineLimit(1)
                    }.buttonStyle(.plain).padding(.leading,14).frame(height:26)
                }
            }
            Spacer(minLength:12)
            Rectangle().fill(Color.white.opacity(0.12)).frame(height:1).padding(.horizontal,9).padding(.bottom,12)
            HStack(spacing:11) {
                Image(systemName:"laptopcomputer").font(.system(size:21))
                VStack(alignment:.leading,spacing:4){
                    Text(model.trustStore.deviceName).font(.system(size:13,weight:.medium)).lineLimit(1)
                    Text("ID \(model.trustStore.deviceID.prefix(9))").font(.system(size:11,design:.monospaced)).opacity(0.65)
                }
            }.padding(.horizontal,12).padding(.bottom,8)
        }
        .padding(.top,62).padding(.bottom,18).padding(.horizontal,16).frame(width:216)
        .foregroundColor(.white).background(LinearGradient(colors:[Color(red:0.10,green:0.15,blue:0.25),Color(red:0.065,green:0.095,blue:0.17)],startPoint:.topLeading,endPoint:.bottomTrailing))
    }
}

private struct Heading: View {
    let title: String, subtitle: String
    var network = false
    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack{
                Text(title).font(.system(size:27,weight:.bold))
                Spacer()
                if network {
                    Label("局域网 + 5G 自动穿透",systemImage:"arrow.left.arrow.right.circle").font(.system(size:12,weight:.medium))
                        .foregroundStyle(highlight).padding(.horizontal,11).padding(.vertical,6)
                        .background(highlight.opacity(0.11),in:Capsule())
                }
            }
            Text(subtitle).font(.system(size:14)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
}

private extension View {
    func panel(_ padding:CGFloat=22)->some View {
        self.padding(padding).frame(maxWidth:.infinity,alignment:.leading)
            .background(board,in:RoundedRectangle(cornerRadius:16))
            .overlay(RoundedRectangle(cornerRadius:16).stroke(line,lineWidth:1))
            .shadow(color:.black.opacity(0.025),radius:6,y:3)
    }
    func pane()->some View {
        ScrollView {
            self.frame(maxWidth:656,alignment:.leading).padding(.horizontal,42).padding(.vertical,32)
                .frame(maxWidth:.infinity,alignment:.center)
        }
    }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration:Configuration)->some View {
        configuration.label.foregroundColor(.white).font(.system(size:16,weight:.bold))
            .frame(maxWidth:.infinity).frame(height:48)
            .background(LinearGradient(colors:[blue,Color(red:0.16,green:0.32,blue:0.86)],startPoint:.leading,endPoint:.trailing),in:RoundedRectangle(cornerRadius:12))
            .contentShape(Rectangle()).opacity(configuration.isPressed ? 0.78 : 1)
    }
}

struct DangerButton: ButtonStyle {
    func makeBody(configuration:Configuration)->some View {
        configuration.label.foregroundColor(.white).font(.system(size:16,weight:.bold))
            .frame(height:46).padding(.horizontal, 22)
            .background(LinearGradient(colors:[Color(red:0.88,green:0.16,blue:0.16),Color(red:0.74,green:0.10,blue:0.12)],startPoint:.leading,endPoint:.trailing),in:RoundedRectangle(cornerRadius:12))
            .contentShape(Rectangle()).opacity(configuration.isPressed ? 0.78 : 1)
    }
}

private struct ConnectionForm: View {
    @ObservedObject var model: Model
    @FocusState private var focus: Int?
    @State private var editingPubKey: String?
    @State private var editingAddress = ""
    @State private var approveInput = true
    @State private var approveTrust = true
    @State private var hasScreenRec = MacPermissions.hasScreenRecording
    @State private var hasAccess = MacPermissions.hasAccessibility
    private let permTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            Heading(title:"璐线互控工作台",subtitle:"本机可生成控制码供对方控制，也可一键免码直连已信任设备（双端界面完全对等）。",network:true)

            // Active incoming control banner (single-direction exclusivity + BIG RED END BUTTON)
            if !model.host.activePeer.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Image(systemName: "antenna.radiowaves.left.and.right").foregroundStyle(.red).font(.system(size: 20))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在被远程控制：\(model.host.activePeer)").font(.system(size: 15, weight: .bold))
                            Text("单向独占中 · 按 Control + Option + F10 也可随时亮屏并断开。").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    Button {
                        model.host.stopActiveSession("本机主动停止共享", userStopped: true)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "power")
                            Text("结束远程共享（恢复本机屏幕）")
                        }.frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DangerButton())
                }.panel(18)
            }

            // Incoming untrusted approval card
            if let req = model.host.pendingApproval {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: "person.badge.shield.checkmark").foregroundStyle(highlight).font(.system(size: 17))
                        Text("收到来自 \(req.peerName) (\(req.peerIP)) 的控制请求").font(.system(size: 15, weight: .semibold))
                    }
                    Text("请核对对方屏幕上的 4 组确认码，完全一致后再批准：").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text(req.digits)
                        .font(.system(size: 24, weight: .semibold, design: .monospaced))
                        .foregroundStyle(highlight)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    HStack(spacing: 18) {
                        Toggle("允许键盘与鼠标", isOn: $approveInput).toggleStyle(.checkbox)
                        if req.requestTrust {
                            Toggle("双向信任此设备（下次免码直连）", isOn: $approveTrust).toggleStyle(.checkbox)
                        }
                    }.font(.system(size: 13))
                    HStack(spacing: 12) {
                        Button("拒绝连接") { req.resolve(false, false, false, false) }
                            .buttonStyle(DangerButton())
                        Spacer()
                        Button {
                            req.resolve(approveInput, true, req.requestTrust && approveTrust, true)
                        } label: {
                            Text("核对一致，开始共享").padding(.horizontal, 18)
                        }
                        .buttonStyle(PrimaryButton()).frame(maxWidth: 240)
                    }
                }.panel(18)
            }

            // Local device (be controlled) card
            localHostCard

            // Trusted devices quick-connect card
            if !model.trustStore.devices.isEmpty {
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        Image(systemName:"checkmark.shield.fill").foregroundStyle(Color.green).font(.system(size:16))
                        Text("已信任设备").font(.system(size:16,weight:.semibold))
                        Spacer()
                        Text("点击即可免码直连").font(.system(size:12)).foregroundStyle(.secondary)
                    }
                    Divider()
                    ForEach(model.trustStore.devices) { device in
                        trustedRow(device)
                    }
                }.panel(18)
            }

            // Pair new device card
            VStack(alignment:.leading,spacing:13) {
                HStack(spacing:9) {
                    Image(systemName:"desktopcomputer").foregroundStyle(highlight).font(.system(size:16,weight:.medium))
                    Text("连接新设备（输入对方控制码）").font(.system(size:16,weight:.semibold))
                    Spacer()
                    Button {model.pasted();focus = nil} label:{Label("粘贴完整邀请",systemImage:"doc.on.clipboard")}
                        .buttonStyle(.plain).foregroundStyle(highlight)
                }
                Divider()
                HStack(spacing: 12) {
                    input("对方地址","例如 192.168.1.10",binding:$model.address,id:1)
                        .onChange(of:model.address){_,s in model.splitInvite(s)}
                    input("20 位控制码","输入对方控制码",binding:$model.code,id:2)
                }
                Toggle("首次核验后双向信任此设备（下次免输控制码，并允许互控）", isOn: $model.requestMutualTrust)
                    .toggleStyle(.checkbox)
                    .font(.system(size:13))
                Button(action:connect) {
                    HStack{Text("发起连接");Image(systemName:"arrow.right")}
                }.buttonStyle(PrimaryButton()).disabled(model.host.isBusy)
                HStack(spacing:6) {
                    Image(systemName:model.problem ? "exclamationmark.circle":"lock.shield")
                    Text(model.notification.isEmpty ? "基于设备公钥加密核验；双端确认后永久记住，可随时撤销。" : model.notification)
                        .lineLimit(2)
                }.font(.system(size:12)).foregroundStyle(model.problem ? Color.red:Color.secondary)
                    .frame(maxWidth:.infinity,alignment:.center)
            }.panel(20)
        }.pane()
    }

    private var localHostCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "laptopcomputer.and.arrow.down").foregroundStyle(highlight).font(.system(size: 16, weight: .medium))
                Text("允许控制本机（生成控制码）").font(.system(size: 16, weight: .semibold))
                Spacer()
                Toggle("允许被连", isOn: Binding(
                    get: { model.host.allowIncoming },
                    set: { model.host.allowIncoming = $0 }
                )).toggleStyle(.switch).controlSize(.small)
            }
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("本机地址").font(.caption).foregroundStyle(.secondary)
                    if model.localAddresses.isEmpty {
                        Text("未检测到局域网 IP").font(.system(size: 13)).foregroundStyle(.red)
                    } else {
                        Picker("", selection: Binding(
                            get: { model.selectedLocalIP },
                            set: { model.selectLocalIP($0) }
                        )) {
                            ForEach(model.localAddresses, id: \.self) { ip in
                                Text(ip).tag(ip)
                            }
                        }.labelsHidden().frame(maxWidth: 180)
                    }
                }
                Spacer()
                if model.host.invitePin.isEmpty {
                    Button("生成本机控制码") { model.host.openInvite() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.host.listening || !model.host.allowIncoming)
                } else {
                    HStack(spacing: 8) {
                        Button("复制完整邀请") { model.copyLocalInvite() }
                            .buttonStyle(.borderedProminent)
                        Button("关闭") { model.host.closeInvite() }
                    }
                }
            }
            if !model.host.invitePin.isEmpty {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.host.invitePin)
                            .font(.system(size: 20, weight: .semibold, design: .monospaced))
                            .foregroundStyle(highlight)
                        Text("5 分钟有效 · 手机扫码或输入本机设备号 \(model.host.relayRoomID) + 控制码，局域网/5G 自动连").font(.caption).foregroundStyle(.secondary)
                        if !model.host.mobileInviteURL.isEmpty {
                            HStack(spacing: 8) {
                                Text(model.host.mobileBaseURL)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(highlight)
                                    .lineLimit(1)
                                Button("复制手机链接") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(model.host.mobileInviteURL, forType: .string)
                                    model.show("已复制鸿蒙手机直连地址，发到手机华为浏览器打开即可。")
                                }.controlSize(.small)
                            }
                        }
                    }
                    Spacer()
                    if !model.host.mobileInviteURL.isEmpty {
                        VStack(spacing: 4) {
                            QRCodeView(text: model.host.mobileInviteURL, size: 112)
                            Text("鸿蒙手机扫码").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            } else if !model.host.mobileBaseURL.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "iphone.radiowaves.left.and.right").foregroundStyle(highlight).font(.system(size: 12))
                    Text("已信任鸿蒙手机直连地址：\(model.host.mobileBaseURL)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.host.mobileBaseURL, forType: .string)
                        model.show("已复制鸿蒙手机访问地址。")
                    }.buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(highlight)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(base.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
            // macOS permission hints for being controlled
            HStack(spacing: 14) {
                permBadge("屏幕录制", granted: hasScreenRec) {
                    MacPermissions.requestScreenRecording()
                    MacPermissions.openScreenRecordingSettings()
                }
                permBadge("辅助功能（键鼠）", granted: hasAccess) {
                    MacPermissions.openAccessibilitySettings()
                }
                Spacer()
                Text(model.host.statusNote).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            if !hasScreenRec || !hasAccess {
                Text("提示：若系统设置里「璐线」开关已是蓝色但此处仍显示感叹号，请选中「璐线」点左下角「−」移除旧版签名记录，再点「+」重新添加本版「璐线」并开启开关即可永久生效。")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.host.relayStatus.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "globe").foregroundStyle(Color.green).font(.system(size: 11.5))
                    Text(model.host.relayStatus).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                    Text("设备号 \(model.host.relayRoomID)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
            if !model.host.directWANNote.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.shield.fill").foregroundStyle(highlight).font(.system(size: 11.5))
                    Text(model.host.directWANNote).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Divider()
            DisclosureGroup("高级网络设置（0元无限流量公网 TCP 穿墙 / 自定义中继）") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("推荐：在家里路由器开启「UPnP」即可全自动映射公网 TCP 穿墙端口（0元无限流量，穿透一切封禁 UDP 的公司 Wi-Fi）。若路由器不支持 UPnP，也可在路由器将外网任意 TCP 端口（如 8443）转发到本机 \(model.host.localTCPBridgePort)，并在下方填入外网端口：")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text("手动映射外网 TCP 端口（开启 UPnP 则保持 0）：").font(.system(size: 11.5))
                        TextField("0", value: $model.options.publicTCPPort, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder).font(.system(size: 11.5, design: .monospaced)).frame(width: 90)
                        Text("→ 本机 TCP \(model.host.localTCPBridgePort)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    Divider()
                    HStack(spacing: 8) {
                        TextField("可选自定义 TURN 地址（如 turns:host:443，默认留空走免费直连）", text: $model.options.turnURL)
                            .textFieldStyle(.roundedBorder).font(.system(size: 11.5, design: .monospaced))
                    }
                    if !model.options.turnURL.isEmpty {
                        HStack(spacing: 8) {
                            TextField("TURN 用户名", text: $model.options.turnUser)
                                .textFieldStyle(.roundedBorder).font(.system(size: 11.5))
                            SecureField("TURN 密码", text: $model.options.turnPass)
                                .textFieldStyle(.roundedBorder).font(.system(size: 11.5))
                        }
                    }
                    Toggle("改用自定义 Cloudflare Worker 信令中继（默认已双活内置）", isOn: $model.options.relayEnabled)
                        .toggleStyle(.switch).controlSize(.small)
                    if model.options.relayEnabled {
                        TextField("中继地址，例如 https://luxian-relay.xxx.workers.dev", text: $model.options.relayURL)
                            .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                    }
                }.padding(.top, 6)
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
        }.panel(18)
        .onAppear { refreshPermissions() }
        .onReceive(permTimer) { _ in
            if !hasScreenRec || !hasAccess { refreshPermissions() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
    }

    private func refreshPermissions() {
        hasScreenRec = MacPermissions.hasScreenRecording
        hasAccess = MacPermissions.hasAccessibility
    }

    private func permBadge(_ title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(granted ? Color.green : Color.orange)
                Text(granted ? "\(title)已授权" : "授权\(title)")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background((granted ? Color.green : Color.orange).opacity(0.11), in: Capsule())
        }.buttonStyle(.plain)
    }

    @ViewBuilder
    private func trustedRow(_ device: TrustedDevice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(device.name).font(.system(size: 14, weight: .semibold))
                        if device.mutual {
                            Text("双向信任").font(.system(size: 10, weight: .medium))
                                .foregroundStyle(highlight)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(highlight.opacity(0.12), in: Capsule())
                        }
                    }
                    Text("\(device.endpoint)  ·  指纹 \(device.deviceID)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("改地址") {
                    if editingPubKey == device.pubKey {
                        editingPubKey = nil
                    } else {
                        editingPubKey = device.pubKey
                        editingAddress = device.endpoint
                    }
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                Button("撤销") {
                    if editingPubKey == device.pubKey { editingPubKey = nil }
                    model.revokeTrusted(device)
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.red.opacity(0.85))
                Button {
                    model.connectTrusted(device)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                        Text("立即直连")
                    }
                    .foregroundColor(.white)
                    .font(.system(size: 13.5, weight: .bold))
                    .padding(.horizontal, 18).frame(height: 36)
                    .background(blue, in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(model.host.isBusy)
            }
            if editingPubKey == device.pubKey {
                HStack(spacing: 8) {
                    TextField("新的局域网 IP 地址", text: $editingAddress)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button("保存") {
                        if model.updateTrustedAddress(device, address: editingAddress) {
                            editingPubKey = nil
                        }
                    }.controlSize(.small)
                    Button("取消") { editingPubKey = nil }.controlSize(.small)
                }
            }
        }
        .padding(.vertical, 5)
    }

    private func connect(){
        focus = nil
        model.start()
        if model.session == nil {focus = model.address.isEmpty ? 1:2}
    }
    private func input(_ label:String,_ hint:String,binding:Binding<String>,id:Int)->some View {
        VStack(alignment:.leading,spacing:6){
            Text(label).font(.system(size:12,weight:.medium))
            HStack(spacing:8) {
                Image(systemName:id==1 ? "network":"key").frame(width:16).foregroundStyle(.secondary)
                TextField(hint,text:binding)
                    .textFieldStyle(.plain).font(.system(size:13,design:.monospaced))
                    .focused($focus,equals:id)
                    .onSubmit {
                        if id==1 && model.code.isEmpty {focus=2} else {connect()}
                    }
                    .autocorrectionDisabled()
                if !binding.wrappedValue.isEmpty{
                    Button {binding.wrappedValue=""} label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }.padding(.horizontal,10).frame(height:40)
                .background(base.opacity(0.55),in:RoundedRectangle(cornerRadius:9))
                .overlay(RoundedRectangle(cornerRadius:9).stroke(focus==id ? blue:line,lineWidth:focus==id ? 1.6:1))
        }
    }
}

private struct PictureSettings: View {
    @Binding var options: Options
    var body: some View {
        VStack(alignment:.leading,spacing:20){
            Heading(title:"画面与声音",subtitle:"设置下次连接的目标值。连接 Windows 时自动归拢多屏并适配本机屏幕分辨率。")
            VStack(alignment:.leading,spacing:16){
                Text("画质预设").font(.headline)
                Picker("画质预设",selection:$options.preset){
                    ForEach(Preset.allCases,id:\.self){preset in Text(preset.rawValue).tag(preset)}
                }.labelsHidden().pickerStyle(.segmented)
                Text(options.preset.detail).foregroundStyle(.secondary)
                Divider()
                if options.preset == .custom{
                    HStack {
                        field("宽度 px",$options.custom.Width)
                        field("高度 px",$options.custom.Height)
                        field("目标 fps",$options.custom.FPS)
                        field("码率 Kbps",$options.custom.Kbps)
                    }
                    if !options.custom.valid {
                        Text("请使用 320 × 180 至 16384 × 16384，最多 6710 万像素，1–240 fps，250–500000 Kbps。").font(.caption).foregroundStyle(.red)
                    }
                }else{
                    Text(options.quality.summary).font(.system(size:17,weight:.medium,design:.rounded))
                }
                Text("实际尺寸不超过主机屏幕，帧率受采集、编码、网络与屏幕刷新率影响。")
                    .font(.caption).foregroundStyle(.secondary)
            }.panel()
            VStack(alignment:.leading,spacing:13){
                Toggle("接收对方系统声音",isOn:$options.audio).toggleStyle(.switch)
                Text("需要对方同时允许。不会采集麦克风。").foregroundStyle(.secondary)
            }.panel()
            HStack{
                Label("H.264  ·  SDR",systemImage:"video")
                Spacer()
                if let screen = NSScreen.main {Text("本地显示器最高 \(screen.maximumFramesPerSecond) Hz")}
            }.foregroundStyle(.secondary).padding(.horizontal,4)
        }.pane()
    }
    private func field(_ title:String,_ binding:Binding<Int>)->some View{
        VStack(alignment:.leading) {
            Text(title).font(.caption)
            TextField("",value:binding,format:.number.grouping(.never)).textFieldStyle(.roundedBorder)
        }
    }
}

private struct KeySettings: View{
    @Binding var options: Options
    var body: some View{
        VStack(alignment:.leading,spacing:20){
            Heading(title:"键盘与鼠标",subtitle:"只在获得授权且会话处于前台时转发。切出窗口会释放已按下的按键。")
            VStack(alignment:.leading,spacing:17) {
                Text("Mac 控制 Windows 时的键位方案").font(.headline)
                Picker("键位方案",selection:$options.mode){
                    ForEach(mappings.indices,id:\.self){i in Text(mappings[i]).tag(i)}
                }.labelsHidden().pickerStyle(.segmented)
                if options.mode == 3{
                    Toggle("Command 映射到 Ctrl，关闭时映射到 Win",isOn:$options.commandCtrl)
                    Toggle("Option 映射到 Ctrl，关闭时映射到 Alt",isOn:$options.optionCtrl)
                } else {
                    Text(options.mode == 1 ? "⌘ → Win      ⌥ → Alt      ⌃ → Ctrl" : "⌘ → Ctrl      ⌥ → Alt      ⌃ → Ctrl")
                        .font(.system(size:15,weight:.medium,design:.rounded))
                    Text(options.mode == 2 ? "Option 配合左、中、右键操作 Maya 视口。没有中键时可尝试 Fn + 左键。" : "⌘Q、⌘W、⌘H、⌘M 和 ⌘Tab 保留给 Mac。")
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                Divider()
                HStack {
                    Text("相对鼠标灵敏度")
                    Slider(value:$options.sensitivity,in:0.1...3,step:0.1)
                    Text(String(format:"%.1f×",options.sensitivity)).monospacedDigit()
                }
            }.panel()
            VStack(alignment:.leading,spacing:12) {
                Text("Windows 控制本机 Mac 时的键位").font(.headline)
                Toggle("将 Windows 的 Ctrl 映射为 Mac 的 ⌘ Command（推荐）", isOn: $options.winCtrlAsCommand)
                    .toggleStyle(.switch)
                Text(options.winCtrlAsCommand ? "Windows 键盘按 Ctrl+C / V / Z 直接执行 Mac 的 ⌘C / V / Z，Win 键对应 ⌃Control。"
                     : "Windows 的 Win 键映射为 ⌘ Command，Ctrl 映射为 ⌃ Control。")
                    .font(.caption).foregroundStyle(.secondary)
            }.panel()
            VStack(alignment:.leading,spacing:10){
                Label("Control + Option + F 切换沉浸全屏  ·  Control + Option + Return 释放相对鼠标",systemImage:"keyboard").font(.headline)
                Text("全屏状态下将鼠标停在屏幕顶部正中约 0.35 秒即可滑出工具栏，不影响左右标签页操作。").foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.panel()
        }.pane()
    }
}

private struct Instructions: View {
    var body: some View {
        VStack(alignment:.leading,spacing:20){
            Heading(title:"连接指南",subtitle:"Mac 与 Windows 界面完全对等，任一端都可生成控制码或一键免码直连已信任设备。")
            VStack(spacing:19) {
                step(1,"首次双向信任","在被控端点击“生成本机控制码”，在另一端粘贴完整邀请或输入地址与 20 位控制码并保持勾选“双向信任”，核对确认码批准后双端永久记住对方公钥。")
                step(2,"免码直连与双向互控","之后在任一端首页点击“已信任设备 → 直连”即可免码控制对方。正在控制时保持单向独占，需反向控制时点一下“断开”再由另一端直连即可。")
                step(3,"沉浸全屏、多屏归拢与隐私息屏","连接 Windows 后自动归拢多屏、适配本机屏幕分辨率并默认开启零驱动隐私黑幕；进入沉浸全屏后顶栏自动隐藏，鼠标停顶部正中 0.35 秒即可呼出。")
                step(4,"安全撤销与急停","随时可在两端撤销信任；Windows 本机按 Ctrl + Alt + F10 立即恢复亮屏并断开，Mac 被控端在首页点“断开共享”立即终止。")
            }.panel()
        }.pane()
    }
    private func step(_ i:Int,_ title:String,_ detail:String)->some View{
        HStack(alignment:.top,spacing:14){
            Text("\(i)").font(.system(size:15,weight:.bold,design:.rounded)).foregroundStyle(highlight)
                .frame(width:30,height:30).background(highlight.opacity(0.11),in:Circle())
            VStack(alignment:.leading,spacing:6){
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}
