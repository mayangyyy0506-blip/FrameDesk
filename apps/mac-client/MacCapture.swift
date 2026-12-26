import Foundation
import ScreenCaptureKit
import CoreMedia
import WebRTC

/// Captures the Mac's primary display via ScreenCaptureKit and pushes native
/// NV12 CVPixelBuffers directly into WebRTC's VideoToolbox H.264 encoder pipeline.
final class MacCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let videoSource: RTCVideoSource
    private let queue = DispatchQueue(label: "framedesk.mac.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var currentConfig = SCStreamConfiguration()
    private var quality: Quality
    private var showsCursor = true
    var onInfo: ((String) -> Void)?
    var onError: ((String) -> Void)?

    init(videoSource: RTCVideoSource, quality: Quality) {
        self.videoSource = videoSource
        self.quality = quality
        super.init()
    }

    func start() {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self else { return }
            if let error {
                self.onError?("无法获取 Mac 屏幕（请检查屏幕录制权限）：\(error.localizedDescription)")
                return
            }
            let mainID = CGMainDisplayID()
            guard let display = content?.displays.first(where: { $0.displayID == mainID }) ?? content?.displays.first else {
                self.onError?("未找到可用的 Mac 主屏幕")
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = self.makeConfig(display: display, quality: self.quality, showsCursor: self.showsCursor)
            self.currentConfig = cfg
            let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                stream.startCapture { [weak self] err in
                    guard let self else { return }
                    if let err {
                        self.onError?("启动 Mac 屏幕采集失败：\(err.localizedDescription)")
                    } else {
                        self.onInfo?("\(cfg.width)x\(cfg.height) / \(self.quality.FPS) fps / ScreenCaptureKit / H.264 VideoToolbox")
                    }
                }
                self.stream = stream
            } catch {
                self.onError?("配置 Mac 屏幕采集失败：\(error.localizedDescription)")
            }
        }
    }

    func setShowCursor(_ show: Bool) {
        guard showsCursor != show else { return }
        showsCursor = show
        currentConfig.showsCursor = show
        stream?.updateConfiguration(currentConfig, completionHandler: nil)
    }

    func updateQuality(_ next: Quality, completion: @escaping (Bool) -> Void) {
        quality = next
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, _ in
            guard let self, let stream = self.stream else { completion(false); return }
            let mainID = CGMainDisplayID()
            guard let display = content?.displays.first(where: { $0.displayID == mainID }) ?? content?.displays.first else {
                completion(false); return
            }
            let cfg = self.makeConfig(display: display, quality: next, showsCursor: self.showsCursor)
            stream.updateConfiguration(cfg) { [weak self] err in
                guard let self else { return }
                if err == nil {
                    self.currentConfig = cfg
                    self.onInfo?("\(cfg.width)x\(cfg.height) / \(next.FPS) fps / ScreenCaptureKit / H.264 VideoToolbox")
                    completion(true)
                } else {
                    completion(false)
                }
            }
        }
    }

    func stop() {
        let s = stream
        stream = nil
        s?.stopCapture(completionHandler: nil)
    }

    private func makeConfig(display: SCDisplay, quality: Quality, showsCursor: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        let srcW = Double(display.width) * 2.0 // Retina backing scale approximation capped by quality
        let srcH = Double(display.height) * 2.0
        let scale = min(1.0, min(Double(quality.Width) / srcW, Double(quality.Height) / srcH))
        let w = max(64, Int((srcW * scale).rounded()) & ~1)
        let h = max(64, Int((srcH * scale).rounded()) & ~1)
        cfg.width = w
        cfg.height = h
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, quality.FPS)))
        cfg.queueDepth = 3
        cfg.showsCursor = showsCursor
        return cfg
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let rtcBuffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timeNs = Int64(CMTimeGetSeconds(pts) * 1_000_000_000)
        let frame = RTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: timeNs)
        videoSource.capturer(RTCVideoCapturer(), didCapture: frame)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?("Mac 画面采集已中断：\(error.localizedDescription)")
    }
}
