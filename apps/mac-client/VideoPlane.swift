import AppKit
import MetalKit
import WebRTC
import CoreImage

// WebRTC delivers decoded frames off the UI thread. Keep at most one pending
// frame. A resize or menu interaction must never accumulate an old frame queue.
final class FrameSink: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var pending: RTCVideoFrame?
    let display: (RTCVideoFrame) -> Void
    init(display: @escaping (RTCVideoFrame) -> Void) { self.display = display }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.lock()
        let wake = pending == nil
        pending = frame
        lock.unlock()
        if wake {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let newest = self.pending
                self.pending = nil
                self.lock.unlock()
                if let newest { self.display(newest) }
            }
        }
    }
}

final class VideoPlane: MTKView {
    private let commands: MTLCommandQueue
    private let context: CIContext
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private var latest: RTCVideoFrame?
    private var lastTimestamp: Int32?
    private var inFlight = 0
    var fillMode = false {
        didSet { if oldValue != fillMode { needsDisplay = true } }
    }
    var presented: ((CGSize, Double)->Void)?
    var failed: ((String)->Void)?

    init?(frameSize: CGSize = .zero) {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue() else { return nil }
        commands = queue
        context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
        super.init(frame: CGRect(origin:.zero,size:frameSize), device: gpu)
        isPaused = true
        enableSetNeedsDisplay = true
        framebufferOnly = false
        colorPixelFormat = .bgra8Unorm
        colorspace = space
        (layer as? CAMetalLayer)?.maximumDrawableCount = 3
        (layer as? CAMetalLayer)?.allowsNextDrawableTimeout = true
    }
    required init(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func display(_ frame: RTCVideoFrame) {
        latest = frame
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let frame = latest, inFlight < 2, drawableSize.width > 0, drawableSize.height > 0 else { return }
        guard let nv12 = frame.buffer as? RTCCVPixelBuffer else {
            failed?("当前解码器未返回原生像素缓冲区")
            return
        }
        guard let cmd = commands.makeCommandBuffer(), let drawable = currentDrawable else { return }
        let size = CGSize(width: Int(frame.width), height: Int(frame.height))
        let target = CGRect(x:0,y:0,width:drawable.texture.width,height:drawable.texture.height)
        let src = CIImage(cvPixelBuffer: nv12.pixelBuffer)
        let scale = fillMode ? max(target.width/size.width, target.height/size.height)
                             : min(target.width/size.width, target.height/size.height)
        let rect = CGRect(x:(target.width-size.width*scale)/2, y:(target.height-size.height*scale)/2,
                          width:size.width*scale, height:size.height*scale)
        let fitted = src.transformed(by:CGAffineTransform(a:rect.width/src.extent.width,b:0,c:0,
                                  d:rect.height/src.extent.height,tx:rect.minX,ty:rect.minY))
            .cropped(to: target)
        let image = fitted.composited(over:CIImage(color:.black).cropped(to:target))
        let start = CACurrentMediaTime()
        context.render(image, to: drawable.texture, commandBuffer:cmd, bounds:target, colorSpace:space)
        let fresh = lastTimestamp != frame.timeStamp
        lastTimestamp = frame.timeStamp
        if fresh {
            drawable.addPresentedHandler { [weak self] item in
                let delay = (item.presentedTime-start)*1000
                DispatchQueue.main.async { self?.presented?(size,delay) }
            }
        }
        inFlight += 1
        cmd.addCompletedHandler { [weak self, frame] finished in
            _ = frame.buffer
            DispatchQueue.main.async {
                guard let self else {return}
                self.inFlight -= 1
                if finished.status == .error { self.failed?("Metal 呈现失败") }
                if self.latest?.timeStamp != self.lastTimestamp { self.needsDisplay = true }
            }
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

final class Surface: NSView {
    let input = RemoteInput(frame:.zero)
    let video: VideoPlane
    let sink: FrameSink
    var fillMode: Bool = false {
        didSet {
            video.fillMode = fillMode
            input.fillMode = fillMode
        }
    }
    init?(frameSize: CGSize = .zero) {
        guard let plane = VideoPlane(frameSize:frameSize) else {return nil}
        video = plane
        sink = FrameSink { [weak plane] frame in plane?.display(frame) }
        super.init(frame:.zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        addSubview(plane)
        addSubview(input)
    }
    required init?(coder:NSCoder) {fatalError()}
    override func layout() {
        super.layout()
        video.frame = bounds
        input.frame = bounds
        video.needsDisplay = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return input
    }
}
