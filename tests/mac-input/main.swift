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
precondition(keys.button(0,down:true,middle:true)?["button"] as? Int == 2)
precondition(keys.button(2,down:true,middle:false)==nil)
precondition(keys.button(0,down:false,middle:false)==nil)
precondition(keys.button(2,down:false,middle:false)?["down"] as? Bool == false && !keys.dragging)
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
precondition(mouse.take("relative")==nil)
mouse.add(0.5,-0.5)
let movement = mouse.take("relative")
precondition(movement?["dx"] as? Int == 1 && movement?["dy"] as? Int == -1)
print("PASS · LAN invitation, keyboard, 3D mouse, IME and Retina coordinates")
