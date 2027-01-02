import AppKit
import Combine
import WebRTC

enum Stage { case preparing, approving, connecting, live, ended }

struct Measurements {
    var rtt = "—", echo = "—", bitrate = "—", receive = "—", decoded = "—", shown = "—"
    var lost = "—", jitter = "—", decoding = "—", presenting = "—", dropped = "—"
    var audioPackets = 0
}

private struct Counts {
    let time = CACurrentMediaTime()
    var bytes = 0.0, receive = 0.0, decoded = 0.0, decoding = 0.0
    var shown = 0.0, presenting = 0.0
}

// Own one invitation, one WebRTC peer and one visible renderer. All mutable
// session state is accessed on the main thread, including the pairing delegate.
final class Session: NSObject, ObservableObject {
    @Published private(set) var stage = Stage.preparing
    @Published private(set) var digits = ""
    @Published private(set) var mediaInfo = ""
    @Published private(set) var audioNote = ""
    @Published private(set) var canControl = false
    @Published private(set) var canHear = false
    @Published private(set) var controlling = false
    @Published private(set) var locked = false
    @Published private(set) var metrics = Measurements()
    @Published private(set) var size = CGSize.zero
    @Published private(set) var reason = ""
    @Published private(set) var peerName = ""
    @Published private(set) var privacyActive = false
    @Published private(set) var privacyNote = ""
    @Published private(set) var exactAspect = true
    @Published private(set) var coalescedDisplays = 1
    @Published var fillMode = false {
        didSet { surface.fillMode = fillMode }
    }
    var onStage: ((Stage) -> Void)?
    private(set) var wasLive = false
    private(set) var endedByUserOrPeer = false
    var suppressHeartbeatForTest = false
    let target: ConnectTarget
    let store: TrustStore
    let surface: Surface
    @Published private(set) var quality: Quality
    @Published private(set) var switching = false
    @Published private(set) var qualityNote = ""
    private var requestQuality: Quality?
    private var changedAt = 0.0
    private let audio: Bool
    private let factory: RTCPeerConnectionFactory
    private var pc: RTCPeerConnection?
    private var dc: RTCDataChannel?
    private var videoTrack: RTCVideoTrack?
    private var audioTrack: RTCAudioTrack?
    private var pairing: Pairing?
    private var clock: Timer?
    private let pingQueue = DispatchQueue(label: "luxian.session.ping", qos: .userInteractive)
    private var pingTimer: DispatchSourceTimer?
    private var activityToken: NSObjectProtocol?
    private var disconnectGraceWork: DispatchWorkItem?
    private var deadline: Double = 0
    private var lastFrame: Double = 0
    private var lastEcho: Double = 0
    private var tick = 0
    private var echo = "—"
    private var lastCounts: Counts?
    private var totalPresent = 0.0
    private var totalDisplay = 0.0
    private var didSend = false
    private var userPaused = false
    private var userVolume: Double = 1.0
    private var backgroundMuted = false
    private var lastClipCount = NSPasteboard.general.changeCount
    private var lastClipText = ""
    private var lastClipCheck: Double = 0

    init?(target: ConnectTarget, store: TrustStore, quality: Quality, audio: Bool) {
        guard let surface = Surface(frameSize: .zero) else {return nil}
        self.surface = surface
        self.target = target
        self.store = store
        self.peerName = target.displayName
        self.quality = quality
        self.audio = audio
        factory = RTCPeerConnectionFactory(encoderFactory: RTCVideoEncoderFactoryH264(),
                                            decoderFactory: RTCVideoDecoderFactoryH264())
        super.init()
        self.surface.fillMode = self.fillMode
        surface.input.send = { [weak self] packet in self?.send(packet) }
        surface.input.isChannelCongested = { [weak self] in (self?.dc?.bufferedAmount ?? 0) > 4096 }
        surface.input.onUnlock = { [weak self] in
            guard let self else { return }
            self.locked = false
            if self.controlling {
                self.send(["type":"cursor", "show":false])
            }
        }
        surface.video.failed = { [weak self] message in self?.finish(message) }
        surface.video.presented = { [weak self] size,delay in
            guard let self, self.stage != .ended else {return}
            self.totalPresent += 1
            self.totalDisplay += max(0, delay)
            self.lastFrame = CACurrentMediaTime()
            if self.switching && self.requestQuality == nil { self.switching = false }
            if self.size != size {
                self.surface.input.videoSize = size
                self.size = size
            }
            self.ready()
        }
    }

