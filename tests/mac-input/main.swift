import AppKit

let code = "A0123 b4567 C89ab dEF01"
let addr = try Invitation(address:"192.168.50.2", code:code)
precondition(addr.port==47988 && addr.pin=="a0123b4567c89abdef01")
let long = try Invitation(address:"172.16.0.4:50000#"+String(repeating:"f",count:64), code:"")
precondition(long.endpoint=="172.16.0.4:50000")
for value in ["127.0.0.1","0.0.0.0","172.15.0.1","172.32.0.1","10.0.0.1:0","10.01.0.1","192.168.0.1:99999","192.168.0.1/path","10.1.1.1#bad","10.0.1.1:443","host.local"] {
    precondition((try? Invitation(address:value,code:code)) == nil, value)
}
precondition(!Quality(Width:Int.max,Height:Int.max).valid)
precondition(Quality(Width:3840,Height:2160,FPS:144,Kbps:56000).valid)

var keys = RemoteKeys()
func modifiers(_ flags:NSEvent.ModifierFlags) -> [[String:Any]] {
    keys.update(flags,commandAsControl:true,optionAsControl:false)
}
precondition(modifiers([.control,.command]).count==1)
precondition(modifiers(.command).isEmpty)
precondition(modifiers([]).first?["down"] as? Bool == false)
precondition(modifiers(.option).first?["scan"] as? Int == 56)
precondition(keys.button(0,down:true,middle:true).first?["button"] as? Int == 2)
precondition(keys.button(2,down:true,middle:false).isEmpty)
precondition(keys.button(0,down:false,middle:false).isEmpty)
precondition(keys.button(2,down:false,middle:false).first?["down"] as? Bool == false && !keys.dragging)
// Verify self-healing on stale button down and reconcileButtons drift recovery
precondition(keys.button(0,down:true,middle:false).count == 1 && keys.dragging)
let healed = keys.button(0,down:true,middle:false)
precondition(healed.count == 2 && healed[0]["down"] as? Bool == false && healed[1]["down"] as? Bool == true)
let drift = keys.reconcileButtons(pressedMask: 0)
precondition(drift.count == 1 && drift[0]["down"] as? Bool == false && !keys.dragging)
for (key,scan) in [(13,17),(14,18),(15,19),(49,57),(83,79),(117,83)] {
    precondition(keys.key(UInt16(key),down:true)?["scan"] as? Int == scan)
    precondition(keys.key(UInt16(key),down:false)?["down"] as? Bool == false)
    precondition(keys.key(UInt16(key),down:true,repeated:true)==nil)
}
let text = String(repeating:"中",count:511)+"🎬动画"
let parts = RemoteInput.chunks(text+"\u{0}")
precondition(parts.count==2 && parts.joined()==text && parts[0].utf16.count==511)

func map(_ x:CGFloat, _ y:CGFloat, _ drag:Bool = false)->CGPoint? {
    PointerTransform.position(CGPoint(x:x,y:y),canvas:CGRect(x:12,y:10,width:2000,height:1400),
                              frame:CGSize(width:3840,height:2160),dragging:drag)
}
precondition(map(1012,710)==CGPoint(x:0.5,y:0.5))
precondition(map(20,13)==nil && map(0,0,true)==CGPoint.zero)
precondition(map(2500,2000,true)==CGPoint(x:1,y:1))
var mouse = PointerAccumulator()
mouse.add(0.6,-0.7)
precondition(!mouse.hasPending && mouse.take("relative")==nil)
mouse.add(0.5,-0.5)
precondition(mouse.hasPending)
let movement = mouse.take("relative")
precondition(movement?["dx"] as? Int == 1 && movement?["dy"] as? Int == -1)

// Verify linear trackpad wheel de-acceleration & MacInputInjector sub-pixel wheel accumulation.
precondition(abs(RemoteInput.preciseWheelDelta(2.0) - 4.7) < 1e-6)
precondition(abs(RemoteInput.preciseWheelDelta(-6.0) - (-14.1)) < 1e-6)
let fastWheel = RemoteInput.preciseWheelDelta(30.0)
precondition(fastWheel > 14.1 && fastWheel < 55.0, "trackpad high-speed spike must be de-accelerated")
// Verify Mac WeChat voice IME streaming diff (never leaks raw ASCII pinyin, corrects mid-sentence edits cleanly).
precondition(RemoteInput.voiceIMEPacketDiff(previous: "", next: "jintian", isFinal: false) == nil)
let vd1 = RemoteInput.voiceIMEPacketDiff(previous: "", next: "今天", isFinal: false)!
precondition(vd1.backspaces == 0 && vd1.delta == "今天")
let vd2 = RemoteInput.voiceIMEPacketDiff(previous: "今天", next: "今天天气", isFinal: false)!
precondition(vd2.backspaces == 0 && vd2.delta == "天气")
let vd3 = RemoteInput.voiceIMEPacketDiff(previous: "今天天汽", next: "今天天气真好", isFinal: true)!
precondition(vd3.backspaces == 1 && vd3.delta == "气真好")
var remX = 0.0, remY = 0.0
// Slow 1-unit & 2-unit deltas must accumulate across events instead of truncating to 0!
let s1 = MacInputInjector.consumeWheelPixels(dx: 0, dy: 1, remX: &remX, remY: &remY)
let s2 = MacInputInjector.consumeWheelPixels(dx: 0, dy: 1, remX: &remX, remY: &remY)
precondition(s1.py == 0 && s2.py == 1, "sub-pixel wheel remainder failed to accumulate")
let s3 = MacInputInjector.consumeWheelPixels(dx: -3, dy: -3, remX: &remX, remY: &remY)
precondition(s3.px == 2 && (s3.py == -1 || s3.py == -2))

