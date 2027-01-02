import AppKit
import MetalKit
import CoreVideo
import CoreImage
import WebRTC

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

private let nv12MetalSource = """
#include <metal_stdlib>
using namespace metal;

struct QuadVertex {
    float4 pos [[position]];
    float2 uv;
};

struct FrameUniforms {
    float2 uvOffset;
    float2 uvScale;
    float2 texelSize;
    float sharpen;
    float pad;
};

vertex QuadVertex nv12Vertex(uint vid [[vertex_id]], constant FrameUniforms &u [[buffer(0)]]) {
    const float2 corners[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 uvs[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    QuadVertex out;
    out.pos = float4(corners[vid], 0.0, 1.0);
    out.uv = u.uvOffset + uvs[vid] * u.uvScale;
    return out;
}

fragment float4 nv12Fragment(
    QuadVertex in [[stage_in]],
    texture2d<float, access::sample> yTex [[texture(0)]],
    texture2d<float, access::sample> uvTex [[texture(1)]],
    constant FrameUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    if (in.uv.x < 0.0 || in.uv.x > 1.0 || in.uv.y < 0.0 || in.uv.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    float yCenter = yTex.sample(s, in.uv).r;
    // Gentle adaptive luma unsharp mask keeps desktop fonts crisp without halos.
    float ySharp = yCenter;
    if (u.sharpen > 0.001) {
        float yN = yTex.sample(s, in.uv + float2(0.0, -u.texelSize.y)).r;
        float yS = yTex.sample(s, in.uv + float2(0.0,  u.texelSize.y)).r;
        float yW = yTex.sample(s, in.uv + float2(-u.texelSize.x, 0.0)).r;
        float yE = yTex.sample(s, in.uv + float2( u.texelSize.x, 0.0)).r;
        float blur = 0.25 * (yN + yS + yW + yE);
        ySharp = clamp(yCenter + u.sharpen * (yCenter - blur), 0.0, 1.0);
    }
    float2 cbcr = uvTex.sample(s, in.uv).rg;
    // BT.709 video range (16..235 / 16..240) -> full-range RGB
    float y = (ySharp - (16.0 / 255.0)) * (255.0 / 219.0);
    float cb = (cbcr.x - 0.5) * (255.0 / 224.0);
    float cr = (cbcr.y - 0.5) * (255.0 / 224.0);
    float r = clamp(y + 1.5748 * cr, 0.0, 1.0);
    float g = clamp(y - 0.1873 * cb - 0.4681 * cr, 0.0, 1.0);
    float b = clamp(y + 1.8556 * cb, 0.0, 1.0);
    return float4(r, g, b, 1.0);
}
"""

private struct FrameUniforms {
    var uvOffset: SIMD2<Float>
    var uvScale: SIMD2<Float>
    var texelSize: SIMD2<Float>
    var sharpen: Float
    var pad: Float = 0
}

final class VideoPlane: MTKView {
    private let commands: MTLCommandQueue
    private let fallbackContext: CIContext
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private var textureCache: CVMetalTextureCache?
    private var pipeline: MTLRenderPipelineState?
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
        fallbackContext = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
        super.init(frame: CGRect(origin:.zero,size:frameSize), device: gpu)
        isPaused = true
        enableSetNeedsDisplay = true
        framebufferOnly = false
        colorPixelFormat = .bgra8Unorm
        colorspace = space
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        (layer as? CAMetalLayer)?.maximumDrawableCount = 2
        (layer as? CAMetalLayer)?.allowsNextDrawableTimeout = true
        (layer as? CAMetalLayer)?.displaySyncEnabled = false
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, gpu, nil, &textureCache)
        if let lib = try? gpu.makeLibrary(source: nv12MetalSource, options: nil),
           let vf = lib.makeFunction(name: "nv12Vertex"),
           let ff = lib.makeFunction(name: "nv12Fragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? gpu.makeRenderPipelineState(descriptor: desc)
        }
    }
    required init(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func display(_ frame: RTCVideoFrame) {
        latest = frame
        if inFlight < 2 && window != nil && drawableSize.width > 0 && drawableSize.height > 0 {
            draw()
        } else {
            needsDisplay = true
        }
    }

    private func renderNV12ZeroCopy(pixelBuffer: CVPixelBuffer, frameSize: CGSize, drawable: CAMetalDrawable, cmd: MTLCommandBuffer) -> Bool {
        guard let cache = textureCache, let pipeline,
              CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return false }
        let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        guard yW > 0, yH > 0, uvW > 0, uvH > 0 else { return false }

        var yTexRef: CVMetalTexture?
        var uvTexRef: CVMetalTexture?
        let r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, yW, yH, 0, &yTexRef)
        let r2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, uvW, uvH, 1, &uvTexRef)
        guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess,
              let yTex = yTexRef.flatMap({ CVMetalTextureGetTexture($0) }),
              let uvTex = uvTexRef.flatMap({ CVMetalTextureGetTexture($0) }) else { return false }

        let dstW = Double(drawable.texture.width)
        let dstH = Double(drawable.texture.height)
        let srcW = Double(frameSize.width)
        let srcH = Double(frameSize.height)
        let fit = fillMode ? max(dstW / srcW, dstH / srcH) : min(dstW / srcW, dstH / srcH)
        let visW = srcW * fit
        let visH = srcH * fit

        // Compute UV transform matching PointerTransform.position identically!
        // In screen space: u = (x - dstW*0.5) / visW + 0.5 -> at x=0: 0.5 - dstW/(2*visW); span = dstW/visW.
        let uvScaleX = Float(dstW / visW)
        let uvScaleY = Float(dstH / visH)
        let uvOffX = Float(0.5 - 0.5 * (dstW / visW))
        let uvOffY = Float(0.5 - 0.5 * (dstH / visH))
        var uniforms = FrameUniforms(
            uvOffset: SIMD2<Float>(uvOffX, uvOffY),
            uvScale: SIMD2<Float>(uvScaleX, uvScaleY),
            texelSize: SIMD2<Float>(1.0 / Float(yW), 1.0 / Float(yH)),
            sharpen: 0.24
        )

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else { return false }
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        enc.setFragmentTexture(yTex, index: 0)
        enc.setFragmentTexture(uvTex, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        // Keep CVMetalTexture references alive until GPU completes.
        cmd.addCompletedHandler { _ in
            _ = yTexRef
            _ = uvTexRef
        }
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let frame = latest, inFlight < 2, drawableSize.width > 0, drawableSize.height > 0 else { return }
        guard let nv12 = frame.buffer as? RTCCVPixelBuffer else {
            failed?("当前解码器未返回原生像素缓冲区")
            return
        }
        guard let cmd = commands.makeCommandBuffer(), let drawable = currentDrawable else { return }
        let size = CGSize(width: Int(frame.width), height: Int(frame.height))
        let start = CACurrentMediaTime()

        if !renderNV12ZeroCopy(pixelBuffer: nv12.pixelBuffer, frameSize: size, drawable: drawable, cmd: cmd) {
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
            fallbackContext.render(image, to: drawable.texture, commandBuffer:cmd, bounds:target, colorSpace:space)
        }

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
                if self.latest?.timeStamp != self.lastTimestamp {
                    if self.inFlight < 2 && self.window != nil && self.drawableSize.width > 0 && self.drawableSize.height > 0 {
                        self.draw()
                    } else {
                        self.needsDisplay = true
                    }
                }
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