    private func change(_ next: Stage,timeout: Double = 0) {
        guard stage != .ended else {return}
        deadline = CACurrentMediaTime()+timeout
        stage = next
        onStage?(next)
    }

    func start() {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = []
        config.bundlePolicy = .maxBundle
        config.tcpCandidatePolicy = .disabled
        config.continualGatheringPolicy = .gatherOnce
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with:config, constraints:constraints, delegate:self) else {
            finish("WebRTC 初始化失败"); return
        }
        pc = peer
        let incoming = RTCRtpTransceiverInit()
        incoming.direction = .recvOnly
        guard peer.addTransceiver(of:.video,init:incoming) != nil,
              !audio || peer.addTransceiver(of:.audio,init:incoming) != nil else {
            finish("无法创建接收通道"); return
        }
        let dataConfig = RTCDataChannelConfiguration()
        dataConfig.isOrdered = true
        guard let channel = peer.dataChannel(forLabel:"framedesk.v1",configuration:dataConfig) else {
            finish("无法建立控制通道"); return
        }
        dc = channel
        channel.delegate = self
        // Prevent macOS App Nap & idle sleep so Space switching keeps the session alive indefinitely.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
            reason: "LuXian active remote desktop session"
        )
        let timer = Timer(timeInterval:0.25,repeats:true) { [weak self] _ in self?.timerFired() }
        clock = timer
        RunLoop.main.add(timer,forMode:.common)
        // Dedicated background heartbeat timer immune to fullscreen animation / Space transition main-thread pauses.
        let pt = DispatchSource.makeTimerSource(queue: pingQueue)
        pt.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(25))
        pt.setEventHandler { [weak self] in
            self?.sendBackgroundPing()
        }
        pingTimer = pt
        pt.resume()
        change(.preparing,timeout:10)
        peer.offer(for:constraints) { [weak self] offer,_ in
            DispatchQueue.main.async {
                guard let self, let peer = self.pc else {return}
                guard let offer else {self.finish("无法准备会话");return}
                peer.setLocalDescription(offer) { [weak self] error in
                    DispatchQueue.main.async {
                        if error != nil {self?.finish("协商初始化失败")} else {self?.gathered()}
                    }
                }
            }
        }
    }
    private func gathered() {
        guard !didSend, let peer = pc, peer.iceGatheringState == .complete,
              let local = peer.localDescription else { return }
        didSend = true
        let lines = local.sdp.components(separatedBy:"\r\n")
        let hashes = lines.compactMap { line -> String? in
            guard line.hasPrefix("a=fingerprint:sha-256 ") else {return nil}
            return line.split(separator:" ").last.map {String($0).replacingOccurrences(of:":",with:"").uppercased()}
        }
        guard let hash = hashes.first, hash.count == 64, Set(hashes).count == 1 else {
            finish("无法核对本机证书");return
        }
        digits = stride(from:0,to:16,by:4).map { String(hash.dropFirst($0).prefix(4)) }.joined(separator:" ")
        change(.approving,timeout:65)
        let targetW = quality.Width
        let targetH = quality.Height
        let connection = Pairing(target: target, store: store)
        pairing = connection
        connection.connect(sdp: local.sdp, sdpFingerprint: hash, quality: quality, audio: audio,
                           screenWidth: targetW, screenHeight: targetH, privacy: true) { [weak self] result in
            guard let self, let pc = self.pc else { return }
            self.pairing = nil
            switch result {
            case .failure(let error):
                switch error {
                case .mismatch, .identityMismatch, .untrusted, .inviteClosed, .denied:
                    self.endedByUserOrPeer = true
                default: break
                }
                self.finish(error.rawValue)
            case .success(let answer):
                if !answer.DeviceName.isEmpty { self.peerName = answer.DeviceName }
                if answer.Trusted && self.target.requestTrust {
                    self.store.trust(pubKey: answer.DevicePub, name: answer.DeviceName, endpoint: self.target.endpoint, mutual: true)
                } else if self.target.isTrusted {
                    self.store.touch(pubKey: answer.DevicePub, name: answer.DeviceName, endpoint: self.target.endpoint)
                }
                self.canControl = answer.Input
                self.canHear = answer.Audio && self.audio
                self.privacyActive = answer.PrivacyActive ?? false
                self.privacyNote = answer.PrivacyNote ?? ""
                self.exactAspect = answer.ExactAspect ?? true
                self.coalescedDisplays = answer.CoalescedDisplays ?? 1
                self.surface.fillMode = self.fillMode
                self.change(.connecting,timeout:20)
                pc.setRemoteDescription(RTCSessionDescription(type:.answer,sdp:answer.SDP)) { [weak self] err in
                    DispatchQueue.main.async {
                        guard let self, let connection = self.pc else {return}
                        if err != nil {self.finish("无法识别工作站的媒体参数");return}
                        for receiver in connection.receivers {self.attach(receiver)}
                        self.ready()
                    }
                }
            }
        }
    }
    private func attach(_ receiver: RTCRtpReceiver) {
        guard pc != nil else {return}
        if let track = receiver.track as? RTCVideoTrack, videoTrack == nil {
            videoTrack = track
            // Enable zero-buffer low-latency playout on LAN if supported by WebRTC receiver.
            let sel = NSSelectorFromString("setPlayoutDelayHint:")
            if receiver.responds(to: sel) {
                receiver.setValue(NSNumber(value: 0.0), forKey: "playoutDelayHint")
            }
            track.add(surface.sink)
        }
        if let track = receiver.track as? RTCAudioTrack {
            audioTrack = track
            let sel = NSSelectorFromString("setPlayoutDelayHint:")
            if receiver.responds(to: sel) {
                receiver.setValue(NSNumber(value: 0.0), forKey: "playoutDelayHint")
            }
            track.isEnabled = canHear
        }
    }
    func volume(_ gain: Double) {
        userVolume = min(1, max(0, gain))
        applyAudioGain()
    }

    func setBackgroundResident(_ background: Bool) {
        guard stage == .live else { return }
        if background {
            if !backgroundMuted {
                backgroundMuted = true
                applyAudioGain()
            }
            surface.input.releaseAll()
        } else {
            lastFrame = CACurrentMediaTime()
            if backgroundMuted {
                backgroundMuted = false
                applyAudioGain()
            }
            send(["type": "keyframe"])
            surface.video.needsDisplay = true
        }
    }

    private func applyAudioGain() {
        guard canHear else { return }
        audioTrack?.source.volume = backgroundMuted ? 0 : userVolume
    }

    private func ready() {
        if stage == .connecting && lastFrame > 0 && dc?.readyState == .open {
            deadline = CACurrentMediaTime()
            wasLive = true
            stage = .live
            applyAudioGain()
            if canControl && !switching && !userPaused {
                setControl(true)
            }
            onStage?(.live)
        }
    }
    func setControl(_ on: Bool, manual: Bool = false) {
        if !on {
            if manual { userPaused = true }
            surface.input.enabled = false
            controlling = false
            send(["type":"pause"])
        } else if canControl && stage == .live && !switching {
            userPaused = false
            let wasControlling = controlling
            controlling = true
            surface.input.enabled = true
            if !wasControlling {
                send(["type":"activate"])
            }
            surface.window?.makeFirstResponder(surface.input)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.controlling, self.surface.input.enabled else { return }
                self.surface.window?.makeFirstResponder(self.surface.input)
            }
        }
    }
    func adjust(_ target: Quality) {
        guard stage == .live, !switching, target.valid, target != quality else {return}
        // Never cancel mouse/keyboard control when changing video resolution or quality!
        qualityNote = ""
        switching = true
        changedAt = CACurrentMediaTime()
        requestQuality = target
        send(["type":"display","width":target.Width,"height":target.Height])
        send(["type":"quality","quality":["Width":target.Width,"Height":target.Height,
                                         "FPS":target.FPS,"Kbps":target.Kbps]])
    }
    func setLock(_ on: Bool) {
        guard controlling else {return}
        surface.input.relative = on
        locked = surface.input.relative
        send(["type":"cursor", "show":locked])
    }
    func setPrivacy(_ on: Bool) {
        guard stage == .live else { return }
        send(["type":"privacy", "enabled":on])
    }
    func finish(_ message: String = "", userInitiated: Bool = false) {
        guard stage != .ended else {return}
        if userInitiated { endedByUserOrPeer = true }
        disconnectGraceWork?.cancel()
        disconnectGraceWork = nil
        pingTimer?.cancel()
        pingTimer = nil
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        clock?.invalidate()
        clock = nil
        surface.input.enabled = false
        send(["type":"bye"])
        pairing?.cancel()
        pairing = nil
        videoTrack?.remove(surface.sink)
        videoTrack = nil
        audioTrack = nil
        dc?.delegate = nil
        pc?.delegate = nil
        dc?.close()
        dc = nil
        pc?.close()
        pc = nil
        reason = message
        change(.ended)
    }
    private func sendBackgroundPing() {
        guard !suppressHeartbeatForTest, let channel = dc, channel.readyState == .open else { return }
        let seq = UInt64(CACurrentMediaTime() * 1_000_000)
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": "ping", "seq": seq]) else { return }
        if channel.bufferedAmount <= 65536 {
            _ = channel.sendData(RTCDataBuffer(data: data, isBinary: false))
        }
    }
    func send(_ packet: [String:Any]) {
        guard let channel = dc, channel.readyState == .open else { return }
        let data: Data
        if let type = packet["type"] as? String {
            if type == "move",
               let x = (packet["x"] as? CGFloat).map(Double.init) ?? (packet["x"] as? Double),
               let y = (packet["y"] as? CGFloat).map(Double.init) ?? (packet["y"] as? Double) {
                let rx = (x * 100000).rounded() / 100000
                let ry = (y * 100000).rounded() / 100000
                data = Data("{\"type\":\"move\",\"x\":\(rx),\"y\":\(ry)}".utf8)
            } else if (type == "relative" || type == "wheel"),
                      let dx = packet["dx"] as? Int, let dy = packet["dy"] as? Int {
                data = Data("{\"type\":\"\(type)\",\"dx\":\(dx),\"dy\":\(dy)}".utf8)
            } else if let encoded = try? JSONSerialization.data(withJSONObject: packet) {
                data = encoded
            } else {
                return
            }
        } else {
            return
        }
        if channel.bufferedAmount > 65536 || !channel.sendData(RTCDataBuffer(data:data,isBinary:false)) {
            DispatchQueue.main.async { [weak self] in self?.finish("控制通道阻塞，已停止会话") }
        }
    }
    private func timerFired() {
        let now = CACurrentMediaTime()
        if stage != .live && now > deadline {finish("连接超时，请核对防火墙和局域网权限");return}
        guard dc?.readyState == .open else {return}
        if lastEcho > 0 && now - lastEcho > 15 { finish("工作站没有响应"); return }
        if switching && now-changedAt > 20 {
            finish("切换画质超时，请降低目标后重新连接");return
        }
        // Only monitor frame stall while visibly foregrounded (never kill a Space-occluded resident session!).
        let visible = !backgroundMuted && (surface.window?.occlusionState.contains(.visible) == true)
        if !visible {
            lastFrame = now
        } else if stage == .live && !switching && now - lastFrame > 25 {
            finish("画面已中断，已释放控制"); return
        }
        if stage == .live && canControl && now - lastClipCheck >= 0.35 {
            lastClipCheck = now
            let pb = NSPasteboard.general
            if pb.changeCount != lastClipCount {
                lastClipCount = pb.changeCount
                if let str = pb.string(forType: .string), !str.isEmpty, str.utf8.count <= 6000, str != lastClipText {
                    lastClipText = str
                    send(["type": "clipboard", "text": str])
                }
            }
        }
        tick += 1
        if tick%4 == 0 {
            pc?.statistics { [weak self] report in
                DispatchQueue.main.async {self?.update(report)}
            }
        }
    }

    private func update(_ report: RTCStatisticsReport) {
        var m = Measurements()
        var c = Counts()
        var found = false
        m.echo = echo
        c.shown = totalPresent
        c.presenting = totalDisplay
        for stat in report.statistics.values {
            let v = stat.values
            func num(_ key:String) -> Double? { (v[key] as? NSNumber)?.doubleValue }
            if stat.type == "candidate-pair", (v["state"] as? String) == "succeeded", let t = num("currentRoundTripTime") {
                m.rtt = String(format:"%.1f ms",t*1000)
            }
            if stat.type == "inbound-rtp", (v["kind"] as? String) == "audio" {
                m.audioPackets += Int(num("packetsReceived") ?? 0)
            }
            if stat.type == "inbound-rtp", (v["kind"] as? String) == "video" {
                found = true
                c.bytes = num("bytesReceived") ?? 0
                c.decoded = num("framesDecoded") ?? 0
                c.receive = num("framesReceived") ?? 0
                c.decoding = num("totalDecodeTime") ?? 0
                if let dropped = num("framesDropped"){m.dropped = "\(Int(dropped))"}
                if let jitter = num("jitter"){m.jitter = String(format:"%.1f ms",jitter*1000)}
                if let lost = num("packetsLost"), let got = num("packetsReceived"), got+lost>0 {
                    m.lost = String(format:"%.2f%%",max(0,lost)/(lost+got)*100)
                }
            }
        }
        if let last = lastCounts, found, c.time>last.time {
            let elapsed = c.time-last.time
            m.bitrate = String(format:"%.2f Mbps",max(0,c.bytes-last.bytes)*8/elapsed/1e6)
            m.decoded = String(format:"%.1f",max(0,c.decoded-last.decoded)/elapsed)
            m.shown = String(format:"%.1f",max(0,c.shown-last.shown)/elapsed)
            if c.receive>0 {m.receive = String(format:"%.1f",max(0,c.receive-last.receive)/elapsed)}
            if c.decoded > last.decoded && c.decoding>0 {
                m.decoding = String(format:"%.1f ms",(c.decoding-last.decoding)*1000/(c.decoded-last.decoded))
            }
            if c.shown > last.shown {m.presenting = String(format:"%.1f ms",(c.presenting-last.presenting)/(c.shown-last.shown))}
        }
        if found {lastCounts = c}
        metrics = m
    }
}

