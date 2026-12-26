import SwiftUI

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
                }
            }
        }.tint(blue).ignoresSafeArea()
    }
    private var sidebar: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:12) {
                Image(nsImage:Brand.logo)
                VStack(alignment:.leading,spacing:2) {
                    Text("帧桥").font(.system(size:21,weight:.bold))
                    Text("FrameDesk").font(.system(size:12,weight:.medium,design:.rounded)).opacity(0.7)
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
                        model.address = endpoint;model.code = "";model.page = .home;model.show("请输入这台工作站的新配对码。")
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
                    Label("局域网直连",systemImage:"network").font(.system(size:12,weight:.medium))
                        .foregroundStyle(highlight).padding(.horizontal,11).padding(.vertical,6)
                        .background(highlight.opacity(0.11),in:Capsule())
                }
            }
            Text(subtitle).font(.system(size:14)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
}

private extension View {
    func panel(_ padding:CGFloat=24)->some View {
        self.padding(padding).frame(maxWidth:.infinity,alignment:.leading)
            .background(board,in:RoundedRectangle(cornerRadius:16))
            .overlay(RoundedRectangle(cornerRadius:16).stroke(line,lineWidth:1))
            .shadow(color:.black.opacity(0.025),radius:6,y:3)
    }
    func pane()->some View {
        ScrollView {
            self.frame(maxWidth:642,alignment:.leading).padding(.horizontal,46).padding(.vertical,34)
                .frame(maxWidth:.infinity,alignment:.center)
        }
    }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration:Configuration)->some View {
        configuration.label.foregroundColor(.white).font(.system(size:15,weight:.semibold))
            .frame(maxWidth:.infinity).frame(height:46)
            .background(LinearGradient(colors:[blue,Color(red:0.24,green:0.33,blue:0.88)],startPoint:.leading,endPoint:.trailing),in:RoundedRectangle(cornerRadius:10))
            .contentShape(Rectangle()).opacity(configuration.isPressed ? 0.77 : 1)
    }
}
private struct ConnectionForm: View {
    @ObservedObject var model: Model
    @FocusState private var focus: Int?
    @State private var editingPubKey: String?
    @State private var editingAddress = ""

    var body: some View {
        VStack(alignment:.leading,spacing:20) {
            Heading(title:"连接工作站",subtitle:"已信任的设备可直接免码直连；首次连接新设备只需核验一次控制码。",network:true)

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
                }.panel(20)
            }

