import AppKit
import SwiftUI
import WebRTC
import VideoToolbox

let folder = URL(fileURLWithPath:CommandLine.arguments[1])
func fixture(_ width:Int,_ height:Int,_ name:String) throws {
    let frame = try sample(width,height,kCMVideoCodecType_H264)
    let f = frame.formatDescription!
    var data = Data()
    var prefix: Int32 = 0
    for id in 0..<2 {
        var ptr: UnsafePointer<UInt8>?
        var count = 0
        try check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex:id,
            parameterSetPointerOut:&ptr,parameterSetSizeOut:&count,parameterSetCountOut:nil,nalUnitHeaderLengthOut:&prefix),"read parameter")
        data.append(contentsOf:[0,0,0,1])
        data.append(ptr!,count:count)
    }
    let block = frame.dataBuffer!
    let length = CMBlockBufferGetDataLength(block)
    var payload = [UInt8](repeating:0,count:length)
    try check(CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:length,destination:&payload),"read data")
    var i = 0
    while i < length {
        var n = 0
        for _ in 0..<prefix { n = n*256 + Int(payload[i]); i+=1 }
        data.append(contentsOf:[0,0,0,1])
        data.append(contentsOf:payload[i..<i+n])
        i += n
    }
    try data.write(to:folder.appendingPathComponent(name))
    print("Fixture",data.count)
}
// Simulate a busy main queue. Every barrier must retain the last position
// before it, including across a channel change and a subsequent drag.
func testTouchInputQueue() {
    let queue = DispatchQueue(label: "test.touch")
    let inputs = TouchInputQueue(queue: queue)
    let a = NSObject(), b = NSObject()
    var delivered = [Int]()
    func send(_ id: Int, _ type: String, _ channel: NSObject, touch: Bool = true) {
        inputs.submit(["type": type, "touch": touch, "id": id], from: ObjectIdentifier(channel)) {
            delivered.append($0["id"] as! Int)
        }
    }
    queue.suspend()
    send(0, "button", a)
    for id in 1...1000 { send(id, "move", a) }
    send(1001, "button", a)
    send(1002, "move", a)
    send(1003, "move", b)
    send(1004, "relative", b)
    send(1005, "relative", b)
    send(1006, "move", b, touch: false)
    send(1007, "move", b, touch: false)
    send(1008, "release", b)
    queue.resume()
    queue.sync { precondition(delivered == [0, 1000, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008]) }
    send(1009, "move", b)
    queue.sync { precondition(delivered.last == 1009) }
    print("PASS · touch motion backlog and control ordering")
}

if CommandLine.arguments.count>2 && CommandLine.arguments[2] == "prepare" {
    testTouchInputQueue()
    try fixture(640,360,"test.h264")
    try fixture(960,540,"second.h264")
    exit(0)
}
if CommandLine.arguments.count>2 && CommandLine.arguments[2] == "machost" {
    let _ = NSApplication.shared
    let _ = RTCInitializeSSL()
    let store = TrustStore(directory: folder.appendingPathComponent("machost-state", isDirectory: true))
    let host = MacHost(store: store)
    host.headlessTestMode = true
    var inputs = 0
    host.onTestInput = { msg in
        if msg["type"] as? String == "button" { inputs += 1 }
    }
    host.onReadyPort = { _ in
        host.openInvite()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            try! host.inviteString.write(to: folder.appendingPathComponent("mac-invite"), atomically: true, encoding: .utf8)
        }
    }
    var approvedCount = 0
    Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
        if let pending = host.pendingApproval {
            if let digits = try? String(contentsOf: folder.appendingPathComponent("win-digits"), encoding: .utf8),
               digits == pending.digits {
                approvedCount += 1
                pending.resolve(true, false, pending.requestTrust, true)
            }
        }
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent("win2mac-done").path) {
            print("MacHost test finished: approved=\(approvedCount) inputs=\(inputs) trusted=\(store.devices.count)")
            host.stopListening()
            exit((approvedCount == 1 && inputs >= 4 && store.devices.count == 1) ? 0 : 31)
        }
    }
    host.startListening(ip: "127.0.0.1", port: 0)
    DispatchQueue.main.asyncAfter(deadline: .now() + 25) { print("machost timeout"); exit(32) }
    NSApplication.shared.run()
}
let app = NSApplication.shared
let mode = ProcessInfo.processInfo.environment["FRAMEDESK_MODE"] ?? "live"
let raw = try String(contentsOf:folder.appendingPathComponent("invite"),encoding:.utf8)
let verified = try Invitation(address:raw,code:"")
let wrong = String(repeating:verified.pin.first == "a" ? "b":"a",count:20)
let invite = try Invitation(address:verified.endpoint,code:mode == "wrong" ? wrong : String(verified.pin.prefix(20)))
let _ = RTCInitializeSSL()
let store = TrustStore(directory: folder.appendingPathComponent("mac-state", isDirectory: true))
let window = DeskWindow(contentRect:NSRect(x:0,y:0,width:960,height:680),styleMask:[.titled,.fullSizeContentView],backing:.buffered,defer:false)
window.title = "FrameDesk · 本机视频链路测试"
let model = Model(trustStore: store, startHost: false)
let root = NSHostingView(rootView:DeskRoot(model:model))
root.sizingOptions = []
window.contentView = root
window.setContentSize(NSSize(width:960,height:680))
window.center()
window.orderFrontRegardless()
var success = false

