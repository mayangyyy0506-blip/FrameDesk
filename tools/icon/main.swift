import AppKit

let dir = URL(fileURLWithPath:CommandLine.arguments[1])
let set = dir.appendingPathComponent("FrameDesk.iconset")
try FileManager.default.createDirectory(at:set,withIntermediateDirectories:true)
func png(_ pixels:Int, margin:CGFloat)->Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,
        bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,
        colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:rep)
    let n = CGFloat(pixels)
    Brand.mark(n,inset:margin*n).draw(in:NSRect(x:0,y:0,width:n,height:n))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using:.png,properties:[:])!
}
for points in [16,32,128,256,512] {
    for scale in [1,2] {
        let name = "icon_\(points)x\(points)"+(scale==1 ? "":"@2x")+".png"
        try png(points*scale,margin:0.085).write(to:set.appendingPathComponent(name))
    }
}
let sizes = [16,24,32,48,64,128,256]
var ico = Data(), images = Data()
func append(_ n: Int,_ bytes:Int) {
    for shift in 0..<bytes {ico.append(UInt8(truncatingIfNeeded:n >> (shift*8)))}
}
append(0,2); append(1,2); append(sizes.count,2)
for n in sizes {
    let data = png(n,margin:0.02)
    append(n,1); append(n,1); append(0,2); append(1,2); append(32,2)
    append(data.count,4); append(6 + 16*sizes.count + images.count,4)
    images.append(data)
}
ico.append(images)
try ico.write(to:dir.appendingPathComponent("FrameDesk.ico"))