// Verify flipped NSView window-to-remote coordinate orientation on macOS (prevents convertToBacking Y inversion).
let _ = NSApplication.shared
let testWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
let inputView = RemoteInput(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
inputView.fillMode = false
inputView.videoSize = CGSize(width: 1920, height: 1080) // fitted height = 450, vertical margins = 75..525
testWin.contentView?.addSubview(inputView)
// AppKit window coordinates have bottom-left origin: y=525 is top of fitted video, y=75 is bottom of fitted video.
let topLeft = inputView.mapPoint(windowPoint: CGPoint(x: 0, y: 525), dragging: false)!
let topRight = inputView.mapPoint(windowPoint: CGPoint(x: 800, y: 525), dragging: false)!
let botLeft = inputView.mapPoint(windowPoint: CGPoint(x: 0, y: 75), dragging: false)!
let botRight = inputView.mapPoint(windowPoint: CGPoint(x: 800, y: 75), dragging: false)!
let upperMid = inputView.mapPoint(windowPoint: CGPoint(x: 400, y: 400), dragging: false)!
let lowerMid = inputView.mapPoint(windowPoint: CGPoint(x: 400, y: 200), dragging: false)!
precondition(abs(topLeft.x - 0) < 1e-6 && abs(topLeft.y - 0) < 1e-6)
precondition(abs(topRight.x - 1) < 1e-6 && abs(topRight.y - 0) < 1e-6)
precondition(abs(botLeft.x - 0) < 1e-6 && abs(botLeft.y - 1) < 1e-6)
precondition(abs(botRight.x - 1) < 1e-6 && abs(botRight.y - 1) < 1e-6)
precondition(upperMid.y < lowerMid.y, "moving up must decrease normalized Y")
precondition(topLeft.x < topRight.x, "moving right must increase normalized X")
// Verify zero-black-bar fillMode mapping (16:9 video filling 4:3 canvas 800x600)
inputView.fillMode = true
let fillTop = inputView.mapPoint(windowPoint: CGPoint(x: 400, y: 600), dragging: false)!
let fillBot = inputView.mapPoint(windowPoint: CGPoint(x: 400, y: 0), dragging: false)!
precondition(abs(fillTop.x - 0.5) < 1e-6 && abs(fillTop.y - 0) < 1e-6)
precondition(abs(fillBot.x - 0.5) < 1e-6 && abs(fillBot.y - 1) < 1e-6)
precondition(inputView.wantsLayer && inputView.acceptsFirstMouse(for: nil) == false)
inputView.enabled = true
precondition(inputView.acceptsFirstMouse(for: nil) == true)

// Verify persistent Ed25519 identity and TrustStore lifecycle.
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("framedesk-trust-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }
let store1 = TrustStore(directory: tmpDir)
precondition(store1.publicKeyHex.count == 64 && store1.deviceID.count == 19)
let fakePeerPub = String(repeating: "1a", count: 32)
store1.trust(pubKey: fakePeerPub, name: "Workstation", endpoint: "192.168.1.10", mutual: true)
let store2 = TrustStore(directory: tmpDir)
precondition(store2.publicKeyHex == store1.publicKeyHex && store2.devices.count == 1)
precondition(store2.devices[0].name == "Workstation" && store2.devices[0].mutual)
store2.updateEndpoint(pubKey: fakePeerPub, endpoint: "192.168.1.44")
precondition(TrustStore(directory: tmpDir).devices[0].endpoint == "192.168.1.44")
store2.revoke(pubKey: fakePeerPub)
precondition(TrustStore(directory: tmpDir).devices.isEmpty)
let sig = store1.signClientPair(nonce: String(repeating: "ab", count: 32), certHash: String(repeating: "cd", count: 32), sdpFingerprint: String(repeating: "EF", count: 32))
precondition(sig.count == 128)
print("PASS · LAN invitation, trust store, keyboard, 3D mouse, IME and Retina coordinates")
