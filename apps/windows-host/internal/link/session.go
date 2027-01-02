package link

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/ice/v4"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/rtp/codecs"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

const defaultLease = 15 * time.Second
const inputSafeRelease = 1500 * time.Millisecond
const channelName = "framedesk.v1"

func sessionLease() time.Duration {
	if raw := os.Getenv("FRAMEDESK_LEASE_MS"); raw != "" {
		if ms, err := strconv.Atoi(raw); err == nil && ms >= 400 && ms <= 60000 {
			return time.Duration(ms) * time.Millisecond
		}
	}
	return defaultLease
}

type session struct {
	*Host
	ctx              context.Context
	cancel           context.CancelCauseFunc
	peerLabel        string
	pc               *webrtc.PeerConnection
	video            *webrtc.TrackLocalStaticRTP
	audio            *webrtc.TrackLocalStaticSample
	ready            chan *webrtc.DataChannel
	packets          chan []byte
	opened           atomic.Bool
	keyframe         atomic.Bool
	drawCursor       atomic.Bool
	privacyActive    atomic.Bool
	allowInput       bool
	q                Quality
	resize           chan Quality
	iceMu            sync.Mutex
	localCands       []iceCandidateJSON
	screenW, screenH int
	wantPrivacy      bool
	firstVideo       chan struct{}
}

type iceCandidateJSON struct {
	Candidate     string  `json:"candidate"`
	SDPMid        *string `json:"sdpMid,omitempty"`
	SDPMLineIndex *uint16 `json:"sdpMLineIndex,omitempty"`
}

func (h *Host) handleICE(raw []byte) (int, []byte) {
	var body struct {
		SessionID  string             `json:"SessionID"`
		DevicePub  string             `json:"DevicePub"`
		Since      int                `json:"Since"`
		Candidates []iceCandidateJSON `json:"Candidates"`
	}
	if json.Unmarshal(raw, &body) != nil || body.SessionID == "" || body.DevicePub == "" {
		return 400, []byte(`{"error":"bad_request"}`)
	}
	pub := strings.ToLower(strings.TrimSpace(body.DevicePub))
	h.mu.Lock()
	s := h.activeSession
	match := s != nil && h.activeSessID != "" && h.activeSessID == body.SessionID && h.activePeerPub == pub
	h.mu.Unlock()
	if !match {
		return 404, []byte(`{"error":"no_session"}`)
	}
	for _, c := range body.Candidates {
		if strings.TrimSpace(c.Candidate) == "" {
			continue
		}
		_ = s.pc.AddICECandidate(webrtc.ICECandidateInit{
			Candidate:     c.Candidate,
			SDPMid:        c.SDPMid,
			SDPMLineIndex: c.SDPMLineIndex,
		})
	}
	s.iceMu.Lock()
	since := body.Since
	if since < 0 {
		since = 0
	}
	if since > len(s.localCands) {
		since = len(s.localCands)
	}
	slice := make([]iceCandidateJSON, len(s.localCands)-since)
	copy(slice, s.localCands[since:])
	total := len(s.localCands)
	s.iceMu.Unlock()
	out, _ := json.Marshal(map[string]any{
		"Candidates": slice,
		"Total":      total,
	})
	return 200, out
}

// One ordered reliable channel. The bounded queue fails closed rather than
// losing a release or allowing stale messages to outlive the input lease.
func (s *session) accept(ch *webrtc.DataChannel) {
	if ch.Label() != channelName || !ch.Ordered() || ch.MaxRetransmits() != nil || ch.MaxPacketLifeTime() != nil || !s.opened.CompareAndSwap(false, true) {
		s.cancel(errors.New("控制通道不兼容"))
		return
	}
	ch.OnOpen(func() {
		select {
		case s.ready <- ch:
		case <-s.ctx.Done():
		}
	})
	ch.OnClose(func() { s.cancel(errors.New("会话已断开")) })
	ch.OnMessage(func(m webrtc.DataChannelMessage) {
		if len(m.Data) > 8192 || !m.IsString {
			s.cancel(errors.New("无效的控制消息"))
			return
		}
		select {
		case <-s.ctx.Done():
		case s.packets <- m.Data:
		default:
			// Never disconnect over a high-polling-rate mouse move or scroll wheel burst; drop stale move/wheel only.
			raw := string(m.Data)
			if strings.Contains(raw, `"type":"move"`) || strings.Contains(raw, `"type": "move"`) ||
				strings.Contains(raw, `"type":"wheel"`) || strings.Contains(raw, `"type": "wheel"`) {
				return
			}
			s.cancel(errors.New("输入队列已满，已断开"))
		}
	})
}

