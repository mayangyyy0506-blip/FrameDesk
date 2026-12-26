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
if CommandLine.arguments.count>2 {
    try fixture(640,360,"test.h264")
    try fixture(960,540,"second.h264")
    exit(0)
}
let app = NSApplication.shared
let mode = ProcessInfo.processInfo.environment["FRAMEDESK_MODE"] ?? "live"
let raw = try String(contentsOf:folder.appendingPathComponent("invite"),encoding:.utf8)
let verified = try Invitation(address:raw,code:"")
let wrong = String(repeating:verified.pin.first == "a" ? "b":"a",count:20)
let invite = try Invitation(address:verified.endpoint,code:mode == "wrong" ? wrong : String(verified.pin.prefix(20)))
let _ = RTCInitializeSSL()
let connection = Session(invite:invite,quality:Quality(),audio:true)!
let window = DeskWindow(contentRect:NSRect(x:0,y:0,width:960,height:680),styleMask:[.titled,.fullSizeContentView],backing:.buffered,defer:false)
window.title = "FrameDesk · 本机视频链路测试"
let model = Model()
model.session = connection
let root = NSHostingView(rootView:DeskRoot(model:model))
root.sizingOptions = []
window.contentView = root
window.setContentSize(NSSize(width:960,height:680))
window.center()
window.orderFrontRegardless()
var success = false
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
        connection.setControl(true)
        connection.send(RemoteKeys.packet(17,true))
        if mode == "timeout" {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.75){
                // Block the test viewer's event loop to simulate missing heartbeats.
                Thread.sleep(forTimeInterval:2.2)
                success = true
            }
            return
        }
        connection.send(RemoteKeys.packet(17,false))
        connection.send(["type":"release"])
        if mode == "switch" {
            let new = Preset.fast.quality
            connection.adjust(new)
            guard !connection.controlling && connection.switching else { exit(15) }
            DispatchQueue.main.asyncAfter(deadline:.now()+1.7){
                guard !connection.switching,connection.quality==new,connection.size==CGSize(width:960,height:540) else { exit(16) }
                print("Frame size",connection.size)
                connection.adjust(Preset.design.quality)
                DispatchQueue.main.asyncAfter(deadline:.now()+1.7){
                    success = !connection.switching && connection.quality==new && !connection.qualityNote.isEmpty && !connection.controlling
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