func runTrustFlow() {
    // Phase 1: First-time pairing with code + mutual trust enabled.
    let s1 = Session(target: .invite(invite, requestTrust: true), store: store, quality: Quality(), audio: true)!
    model.session = s1
    s1.onStage = { stage in
        print("trust-1", stage)
        switch stage {
        case .approving:
            try! s1.digits.write(to: folder.appendingPathComponent("digits"), atomically: true, encoding: .utf8)
        case .live:
            guard s1.canControl, s1.controlling, store.devices.count == 1, store.devices[0].mutual else { exit(21) }
            s1.send(RemoteKeys.packet(17, true))
            s1.send(RemoteKeys.packet(17, false))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { s1.finish() }
        case .ended:
            // Phase 2: Reconnect WITHOUT pairing code using saved TrustedDevice!
            let reloaded = TrustStore(directory: folder.appendingPathComponent("mac-state", isDirectory: true))
            guard let saved = reloaded.devices.first else { exit(22) }
            let ep = try! EndpointAddress(saved.endpoint)
            let s2 = Session(target: .trusted(saved, ep), store: reloaded, quality: Quality(), audio: true)!
            var s2Live = false
            model.session = s2
            s2.onStage = { stage2 in
                print("trust-2", stage2)
                switch stage2 {
                case .live:
                    s2Live = true
                    guard s2.canControl, s2.controlling else { exit(23) }
                    s2.send(RemoteKeys.packet(17, true))
                    s2.send(RemoteKeys.packet(17, false))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { s2.finish() }
                case .ended:
                    guard s2Live else { exit(26) }
                    // Phase 3: Wait for host to revoke trust, then verify reconnect is rejected with PairError.untrusted!
                    func waitRevoked(_ tries: Int) {
                        if FileManager.default.fileExists(atPath: folder.appendingPathComponent("revoked").path) {
                            let s3 = Session(target: .trusted(saved, ep), store: reloaded, quality: Quality(), audio: true)!
                            model.session = s3
                            s3.onStage = { stage3 in
                                print("trust-3", stage3)
                                if stage3 == .ended {
                                    print("trust-3 ended:", s3.reason)
                                    success = (s3.reason == PairError.untrusted.rawValue)
                                    try! Data().write(to: folder.appendingPathComponent("ended"))
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { exit(success ? 0 : 25) }
                                }
                            }
                            s3.start()
                        } else if tries > 0 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { waitRevoked(tries - 1) }
                        } else {
                            exit(24)
                        }
                    }
                    waitRevoked(100)
                default: break
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { s2.start() }
        default: break
        }
    }
    s1.start()
}

if mode == "trust" {
    DispatchQueue.main.async { runTrustFlow() }
    DispatchQueue.main.asyncAfter(deadline:.now()+26){print("timeout");exit(9)}
    app.run()
}

let connection = Session(target:.invite(invite, requestTrust: false),store:store,quality:Quality(),audio:true)!
model.session = connection
connection.onStage = { stage in
    print(stage)
    switch stage {
    case .approving:
        try! connection.digits.write(to:folder.appendingPathComponent("digits"),atomically:true,encoding:.utf8)
    case .live:
        guard connection.size==CGSize(width:640,height:360),
              connection.surface.bounds.width >= 900,connection.surface.bounds.height >= 550 else {exit(11)}
        if mode == "watch" {
            guard !connection.canControl,!connection.canHear else {exit(12)}
            connection.setControl(true)
            guard !connection.controlling,!connection.surface.input.enabled else {exit(13)}
            DispatchQueue.main.asyncAfter(deadline:.now()+1.2){success = true;connection.finish()}
            return
        }
        guard connection.canControl,connection.canHear else {exit(14)}
        guard connection.controlling,connection.surface.input.enabled else {exit(17)}
        connection.send(RemoteKeys.packet(17,true))
        if mode == "timeout" {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.75){
                // Pause the background heartbeat timer to simulate true network loss.
                connection.suppressHeartbeatForTest = true
                success = true
            }
            return
        }
        connection.send(RemoteKeys.packet(17,false))
        connection.send(["type":"release"])
        if mode == "switch" {
            let new = Preset.fast.quality
            connection.adjust(new)
            // Control MUST remain active across quality/resolution changes!
            guard connection.controlling && connection.switching else { exit(15) }
            DispatchQueue.main.asyncAfter(deadline:.now()+1.7){
                guard !connection.switching,connection.quality==new,connection.size==CGSize(width:960,height:540),connection.controlling else { exit(16) }
                print("Frame size",connection.size)
                connection.adjust(Preset.design.quality)
                DispatchQueue.main.asyncAfter(deadline:.now()+1.7){
                    success = !connection.switching && connection.quality==new && !connection.qualityNote.isEmpty && connection.controlling
                    print("Rollback",connection.qualityNote)
                    connection.finish()
                }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+3.25){
            let m = connection.metrics
            print("Stats",m.receive,m.decoded,m.shown,m.bitrate,m.echo,connection.mediaInfo,"Opus packets received",m.audioPackets)
            success = (Double(m.shown) ?? 0)>0 && (Double(m.decoded) ?? 0)>0 && m.echo != "—" && m.audioPackets > 0
            connection.finish()
        }
    case .ended:
        print("Ended",connection.reason)
        if mode == "wrong" {success = connection.reason == PairError.mismatch.rawValue}
        if mode == "deny" {success = connection.reason == PairError.denied.rawValue}
        if mode == "timeout" {success = success && !connection.reason.isEmpty}
        try! Data().write(to:folder.appendingPathComponent("ended"))
        DispatchQueue.main.asyncAfter(deadline:.now()+0.25){exit(success ? 0:10)}
    default:break
    }
}
DispatchQueue.main.async {connection.start()}
DispatchQueue.main.asyncAfter(deadline:.now()+26){print("timeout");exit(9)}
app.run()
