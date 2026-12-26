// One local, synthetic SDR frame per case. No desktop, audio or network access.
import AppKit
import VideoToolbox
import Metal

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
func check(_ status: OSStatus, _ stage: String) throws {
    if status != 0 { throw Failure("\(stage) returned \(status)") }
}
let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
let attrs = [kCVPixelBufferPixelFormatTypeKey: nv12,
             kCVPixelBufferMetalCompatibilityKey: true,
             kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary

func sample(_ width: Int, _ height: Int, _ codec: CMVideoCodecType) throws -> CMSampleBuffer {
    var buffer: CVPixelBuffer?
    try check(CVPixelBufferCreate(nil, width, height, nv12, attrs, &buffer), "source")
    guard let buffer else { throw Failure("no buffer") }
    try check(CVPixelBufferLockBaseAddress(buffer, []), "source lock")
    for plane in 0...1 {
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
        for y in 0..<rows {
            memset(base + y * stride, plane == 1 ? 128 : (y < rows / 2 ? 64 : 192), width)
        }
    }
    try check(CVPixelBufferUnlockBaseAddress(buffer, []), "unlock")
    var session: VTCompressionSession?
    try check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
        codecType: codec, encoderSpecification: nil, imageBufferAttributes: nil,
        compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
        compressionSessionOut: &session), "make test encoder")
    guard let session else { throw Failure("no encoder") }
    defer { VTCompressionSessionInvalidate(session) }
    var result: CMSampleBuffer?
    var status: OSStatus = -1
    try check(VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: .zero,
        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { code, _, frame in
            status = code
            result = frame
        }, "encode")
    try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), "flush")
    try check(status, "encoder callback")
    guard let result else { throw Failure("no test frame") }
    return result
}

func decode(_ encoded: CMSampleBuffer) throws -> CVPixelBuffer {
    var session: VTDecompressionSession?
    let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
    guard let desc = encoded.formatDescription else { throw Failure("no format") }
    try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: desc,
        decoderSpecification: spec, imageBufferAttributes: attrs, outputCallback: nil,
        decompressionSessionOut: &session), "open hardware decoder")
    guard let session else { throw Failure("no decoder") }
    defer { VTDecompressionSessionInvalidate(session) }
    var pixel: CVPixelBuffer?
    var status: OSStatus = -1
    try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: encoded, flags: [],
        infoFlagsOut: nil) { code, _, frame, _, _ in
            status = code
            pixel = frame
        }, "decode")
    try check(VTDecompressionSessionFinishDelayedFrames(session), "finish")
    try check(VTDecompressionSessionWaitForAsynchronousFrames(session), "wait")
    try check(status, "decoder callback")
    // The C API returns a retained CF object via void **.
    var value: Unmanaged<CFTypeRef>?
    try check(VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
        allocator: nil, valueOut: &value), "hardware status")
    guard (value?.takeRetainedValue() as? Bool) == true, let pixel, CVPixelBufferGetPixelFormatType(pixel) == nv12 else {
        throw Failure("hardware decode or NV12 not confirmed")
    }
    return pixel
}

// Read back just two luma samples and one chroma pair through Metal for verification.
func verify(_ pixel: CVPixelBuffer, _ device: MTLDevice) throws -> [UInt8] {
    var cache: CVMetalTextureCache?
    try check(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache), "cache")
    guard let cache, let commands = device.makeCommandQueue()?.makeCommandBuffer(),
          let blit = commands.makeBlitCommandEncoder(),
          let readback = device.makeBuffer(length: 768, options: .storageModeShared) else {
        throw Failure("Metal setup")
    }
    var refs = [CVMetalTexture]()
    for p in 0...1 {
        let w = CVPixelBufferGetWidthOfPlane(pixel, p), h = CVPixelBufferGetHeightOfPlane(pixel, p)
        var ref: CVMetalTexture?
        try check(CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixel, nil,
            p == 0 ? .r8Unorm : .rg8Unorm, w, h, p, &ref), "texture")
        guard let ref, let texture = CVMetalTextureGetTexture(ref) else { throw Failure("no texture") }
        refs.append(ref)
        for i in (p == 0 ? [0, 1] : [2]) {
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: w/2, y: i == 1 ? 3*h/4 : h/4, z: 0),
                sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: readback,
                destinationOffset: i*256, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        }
    }
    blit.endEncoding()
    withExtendedLifetime(refs) { commands.commit(); commands.waitUntilCompleted() }
    guard commands.status == .completed else { throw Failure("blit failed") }
    let bytes = [0,256,512,513].map { readback.contents().load(fromByteOffset: $0, as: UInt8.self) }
    guard zip(bytes, [64,192,128,128]).allSatisfy({ abs(Int($0.0)-$0.1) <= 4 }) else {
        throw Failure("bad Y/Y/Cb/Cr \(bytes)")
    }
    return bytes
}

guard let device = MTLCreateSystemDefaultDevice() else { print("Metal unavailable"); exit(1) }
print("GPU", device.name)
for screen in NSScreen.screens {
    print("screen points=\(screen.frame.size) scale=\(screen.backingScaleFactor) maxFPS=\(screen.maximumFramesPerSecond)")
}
if let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()) {
    print("main mode pixels=\(mode.pixelWidth)x\(mode.pixelHeight) Hz=\(mode.refreshRate)")
}
var failed = false
for (name, codec) in [("H.264", kCMVideoCodecType_H264), ("HEVC", kCMVideoCodecType_HEVC), ("AV1", kCMVideoCodecType_AV1)] {
    print(name, "hardware API=\(VTIsHardwareDecodeSupported(codec))")
    if codec == kCMVideoCodecType_AV1 { continue }
    for (w,h) in [(1920,1080), (3840,2160)] {
        do {
            let image = try decode(sample(w, h, codec))
            guard CVPixelBufferGetWidth(image) == w, CVPixelBufferGetHeight(image) == h else {
                throw Failure("size mismatch")
            }
            let bytes = try verify(image, device)
            print("PASS \(name) \(w)x\(h) single frame HW NV12 Metal Y/Y/Cb/Cr=\(bytes)")
        } catch {
            failed = true
            print("FAIL \(name) \(w)x\(h) \(error)")
        }
    }
}
exit(failed ? 1 : 0)