func (h *Host) negotiate(ctx context.Context, cancel context.CancelCauseFunc, sessID string, req offer, remote netip.Addr, isWAN, input, audio, trusted bool, peerLabel string) (ans answer, run func() string, err error) {
	var cfg webrtc.SettingEngine
	var rtcCfg webrtc.Configuration
	var pubIPv4 string
	var extTCPPort int
	if isWAN {
		turnServers := h.resolveTurnServers()
		directStuns, discoveredPub := resolveDirectWANEndpoints(h.addr)
		if discoveredPub != "" {
			h.mu.Lock()
			h.discoveredPublicIP = discoveredPub
			h.mu.Unlock()
		}
		h.mu.Lock()
		pubIPv4 = h.discoveredPublicIP
		if h.relay.PublicTCPPort > 0 && h.relay.PublicTCPPort <= 65535 {
			extTCPPort = h.relay.PublicTCPPort
		} else {
			extTCPPort = h.mappedExtTCPPort
		}
		tcpMux := h.iceTCPMux
		h.mu.Unlock()

		netTypes := []webrtc.NetworkType{
			webrtc.NetworkTypeUDP4, webrtc.NetworkTypeUDP6,
		}
		if tcpMux != nil || len(turnServers) > 0 {
			netTypes = append(netTypes, webrtc.NetworkTypeTCP4, webrtc.NetworkTypeTCP6)
		}
		cfg.SetNetworkTypes(netTypes)
		if tcpMux != nil {
			cfg.SetICETCPMux(tcpMux)
		}
		// Strictly exclude Clash Fake-IP Wintun (198.18.0.0/15), WSL2, Hyper-V & link-local virtual interfaces!
		cfg.SetIPFilter(func(ip net.IP) bool { return isUsableWANInterfaceIP(ip, h.addr) })
		cfg.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
		cfg.SetICETimeouts(10*time.Second, 18*time.Second, 2*time.Second)
		servers := []webrtc.ICEServer{
			{URLs: directStuns},
		}
		if req.WANRetry {
			servers = append(servers, webrtc.ICEServer{URLs: []string{
				"stun:global.relay.metered.ca:443", "stun:stun.relay.metered.ca:80",
			}})
		}
		for _, ts := range turnServers {
			servers = append(servers, webrtc.ICEServer{
				URLs:       ts.URLs,
				Username:   ts.Username,
				Credential: ts.Credential,
			})
		}
		rtcCfg.ICEServers = servers
	} else {
		cfg.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
		cfg.SetIncludeLoopbackCandidate(h.addr.IsLoopback())
		cfg.SetIPFilter(func(ip net.IP) bool { return ip.Equal(h.addr.AsSlice()) })
		cfg.SetRemoteIPFilter(func(ip net.IP) bool { return ip.Equal(remote.AsSlice()) })
		cfg.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
		cfg.SetICETimeouts(8*time.Second, 15*time.Second, 2*time.Second)
	}
	api := webrtc.NewAPI(webrtc.WithSettingEngine(cfg))
	pc, e := api.NewPeerConnection(rtcCfg)
	if e != nil {
		return ans, nil, e
	}
	defer func() {
		if err != nil {
			pc.Close()
		}
	}()
	s := &session{
		Host:       h,
		ctx:        ctx,
		cancel:     cancel,
		peerLabel:  peerLabel,
		pc:         pc,
		q:          req.Quality,
		allowInput: input,
		ready:      make(chan *webrtc.DataChannel, 1),
		packets:    make(chan []byte, 512),
		resize:     make(chan Quality, 1),
	}
	s.drawCursor.Store(!req.HideCursor)
	s.screenW, s.screenH = req.ScreenWidth, req.ScreenHeight
	s.wantPrivacy = req.Privacy == nil || *req.Privacy
	s.firstVideo = make(chan struct{})
	wanFastReady := make(chan struct{}, 1)
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		init := c.ToJSON()
		if isBogusTUNCandidateLine(init.Candidate) {
			return
		}
		if isWAN && (strings.Contains(init.Candidate, "typ srflx") || strings.Contains(init.Candidate, "typ relay")) {
			select {
			case wanFastReady <- struct{}{}:
			default:
			}
		}
		s.iceMu.Lock()
		if len(s.localCands) < 64 {
			s.localCands = append(s.localCands, iceCandidateJSON{
				Candidate:     init.Candidate,
				SDPMid:        init.SDPMid,
				SDPMLineIndex: init.SDPMLineIndex,
			})
		}
		s.iceMu.Unlock()
	})
	h.mu.Lock()
	h.activeSession = s
	h.mu.Unlock()
	var discMu sync.Mutex
	var discTimer *time.Timer
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		discMu.Lock()
		if discTimer != nil && state == webrtc.PeerConnectionStateConnected {
			discTimer.Stop()
			discTimer = nil
		}
		switch state {
		case webrtc.PeerConnectionStateDisconnected:
			if discTimer == nil {
				discTimer = time.AfterFunc(10*time.Second, func() {
					s.cancel(errors.New("对端网络连接超时"))
				})
			}
		case webrtc.PeerConnectionStateClosed, webrtc.PeerConnectionStateFailed:
			if discTimer != nil {
				discTimer.Stop()
				discTimer = nil
			}
			s.cancel(errors.New("对端已断开"))
		}
		discMu.Unlock()
	})
	pc.OnDataChannel(s.accept)
	// Use distinct stream IDs for video and audio so WebRTC RtpStreamsSynchronizer
	// NEVER holds back video frames by 20-45ms to lip-sync with the Opus audio jitter buffer!
	s.video, e = webrtc.NewTrackLocalStaticRTP(webrtc.RTPCodecCapability{
		MimeType: webrtc.MimeTypeH264, ClockRate: 90000, SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"}, "screen", "framedesk-video")
	if e != nil {
		return ans, nil, e
	}
	if err = s.attach(s.video); err != nil {
		return
	}
	if audio {
		s.audio, err = webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{
			MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2, SDPFmtpLine: "minptime=10;useinbandfec=1;stereo=1"}, "system", "framedesk-audio")
		if err != nil {
			return
		}
		if err = s.attach(s.audio); err != nil {
			return
		}
	}
	if e = pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: req.SDP}); e != nil {
		return ans, nil, errors.New("无法识别主控端会话")
	}
	a, e := pc.CreateAnswer(nil)
	if e != nil {
		return ans, nil, e
	}
	complete := webrtc.GatheringCompletePromise(pc)
	if e = pc.SetLocalDescription(a); e != nil {
		return ans, nil, e
	}
	if isWAN {
		// Wait briefly (220ms) after first srflx so both IPv4 Cone srflx AND IPv6 global host candidates
		// are bundled into the initial Answer SDP; late candidates continue streaming over /ice.
		select {
		case <-complete:
		case <-wanFastReady:
			select {
			case <-complete:
			case <-time.After(220 * time.Millisecond):
			case <-ctx.Done():
				return ans, nil, ctx.Err()
			}
		case <-time.After(750 * time.Millisecond):
		case <-ctx.Done():
			return ans, nil, ctx.Err()
		}
	} else {
		select {
		case <-complete:
		case <-time.After(5 * time.Second):
			return ans, nil, errors.New("收集局域网地址超时")
		case <-ctx.Done():
			return ans, nil, ctx.Err()
		}
	}
	finalSDP := pc.LocalDescription().SDP
	if isWAN {
		var injected string
		finalSDP, injected = sanitizeAndInjectTCPSDP(finalSDP, pubIPv4, extTCPPort)
		if injected != "" {
			mid := "0"
			var idx uint16 = 0
			s.iceMu.Lock()
			if len(s.localCands) < 64 {
				s.localCands = append(s.localCands, iceCandidateJSON{
					Candidate:     injected,
					SDPMid:        &mid,
					SDPMLineIndex: &idx,
				})
			}
			s.iceMu.Unlock()
		}
	}
	return answer{
		SDP:        finalSDP,
		SessionID:  sessID,
		Input:      input,
		Audio:      audio,
		Trusted:    trusted,
		DeviceID:   h.store.DeviceID(),
		DeviceName: h.store.DeviceName(),
		DevicePub:  h.store.PublicKeyHex(),
		// Report actual changes over the ordered channel, never claim privacy
		// before the physical curtain has been enabled.
		PrivacyActive: false,
	}, s.run, nil
}
func (s *session) attach(track webrtc.TrackLocal) error {
	sender, e := s.pc.AddTrack(track)
	if e != nil {
		return e
	}
	go func() {
		for {
			packets, _, err := sender.ReadRTCP()
			if err != nil {
				return
			}
			for _, packet := range packets {
				switch packet.(type) {
				case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
					s.keyframe.Store(true)
				}
			}
		}
	}()
	return nil
}
func (s *session) run() string {
	defer s.pc.Close()
	var ch *webrtc.DataChannel
	select {
	case <-s.ctx.Done():
		return context.Cause(s.ctx).Error()
	case <-time.After(15 * time.Second):
		s.cancel(errors.New("WebRTC 超时，请检查局域网 UDP 与防火墙"))
		return context.Cause(s.ctx).Error()
	case ch = <-s.ready:
	}
	if s.ctx.Err() != nil {
		return context.Cause(s.ctx).Error()
	}
	// A paired SDP is not proof of connectivity. A failed ICE attempt must
	// leave the physical monitor, windows and privacy curtain untouched.
	if s.disp != nil && (s.screenW > 0 || s.wantPrivacy) {
		adapt := s.disp.Prepare(s.screenW, s.screenH, false)
		if s.ctx.Err() != nil {
			s.disp.Restore()
			return context.Cause(s.ctx).Error()
		}
		reply, _ := json.Marshal(map[string]any{"type": "display", "exactAspect": adapt.ExactAspect, "width": adapt.Width, "height": adapt.Height})
		_ = ch.SendText(string(reply))
	}
	notify := func(kind, msg string) {
		b, _ := json.Marshal(map[string]any{"type": kind, "message": msg})
		if s.ctx.Err() == nil {
			_ = ch.SendText(string(b))
		}
	}
	var wg sync.WaitGroup
	if s.audio != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			err := s.stream.Audio(s.ctx, func(data []byte, d time.Duration) error {
				if s.ctx.Err() != nil {
					return s.ctx.Err()
				}
				return s.audio.WriteSample(media.Sample{Data: data, Duration: d})
			})
			if err != nil && s.ctx.Err() == nil {
				notify("audioError", err.Error())
			}
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		err := s.sendFrames(notify)
		if s.ctx.Err() == nil {
			if err == nil {
				err = errors.New("画面采集已停止")
			}
			notify("error", err.Error())
			s.cancel(err)
		}
	}()
	// Never black out the host or apply remote input while capture is still
	// starting. Cancel bounded startup failures even if the encoder stalls.
	err := s.waitForVideo(6 * time.Second)
	if err == nil {
		if s.wantPrivacy && s.disp != nil {
			s.setPrivacy(ch, true)
		}
		info := "仅观看"
		if s.allowInput {
			info = "允许键鼠操作"
		}
		if s.audio != nil {
			info += "  ·  共享系统声音"
		}
		if s.peerLabel != "" {
			info = s.peerLabel + "  ·  " + info
		}
		if s.ui.Connected != nil {
			s.ui.Connected(info)
		}
		err = s.control(ch)
	} else if s.ctx.Err() == nil {
		notify("error", err.Error())
	}
	if err != nil && (err.Error() == "已停止共享" || err.Error() == "已停止服务") {
		if ch != nil && ch.ReadyState() == webrtc.DataChannelStateOpen {
			b, _ := json.Marshal(map[string]any{"type": "bye", "reason": "peer_stopped"})
			_ = ch.SendText(string(b))
			time.Sleep(30 * time.Millisecond)
		}
	}
	s.cancel(err)
	s.input.Release()
	if s.disp != nil {
		s.disp.Restore()
	}
	wg.Wait()
	if c := context.Cause(s.ctx); c != nil {
		return c.Error()
	}
	return "会话已断开"
}