            VStack(alignment:.leading,spacing:14) {
                HStack(spacing:9) {
                    Image(systemName:"desktopcomputer").foregroundStyle(highlight).font(.system(size:17,weight:.medium))
                    Text(model.trustStore.devices.isEmpty ? "连接 Windows 主机" : "配对新设备（输入控制码）").font(.system(size:16,weight:.semibold))
                    Spacer()
                    Button {model.pasted();focus = nil} label:{Label("粘贴完整邀请",systemImage:"doc.on.clipboard")}
                        .buttonStyle(.plain).foregroundStyle(highlight)
                }
                Divider()
                input("主机地址","例如 192.168.1.10",binding:$model.address,id:1)
                    .onChange(of:model.address){_,s in model.splitInvite(s)}
                input("配对控制码","输入工作站上的 20 位控制码",binding:$model.code,id:2)
                Toggle("首次核验后双向信任此设备（下次免输控制码）", isOn: $model.requestMutualTrust)
                    .toggleStyle(.checkbox)
                    .font(.system(size:13))
                    .padding(.top, 2)
                Button(action:connect) {
                    HStack{Text("发起连接");Image(systemName:"arrow.right")}
                }.buttonStyle(PrimaryButton()).padding(.top,3)
                HStack(spacing:6) {
                    Image(systemName:model.problem ? "exclamationmark.circle":"lock.shield")
                    Text(model.notification.isEmpty ? "基于设备公钥加密核验；双端确认后永久记住该设备，可随时撤销。" : model.notification)
                        .lineLimit(2)
                }.font(.system(size:12)).foregroundStyle(model.problem ? Color.red:Color.secondary)
                    .frame(maxWidth:.infinity,alignment:.center)
            }.panel()
            VStack(alignment:.leading,spacing:12){
                Text("本次连接设置").font(.system(size:14,weight:.semibold))
                HStack(spacing:18) {
                    shortcut("slider.horizontal.3","画面与声音",model.options.preset.rawValue + " · \(model.options.quality.FPS) fps",.quality)
                    Divider().frame(height:38)
                    shortcut("keyboard","键鼠方案",mappings[model.options.mode],.keys)
                }.panel(17)
            }
        }.pane()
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
                Button("直连") {
                    model.connectTrusted(device)
                }.buttonStyle(.borderedProminent).controlSize(.small)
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
        .padding(.vertical, 6)
    }

    private func connect(){
        focus = nil
        model.start()
        if model.session == nil {focus = model.address.isEmpty ? 1:2}
    }
    private func input(_ label:String,_ hint:String,binding:Binding<String>,id:Int)->some View {
        VStack(alignment:.leading,spacing:7){
            Text(label).font(.system(size:13,weight:.medium))
            HStack(spacing:10) {
                Image(systemName:id==1 ? "network":"key").frame(width:18).foregroundStyle(.secondary)
                TextField(hint,text:binding)
                    .textFieldStyle(.plain).font(.system(size:14,design:.monospaced))
                    .focused($focus,equals:id)
                    .onSubmit {
                        if id==1 && model.code.isEmpty {focus=2} else {connect()}
                    }
                    .autocorrectionDisabled()
                if !binding.wrappedValue.isEmpty{
                    Button {binding.wrappedValue=""} label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }.padding(.horizontal,12).frame(height:44)
                .background(base.opacity(0.55),in:RoundedRectangle(cornerRadius:9))
                .overlay(RoundedRectangle(cornerRadius:9).stroke(focus==id ? blue:line,lineWidth:focus==id ? 1.6:1))
        }
    }
    private func shortcut(_ symbol:String,_ title:String,_ value:String,_ page:Page)->some View{
        Button{model.page=page}label:{
            HStack(spacing:11){
                Image(systemName:symbol).font(.system(size:17)).foregroundStyle(highlight)
                    .frame(width:38,height:38).background(highlight.opacity(0.11),in:RoundedRectangle(cornerRadius:10))
                VStack(alignment:.leading,spacing:3) {
                    Text(title).font(.system(size:12)).foregroundStyle(.secondary)
                    Text(value).font(.system(size:14,weight:.medium))
                }
                Spacer()
                Image(systemName:"chevron.right").foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct PictureSettings: View {
    @Binding var options: Options
    var body: some View {
        VStack(alignment:.leading,spacing:20){
            Heading(title:"画面与声音",subtitle:"设置下次连接的目标值。工作站保持当前桌面布局，按比例缩放传输画面。")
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
                Toggle("接收 Windows 系统声音",isOn:$options.audio).toggleStyle(.switch)
                Text("需要工作站同时允许。不会采集 Mac 麦克风。").foregroundStyle(.secondary)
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
                Text("键位方案").font(.headline)
                Picker("键位方案",selection:$options.mode){
                    ForEach(mappings.indices,id:\.self){i in Text(mappings[i]).tag(i)}
                }.labelsHidden().pickerStyle(.segmented)
                if options.mode == 3{
                    Toggle("Command 映射到 Ctrl，关闭时映射到 Win",isOn:$options.commandCtrl)
                    Toggle("Option 映射到 Ctrl，关闭时映射到 Alt",isOn:$options.optionCtrl)
                } else {
                    Text(options.mode == 1 ? "⌘ → Win      ⌥ → Alt      ⌃ → Ctrl" : "⌘ → Ctrl      ⌥ → Alt      ⌃ → Ctrl")
                        .font(.system(size:15,weight:.medium,design:.rounded))
                    Text(options.mode == 2 ? "Option 配合左、中、右键操作 Maya 视口。没有中键时可尝试 Fn + 左键，具体取决于系统是否转发 Fn。" : "⌘Q、⌘W、⌘H、⌘M 和 ⌘Tab 保留给 Mac。")
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                Divider()
                HStack {
                    Text("相对鼠标灵敏度")
                    Slider(value:$options.sensitivity,in:0.1...3,step:0.1)
                    Text(String(format:"%.1f×",options.sensitivity)).monospacedDigit()
                }
            }.panel()
            VStack(alignment:.leading,spacing:10){
                Label("Control + Option + Return",systemImage:"lock.open").font(.headline)
                Text("启用相对鼠标后，按此组合键释放指针。使用中文输入法时，在会话工具栏开启“文字输入”。").foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.panel()
        }.pane()
    }
}

private struct Instructions: View {
    var body: some View {
        VStack(alignment:.leading,spacing:20){
            Heading(title:"连接指南",subtitle:"首次通过控制码完成双向信任后，后续在首页点击已信任设备即可免码直连。")
            VStack(spacing:19) {
                step(1,"打开工作站端 FrameDesk-Host.exe","启动后自动就绪。首次配对新设备时点击“生成配对控制码”，有效期 5 分钟。")
                step(2,"输入控制码并开启双向信任","在 Mac 粘贴完整邀请或输入地址与 20 位控制码，保持勾选“首次核验后双向信任此设备”。")
                step(3,"在工作站核对确认码并批准","确认两屏字符一致，勾选键鼠、声音及“双向信任此设备”后批准，双端自动记住对方公钥。")
                step(4,"免码直连与默认控鼠","之后打开软件直接点“直连”即可免码进入并立即可控；随时可在两端一键撤销设备信任，Windows 急停键为 Ctrl + Alt + F10。")
            }.panel()
            Text("身份校验基于设备 Ed25519 公钥，不依赖 IP 地址。若工作站更换局域网 IP，在已信任设备旁点“改地址”即可继续免码直连。")
                .font(.system(size:13)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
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
