import Foundation
import ScreenCaptureKit
import CoreMedia
import AVFoundation
import QuartzCore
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
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastCopyAt: Double = 0
    private var lastFrameAt: Double = 0
    private var startedAt: Double = 0
    private var receivedFrameCount: Int = 0
    private var watchdogFired = false
    private var keepaliveTimer: DispatchSourceTimer?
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
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.startedAt = CACurrentMediaTime()
            self.receivedFrameCount = 0
            self.watchdogFired = false
            self.startKeepaliveTimer()
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self, !self.stopped else { return }
            if let error {
                if retriesLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        self?.start(retriesLeft: retriesLeft - 1)
                    }
                    return
                }
                self.onError?("无法获取 Mac 屏幕（请检查系统设置→屏幕录制权限）：\(error.localizedDescription)")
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

    func pushLatestFrameNow() {
        videoQueue.async { [weak self] in
            guard let self, !self.stopped, let buf = self.lastPixelBuffer else { return }
            self.emitPixelBuffer(buf)
        }
    }

    private func startKeepaliveTimer() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + 0.10, repeating: 0.10)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let now = CACurrentMediaTime()
            if let buf = self.lastPixelBuffer {
                // Ultra-fast static frame ramp during initial 3s so Frame #1 arrives in <100ms,
                // then calm 0.75s cadence to save battery & bandwidth.
                let age = now - self.startedAt
                let interval = age < 3.0 ? 0.10 : (age < 8.0 ? 0.25 : 0.75)
                if now - self.lastFrameAt >= interval {
                    self.emitPixelBuffer(buf)
                }
            } else if !self.watchdogFired && self.startedAt > 0 && (now - self.startedAt) >= 3.5 {
                self.watchdogFired = true
                if !MacPermissions.hasScreenRecording {
                    self.onError?("Mac 尚未获得屏幕录制权限：请打开系统设置→屏幕录制，选中旧「璐线」点「−」删除，再点「+」重新添加本版「璐线」并开启开关。")
                }
            }
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func emitPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        let rtcBuffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let now = CACurrentMediaTime()
        lastFrameAt = now
        let timeNs = Int64(now * 1_000_000_000)
        let frame = RTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: timeNs)
        videoSource.capturer(dummyCapturer, didCapture: frame)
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
        videoQueue.async { [weak self] in
            self?.keepaliveTimer?.cancel()
            self?.keepaliveTimer = nil
            self?.lastPixelBuffer = nil
        }
        let s = stream
        stream = nil
        s?.stopCapture(completionHandler: nil)
    }

    private func findExcludedWindows(in content: SCShareableContent) -> [SCWindow] {
        let ids = excludedWindowNumbers?() ?? []
        let myPID = getpid()
        let saverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
        return content.windows.filter { w in
            if ids.contains(w.windowID) { return true }
            if w.owningApplication?.processID == myPID {
                if w.title == "LuXianPrivacyCurtain" || Int(w.windowLayer) >= saverLayer {
                    return true
                }
            }
            return false
        }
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
        cfg.scalesToFit = true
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
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                  CVPixelBufferGetWidth(pixelBuffer) > 0,
                  CVPixelBufferGetHeight(pixelBuffer) > 0 else { return }
            receivedFrameCount += 1
            // Push live IOSurface directly to VideoToolbox FIRST (0.0ms delay, zero CPU copy on hot path!).
            emitPixelBuffer(pixelBuffer)
            let now = CACurrentMediaTime()
            // Refresh static-screen keepalive snapshot AFTER live encode submission, reusing buffer in-place.
            if lastPixelBuffer == nil || (now - lastCopyAt) >= 0.75 {
                if let copy = Self.copyPixelBuffer(pixelBuffer, reusing: lastPixelBuffer) {
                    lastPixelBuffer = copy
                    lastCopyAt = now
                }
            }
            return
        }
        if type == .audio, let onAudioPCM {
            emitAudioPCM(from: sampleBuffer, emit: onAudioPCM)
        }
    }

    private static func copyPixelBuffer(_ src: CVPixelBuffer, reusing existing: CVPixelBuffer? = nil) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)
        let dst: CVPixelBuffer
        if let existing,
           CVPixelBufferGetWidth(existing) == w,
           CVPixelBufferGetHeight(existing) == h,
           CVPixelBufferGetPixelFormatType(existing) == fmt {
            dst = existing
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var dstOpt: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, attrs as CFDictionary, &dstOpt) == kCVReturnSuccess,
                  let created = dstOpt else { return nil }
            dst = created
        }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        let planes = CVPixelBufferGetPlaneCount(src)
        if planes > 0 {
            for p in 0..<planes {
                guard let sBase = CVPixelBufferGetBaseAddressOfPlane(src, p),
                      let dBase = CVPixelBufferGetBaseAddressOfPlane(dst, p) else { continue }
                let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, p)
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
                let rows = CVPixelBufferGetHeightOfPlane(src, p)
                let copyBytes = min(sStride, dStride)
                for r in 0..<rows {
                    memcpy(dBase.advanced(by: r * dStride), sBase.advanced(by: r * sStride), copyBytes)
                }
            }
        } else if let sBase = CVPixelBufferGetBaseAddress(src),
                  let dBase = CVPixelBufferGetBaseAddress(dst) {
            let sStride = CVPixelBufferGetBytesPerRow(src)
            let dStride = CVPixelBufferGetBytesPerRow(dst)
            let copyBytes = min(sStride, dStride)
            for r in 0..<h {
                memcpy(dBase.advanced(by: r * dStride), sBase.advanced(by: r * sStride), copyBytes)
            }
        }
        return dst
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