extension Session: RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    func peerConnection(_ p:RTCPeerConnection,didChange state:RTCSignalingState) {}
    func peerConnection(_ p:RTCPeerConnection,didAdd stream:RTCMediaStream) {}
    func peerConnection(_ p:RTCPeerConnection,didRemove stream:RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ p:RTCPeerConnection) {}
    func peerConnection(_ p:RTCPeerConnection,didChange state:RTCIceGatheringState) {
        if state == .complete { DispatchQueue.main.async { [weak self] in self?.gathered() } }
    }
    func peerConnection(_ p:RTCPeerConnection,didChange state:RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stage != .ended else { return }
            switch state {
            case .connected, .completed:
                self.disconnectGraceWork?.cancel()
                self.disconnectGraceWork = nil
            case .disconnected:
                // Transient Wi-Fi/roaming hiccup: wait 10s for ICE self-healing before ending.
                if self.disconnectGraceWork == nil {
                    let work = DispatchWorkItem { [weak self] in
                        self?.finish("局域网连接已中断")
                    }
                    self.disconnectGraceWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
                }
            case .failed, .closed:
                self.disconnectGraceWork?.cancel()
                self.disconnectGraceWork = nil
                self.finish("局域网连接已中断")
            default: break
            }
        }
    }
    func peerConnection(_ p:RTCPeerConnection,didGenerate c:RTCIceCandidate) {}
    func peerConnection(_ p:RTCPeerConnection,didRemove candidates:[RTCIceCandidate]) {}
    func peerConnection(_ p:RTCPeerConnection,didOpen channel:RTCDataChannel) {}
    func peerConnection(_ p:RTCPeerConnection,didAdd r:RTCRtpReceiver,streams:[RTCMediaStream]) {
        DispatchQueue.main.async { [weak self] in self?.attach(r) }
    }
    func dataChannelDidChangeState(_ channel: RTCDataChannel) {
        let state = channel.readyState
        DispatchQueue.main.async { [weak self] in
            guard let self else {return}
            if state == .open {self.timerFired();self.ready()}
            if state == .closed {self.finish("工作站已停止共享")}
        }
    }
    func dataChannel(_ channel:RTCDataChannel,didReceiveMessageWith buffer:RTCDataBuffer) {
        guard buffer.data.count <= 8192,
              let msg = try? JSONSerialization.jsonObject(with:buffer.data) as? [String:Any] else {return}
        DispatchQueue.main.async { [weak self] in
            guard let self,self.stage != .ended else {return}
            let text = msg["message"] as? String ?? ""
            switch msg["type"] as? String {
            case "pong":
                guard let sent = msg["seq"] as? NSNumber else {return}
                self.lastEcho = CACurrentMediaTime()
                self.echo = String(format:"%.1f ms", (self.lastEcho - sent.doubleValue/1e6)*1000)
            case "media": self.mediaInfo = text
            case "quality":
                guard let requested = self.requestQuality else {return}
                self.requestQuality = nil
                if text == "ok" {self.quality = requested}
                else {
                    self.qualityNote = "新设置无法启动，已恢复之前的画质"
                    let started = self.changedAt
                    DispatchQueue.main.asyncAfter(deadline:.now()+5){[weak self] in
                        if self?.changedAt == started {self?.qualityNote = ""}
                    }
                }
            case "privacy":
                if let enabled = msg["enabled"] as? Bool { self.privacyActive = enabled }
                self.privacyNote = text
            case "display":
                if let exact = msg["exactAspect"] as? Bool { self.exactAspect = exact }
            case "cursorShape":
                if let shape = msg["shape"] as? String {
                    self.surface.input.remoteCursorShape = shape
                }
            case "clipboard":
                if let clip = msg["text"] as? String, !clip.isEmpty, clip.utf8.count <= 6000, clip != self.lastClipText {
                    self.lastClipText = clip
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(clip, forType: .string)
                    self.lastClipCount = pb.changeCount
                }
            case "inputNotice":
                if !text.isEmpty {
                    self.qualityNote = text
                    let started = CACurrentMediaTime()
                    self.changedAt = started
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        if self?.changedAt == started { self?.qualityNote = "" }
                    }
                }
            case "audioError": self.audioNote = text;self.canHear = false
            case "bye":
                self.endedByUserOrPeer = true
                self.finish("对方已主动停止共享")
            case "error": self.finish(text)
            default:break
            }
        }
    }
}