func (s *session) waitForVideo(limit time.Duration) error {
	timer := time.NewTimer(limit)
	defer timer.Stop()
	select {
	case <-s.firstVideo:
		return context.Cause(s.ctx)
	case <-s.ctx.Done():
		return context.Cause(s.ctx)
	case <-timer.C:
		return errors.New("Windows 首帧超时，请检查屏幕采集和 H.264 编码")
	}
}

func (s *session) setPrivacy(ch *webrtc.DataChannel, enabled bool) {
	active, note := false, ""
	if s.disp != nil {
		active, note = s.disp.SetPrivacy(enabled)
	}
	s.privacyActive.Store(active)
	if ch != nil {
		reply, _ := json.Marshal(map[string]any{"type": "privacy", "enabled": active, "message": note})
		_ = ch.SendText(string(reply))
	}
}

func (s *session) sendFrames(notify func(string, string)) error {
	// Timestamp the current access unit at the current clock position. Using
	// the previous frame's duration would introduce jitter after a static image.
	p := rtp.NewPacketizer(1180, 96, 0, &codecs.H264Payloader{}, rtp.NewRandomSequencer(), 90000)
	start := time.Now()
	// Restart only the local video source at a frame boundary. The peer, audio,
	// RTP sequence number, clock and cumulative statistics survive a resize.
	restart := errors.New("restart video source")
	current, previous := s.q, s.q
	var switching, restoring, sentVideo, fallback bool
	frame := func(data []byte, _ time.Duration) error {
		if s.ctx.Err() != nil {
			return s.ctx.Err()
		}
		if !switching {
			select {
			case q := <-s.resize:
				if q != current {
					previous, current = current, q
					switching = true
					return restart
				}
				notify("quality", "ok")
			default:
			}
		}
		timestamp := uint32(time.Since(start).Microseconds() * 90 / 1000)
		packets := p.Packetize(data, 0)
		if len(packets) == 0 {
			s.keyframe.Store(true)
			return nil
		}
		for _, packet := range packets {
			if s.ctx.Err() != nil {
				return s.ctx.Err()
			}
			packet.Timestamp += timestamp
			if err := s.video.WriteRTP(packet); err != nil {
				return err
			}
		}
		if !sentVideo {
			sentVideo = true
			close(s.firstVideo)
		}
		if switching {
			if restoring {
				notify("quality", "restored")
			} else {
				notify("quality", "ok")
			}
			switching, restoring = false, false
		}
		return nil
	}
	reopens := 0
	for s.ctx.Err() == nil {
		s.keyframe.Store(true)
		err := s.stream.Video(s.ctx, current, &s.keyframe, &s.drawCursor, frame, func(info string) { notify("media", info) })
		if err == restart {
			reopens = 0
			continue
		}
		if switching && !restoring && s.ctx.Err() == nil {
			current = previous
			restoring = true
			continue
		}
		// Some GPUs reject high resolutions, frame rates or bitrate. Only
		// lower the startup profile on an actual media failure, never mid-drag.
		if !sentVideo && !fallback && err != nil && s.ctx.Err() == nil &&
			(!isTransientCaptureErr(err.Error()) || reopens >= 1) {
			safe := Quality{min(current.Width, 1280), min(current.Height, 720), min(current.FPS, 30), min(current.Kbps, 6000)}
			if safe != current {
				fallback, current = true, safe
				notify("media", "首帧启动失败，正在使用兼容画质重试")
				continue
			}
		}
		// Automatically reopen capture during display mode/resolution settling or transient DXGI loss.
		if err != nil && s.ctx.Err() == nil && reopens < 8 && isTransientCaptureErr(err.Error()) {
			reopens++
			backoff := time.Duration(200+reopens*50) * time.Millisecond
			select {
			case <-time.After(backoff):
			case <-s.ctx.Done():
				return s.ctx.Err()
			}
			continue
		}
		return err
	}
	return s.ctx.Err()
}

