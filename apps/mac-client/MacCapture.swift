import Foundation
import ScreenCaptureKit
import CoreMedia
import AVFoundation
import WebRTC

/// Captures the Mac's primary display (and optional 48kHz stereo system audio)
/// via ScreenCaptureKit, explicitly excluding local privacy curtain windows,
/// and pushes crisp native NV12 CVPixelBuffers directly into WebRTC VideoToolbox H.264.
final class MacCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let videoSource: RTCVideoSource
    private let dummyCapturer = RTCVideoCapturer()
    private let videoQueue = DispatchQueue(label: "framedesk.mac.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "framedesk.mac.capture.audio", qos: .userInteractive)
    private var stream: SCStream?
    private var currentConfig = SCStreamConfiguration()
    private var quality: Quality
    private var captureAudio: Bool
    private var showsCursor = true
    private var pcmCarry = Data()
    var excludedWindowNumbers: (() -> Set<CGWindowID>)?
    var onAudioPCM: ((Data) -> Void)?
    var onInfo: ((String) -> Void)?
    var onError: ((String) -> Void)?

    init(videoSource: RTCVideoSource, quality: Quality, captureAudio: Bool) {
        self.videoSource = videoSource
        self.quality = quality
        self.captureAudio = captureAudio
        super.init()
    }

    private var stopped = false

    func start(retriesLeft: Int = 2) {
        stopped = false
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self, !self.stopped else { return }
            if let error {
                if retriesLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        self?.start(retriesLeft: retriesLeft - 1)
                    }
                    return
                }
                self.onError?("无法获取 Mac 屏幕（请检查屏幕录制权限）：\(error.localizedDescription)")
                return
            }
            guard let content else {
                self.onError?("未找到可用的 Mac 屏幕内容")
                return
            }
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                self.onError?("未找到可用的 Mac 主屏幕")
                return
            }
            let excluded = self.findExcludedWindows(in: content)
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let cfg = self.makeConfig(display: display, quality: self.quality, showsCursor: self.showsCursor)
            self.currentConfig = cfg
            let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.videoQueue)
                if self.captureAudio {
                    try? stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.audioQueue)
                }
                stream.startCapture { [weak self] err in
                    guard let self, !self.stopped else { return }
                    if let err {
                        if retriesLeft > 0 {
                            self.stream = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                                self?.start(retriesLeft: retriesLeft - 1)
                            }
                            return
                        }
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

    func refreshExclusions() {
        guard let stream else { return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, _ in
            guard let self, let content else { return }
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else { return }
            let excluded = self.findExcludedWindows(in: content)
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            stream.updateContentFilter(filter, completionHandler: nil)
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
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, _ in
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
        stopped = true
        let s = stream
        stream = nil
        s?.stopCapture(completionHandler: nil)
    }

    private func findExcludedWindows(in content: SCShareableContent) -> [SCWindow] {
        let ids = excludedWindowNumbers?() ?? []
        guard !ids.isEmpty else { return [] }
        return content.windows.filter { ids.contains($0.windowID) }
    }

    private func makeConfig(display: SCDisplay, quality: Quality, showsCursor: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        // Use true active pixel dimensions from CGDisplayMode for crisp 1:1 sharpness!
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let srcW = Double(mode?.pixelWidth ?? display.width)
        let srcH = Double(mode?.pixelHeight ?? display.height)
        let scale = min(1.0, min(Double(quality.Width) / max(1, srcW), Double(quality.Height) / max(1, srcH)))
        let w = max(64, Int((srcW * scale).rounded()) & ~1)
        let h = max(64, Int((srcH * scale).rounded()) & ~1)
        cfg.width = w
        cfg.height = h
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, quality.FPS)))
        cfg.queueDepth = 3
        cfg.showsCursor = showsCursor
        if captureAudio {
            cfg.capturesAudio = true
            cfg.sampleRate = 48000
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = true
        }
        return cfg
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        if type == .screen {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let rtcBuffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let timeNs = Int64(CMTimeGetSeconds(pts) * 1_000_000_000)
            let frame = RTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: timeNs)
            videoSource.capturer(dummyCapturer, didCapture: frame)
            return
        }
        if type == .audio, let onAudioPCM {
            emitAudioPCM(from: sampleBuffer, emit: onAudioPCM)
        }
    }

    private func emitAudioPCM(from sampleBuffer: CMSampleBuffer, emit: (Data) -> Void) {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &listSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard listSize > 0 else { return }
        let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawBuf.deallocate() }
        let ablPtr = rawBuf.bindMemory(to: AudioBufferList.self, capacity: 1)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        var interleaved = [Int16](repeating: 0, count: numFrames * 2)
        if isFloat && isNonInterleaved && buffers.count >= 2,
           let lRaw = buffers[0].mData, let rRaw = buffers[1].mData {
            let lPtr = lRaw.assumingMemoryBound(to: Float.self)
            let rPtr = rRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<numFrames {
                let lv = max(-1.0, min(1.0, lPtr[i]))
                let rv = max(-1.0, min(1.0, rPtr[i]))
                interleaved[i * 2] = Int16(lv * 32767.0)
                interleaved[i * 2 + 1] = Int16(rv * 32767.0)
            }
        } else if isFloat && !isNonInterleaved && buffers.count >= 1, let raw = buffers[0].mData {
            let fPtr = raw.assumingMemoryBound(to: Float.self)
            let ch = max(1, Int(asbd.mChannelsPerFrame))
            for i in 0..<numFrames {
                let lv = max(-1.0, min(1.0, fPtr[i * ch]))
                let rv = ch > 1 ? max(-1.0, min(1.0, fPtr[i * ch + 1])) : lv
                interleaved[i * 2] = Int16(lv * 32767.0)
                interleaved[i * 2 + 1] = Int16(rv * 32767.0)
            }
        } else {
            return
        }

        interleaved.withUnsafeBytes { bytes in
            pcmCarry.append(contentsOf: bytes)
        }
        // Emit 20ms packets (960 stereo Int16 frames = 3840 bytes) with "PCM1" header.
        let chunkBytes = 960 * 4
        while pcmCarry.count >= chunkBytes {
            var pkt = Data("PCM1".utf8)
            pkt.append(pcmCarry.prefix(chunkBytes))
            pcmCarry.removeFirst(chunkBytes)
            emit(pkt)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?("Mac 画面采集已中断：\(error.localizedDescription)")
    }
}