func isTransientCaptureErr(msg string) bool {
	for _, token := range []string{
		"Desktop changed",
		"DXGI desktop duplication",
		"Find adapter",
		"Desktop texture",
		"Encoder produced no frames",
		"Access denied",
		"access lost",
	} {
		if strings.Contains(msg, token) {
			return true
		}
	}
	return false
}

func (s *session) control(ch *webrtc.DataChannel) error {
	tick := time.NewTicker(40 * time.Millisecond)
	defer tick.Stop()
	leaseDur := sessionLease()
	lastPing := time.Now()
	releasedForGap := false
	active := false
	type imeProbeReq struct {
		x, y float64
		seq  uint64
	}
	var probeMu sync.Mutex
	probeRunning := false
	var pendingProbe *imeProbeReq
	lastShape := ""
	var lastClipSeq uint32
	if s.sync.ClipboardSeq != nil {
		lastClipSeq = s.sync.ClipboardSeq()
	}
	lastClipText := ""
	clipCheckAt := time.Now()
	var staged []byte
	for {
		var b []byte
		if staged != nil {
			b, staged = staged, nil
		} else {
			select {
			case <-s.ctx.Done():
				return context.Cause(s.ctx)
			case <-tick.C:
				if ch != nil && ch.ReadyState() == webrtc.DataChannelStateOpen {
					if active && s.sync.CursorShape != nil {
						if shape := s.sync.CursorShape(); shape != "" && shape != lastShape {
							lastShape = shape
							msg, _ := json.Marshal(map[string]any{"type": "cursorShape", "shape": shape})
							_ = ch.SendText(string(msg))
						}
					}
					if s.sync.ClipboardSeq != nil && s.sync.ReadClipboard != nil && time.Since(clipCheckAt) >= 350*time.Millisecond {
						clipCheckAt = time.Now()
						if seq := s.sync.ClipboardSeq(); seq != 0 && seq != lastClipSeq {
							lastClipSeq = seq
							if txt := s.sync.ReadClipboard(); txt != "" && txt != lastClipText && len(txt) <= 6000 {
								lastClipText = txt
								msg, _ := json.Marshal(map[string]any{"type": "clipboard", "text": txt})
								_ = ch.SendText(string(msg))
							}
						}
					}
				}
			case b = <-s.packets:
			}
		}
		if s.ctx.Err() != nil {
			return context.Cause(s.ctx)
		}
		gap := time.Since(lastPing)
		if gap >= leaseDur {
			return errors.New("心跳超时，已释放键鼠并断开")
		}
		if gap >= inputSafeRelease && !releasedForGap {
			// Safely release any stuck keys/buttons during a transient stall without dropping the session!
			s.input.Release()
			releasedForGap = true
		}
		if b == nil {
			continue
		}
		var data struct {
			Type     string
			IMEProbe uint64
			X, Y     *float64
			DX, DY   *int
			Down     *bool
			Button   int
			Seq      uint64
			Quality  Quality
			Show     *bool
			Enabled  *bool
			Width    int
			Height   int
			Text     string
		}
		if json.Unmarshal(b, &data) != nil {
			return errors.New("控制消息格式错误")
		}
		switch data.Type {
		case "ping":
			lastPing = time.Now()
			releasedForGap = false
			pong, _ := json.Marshal(map[string]any{"type": "pong", "seq": data.Seq})
			if ch.BufferedAmount() > 65536 || ch.SendText(string(pong)) != nil {
				return errors.New("控制通道阻塞")
			}
		case "keyframe":
			s.keyframe.Store(true)
		case "privacy":
			if data.Enabled == nil {
				return errors.New("控制消息格式错误")
			}
			s.setPrivacy(ch, *data.Enabled)
		case "display":
			if data.Width >= 320 && data.Height >= 180 && s.disp != nil {
				adapt := s.disp.Prepare(data.Width, data.Height, s.privacyActive.Load())
				if ch != nil {
					reply, _ := json.Marshal(map[string]any{"type": "display", "exactAspect": adapt.ExactAspect, "width": adapt.Width, "height": adapt.Height})
					_ = ch.SendText(string(reply))
				}
			}
		case "activate":
			active = s.allowInput
			if active {
				s.drawCursor.Store(false)
			} else {
				s.drawCursor.Store(true)
			}
		case "cursor":
			if data.Show == nil {
				return errors.New("控制消息格式错误")
			}
			if active {
				s.drawCursor.Store(*data.Show)
			} else {
				s.drawCursor.Store(true)
			}
		case "quality":
			if !data.Quality.valid() {
				return errors.New("画质参数无效")
			}
			// Keep user's mouse/keyboard control state intact across resolution/quality changes!
			// Only release any currently held keys/buttons so nothing sticks during encoder restart.
			s.input.Release()
			select {
			case s.resize <- data.Quality:
			default:
				return errors.New("频繁切换画质，已断开")
			}
		case "pause":
			active = false
			s.drawCursor.Store(true)
			s.input.Release()
		case "release":
			s.input.Release()
		case "clipboard":
			if s.allowInput && len(data.Text) > 0 && len(data.Text) <= 6000 && s.sync.WriteClipboard != nil {
				lastClipText = data.Text
				s.sync.WriteClipboard(data.Text)
				if s.sync.ClipboardSeq != nil {
					lastClipSeq = s.sync.ClipboardSeq()
				}
			}
		case "desktop":
			if active && s.sync.ShowDesktop != nil {
				s.sync.ShowDesktop()
			}
		case "bye":
			return errors.New("主控端已断开")
		default:
			if !active {
				return errors.New("未授权的键鼠消息，已断开")
			}
			// Coalesce consecutive queued move or wheel packets from network/touch bursts
			// into a single Win32 SendInput call while strictly preserving causal FIFO order
			// of buttons, keys, and probes via `staged`.
			if data.Type == "move" {
			drainMoves:
				for {
					select {
					case next := <-s.packets:
						var peek struct {
							Type string
							X, Y *float64
						}
						if json.Unmarshal(next, &peek) == nil && peek.Type == "move" &&
							peek.X != nil && peek.Y != nil && *peek.X >= 0 && *peek.X <= 1 && *peek.Y >= 0 && *peek.Y <= 1 {
							b = next
							continue
						}
						staged = next
						break drainMoves
					default:
						break drainMoves
					}
				}
			} else if data.Type == "wheel" && data.DX != nil && data.DY != nil &&
				*data.DX >= -32767 && *data.DX <= 32767 && *data.DY >= -32767 && *data.DY <= 32767 {
				sumDX, sumDY := *data.DX, *data.DY
				merged := false
			drainWheels:
				for {
					select {
					case next := <-s.packets:
						var peek struct {
							Type   string
							DX, DY *int
						}
						if json.Unmarshal(next, &peek) == nil && peek.Type == "wheel" &&
							peek.DX != nil && peek.DY != nil &&
							*peek.DX >= -32767 && *peek.DX <= 32767 && *peek.DY >= -32767 && *peek.DY <= 32767 {
							sumDX = max(-32767, min(32767, sumDX+*peek.DX))
							sumDY = max(-32767, min(32767, sumDY+*peek.DY))
							merged = true
							continue
						}
						staged = next
						break drainWheels
					default:
						break drainWheels
					}
				}
				if merged {
					b, _ = json.Marshal(map[string]any{"type": "wheel", "dx": sumDX, "dy": sumDY})
				}
			}
			if err := s.input.Apply(b); err != nil {
				if strings.Contains(err.Error(), "Windows 暂未接受输入") || strings.Contains(err.Error(), "Windows 未接受输入") {
					if ch != nil {
						note, _ := json.Marshal(map[string]any{"type": "inputNotice", "message": err.Error()})
						_ = ch.SendText(string(note))
					}
					continue
				}
				return err
			}
			// Wake the capture pacer immediately after interactive input so window drags,
			// button clicks, and typed text hit the encoder without waiting out an idle frame period.
			if s.stream != nil {
				if nudger, ok := s.stream.(interface{ NudgeInput() }); ok {
					nudger.NudgeInput()
				}
			}
			// Optional button-up metadata keeps legacy desktop peers compatible.
			// UI Automation may wait on another application. Never block input, and
			// queue the latest probe (e.g. Tap #2 of a fast double-tap) instead of dropping it!
			if data.Type == "button" && data.IMEProbe > 0 && data.Button == 0 && data.Down != nil && !*data.Down && data.X != nil && data.Y != nil && ch != nil {
				if probe, ok := s.input.(interface{ EditableAt(float64, float64) bool }); ok {
					req := imeProbeReq{x: *data.X, y: *data.Y, seq: data.IMEProbe}
					probeMu.Lock()
					if probeRunning {
						pendingProbe = &req
						probeMu.Unlock()
					} else {
						probeRunning = true
						probeMu.Unlock()
						go func(first imeProbeReq) {
							cur := first
							for {
								select {
								case <-s.ctx.Done():
									probeMu.Lock()
									probeRunning = false
									pendingProbe = nil
									probeMu.Unlock()
									return
								case <-time.After(45 * time.Millisecond):
								}
								editable := probe.EditableAt(cur.x, cur.y)
								if s.ctx.Err() == nil && ch.ReadyState() == webrtc.DataChannelStateOpen {
									response, _ := json.Marshal(map[string]any{"type": "imeTarget", "seq": cur.seq, "editable": editable})
									_ = ch.SendText(string(response))
								}
								probeMu.Lock()
								if pendingProbe != nil && s.ctx.Err() == nil {
									cur = *pendingProbe
									pendingProbe = nil
									probeMu.Unlock()
									continue
								}
								probeRunning = false
								probeMu.Unlock()
								return
							}
						}(req)
					}
				}
			}
		}
	}
}
