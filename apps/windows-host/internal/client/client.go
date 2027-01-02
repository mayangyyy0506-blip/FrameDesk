package client

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/netip"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"framedesk/internal/link"
	"framedesk/internal/trust"
	"github.com/pion/rtp/codecs"
	"github.com/pion/webrtc/v4"
)

type Target struct {
	Host         string
	Port         int
	Pin          string
	TrustedPeer  *trust.Peer
	RequestTrust bool
}

func (t Target) IsTrusted() bool { return t.TrustedPeer != nil }
func (t Target) Endpoint() string {
	if t.Port == link.Port {
		return t.Host
	}
	return fmt.Sprintf("%s:%d", t.Host, t.Port)
}

// NativeQuality computes a crisp native-resolution quality matching the local
// monitor (capped at 4K 60fps) so remote screens are never unnecessarily shrunk to 1080p.
func NativeQuality(screenW, screenH int) link.Quality {
	w, h := screenW, screenH
	if w < 640 || h < 360 {
		w, h = 1920, 1080
	}
	if w > 3840 || h > 2160 {
		scale := math.Min(3840.0/float64(w), 2160.0/float64(h))
		w = int(math.Round(float64(w)*scale)) &^ 1
		h = int(math.Round(float64(h)*scale)) &^ 1
	}
	w &^= 1
	h &^= 1
	pixels := w * h
	kbps := 22000
	switch {
	case pixels >= 3840*2000:
		kbps = 48000
	case pixels >= 2500*1300:
		kbps = 36000
	}
	return link.Quality{Width: w, Height: h, FPS: 60, Kbps: kbps}
}

func ParseEndpoint(raw string, allowLoopback bool) (host string, port int, err error) {
	s := strings.TrimSpace(raw)
	if idx := strings.IndexByte(s, '#'); idx >= 0 {
		s = strings.TrimSpace(s[:idx])
	}
	hostPart, portPart, hasPort := strings.Cut(s, ":")
	addr, err := netip.ParseAddr(strings.TrimSpace(hostPart))
	if err != nil || !addr.Is4() || (!addr.IsPrivate() && !(allowLoopback && addr.IsLoopback())) {
		return "", 0, errors.New("请输入对方显示的局域网 IPv4 地址")
	}
	port = link.Port
	if hasPort {
		p, e := strconv.Atoi(strings.TrimSpace(portPart))
		if e != nil || p < 1024 || p > 65535 {
			return "", 0, errors.New("端口号无效")
		}
		port = p
	}
	return addr.String(), port, nil
}

func ParseInvite(address, code string, allowLoopback bool) (Target, error) {
	rawAddr := strings.TrimSpace(address)
	rawCode := strings.TrimSpace(code)
	if a, c, ok := strings.Cut(rawAddr, "#"); ok {
		rawAddr = a
		rawCode = c
	}
	host, port, err := ParseEndpoint(rawAddr, allowLoopback)
	if err != nil {
		return Target{}, err
	}
	var clean strings.Builder
	for _, r := range strings.ToLower(rawCode) {
		if r == ' ' || r == '\t' || r == '-' || r == '\r' || r == '\n' {
			continue
		}
		if (r >= '0' && r <= '9') || (r >= 'a' && r <= 'f') {
			clean.WriteRune(r)
		} else {
			return Target{}, errors.New("配对码应为 20 位或 64 位十六进制字符")
		}
	}
	pin := clean.String()
	if len(pin) != 20 && len(pin) != 64 {
		return Target{}, errors.New("配对码应为 20 位或 64 位十六进制字符")
	}
	return Target{Host: host, Port: port, Pin: pin}, nil
}

// PointerPosition maps canvas pixel coordinates (top-left origin) to normalized
// remote coordinates (0..1, 0..1), matching both aspect-fit and aspect-fill.
func PointerPosition(px, py, canvasW, canvasH, frameW, frameH float64, dragging, fill bool) (u, v float64, ok bool) {
	if canvasW <= 0 || canvasH <= 0 || frameW <= 0 || frameH <= 0 {
		return 0, 0, false
	}
	fit := math.Min(canvasW/frameW, canvasH/frameH)
	if fill {
		fit = math.Max(canvasW/frameW, canvasH/frameH)
	}
	w, h := frameW*fit, frameH*fit
	u = (px-canvasW*0.5)/w + 0.5
	v = (py-canvasH*0.5)/h + 0.5
	if math.IsNaN(u) || math.IsNaN(v) || math.IsInf(u, 0) || math.IsInf(v, 0) {
		return 0, 0, false
	}
	if !dragging && (u < 0 || v < 0 || u > 1 || v > 1) {
		return 0, 0, false
	}
	u = math.Min(1, math.Max(0, u))
	v = math.Min(1, math.Max(0, v))
	return u, v, true
}

// NormalizeWheelDelta preserves exact 120-unit detents from notched physical
// mouse wheels while linearizing high-velocity spikes from Windows Precision
// Touchpads (sub-detent deltas where delta%120 != 0) so remote text scrolls 1:1.
func NormalizeWheelDelta(delta int) int {
	if delta == 0 || delta%120 == 0 {
		return delta
	}
	sign := 1
	mag := delta
	if mag < 0 {
		sign = -1
		mag = -mag
	}
	if mag <= 36 {
		return delta
	}
	compressed := 36.0 + math.Pow(float64(mag-36), 0.75)*1.4
	return sign * int(math.Round(compressed))
}

type HandshakeResult struct {
	SDP               string
	Input             bool
	Audio             bool
	Trusted           bool
	DeviceID          string
	DeviceName        string
	DevicePub         string
	ExactAspect       bool
	CoalescedDisplays int
	PrivacyActive     bool
	PrivacyNote       string
}

type SessionCallbacks struct {
	OnDigits      func(digits string)
	OnLive        func(peerName string, canControl bool)
	OnFrame       func(annexB []byte)
	PresentFrame  func(annexB []byte) (bool, error)
	OnAudioOpus   func(opus []byte)
	OnAudioPCM    func(pcm []byte)
	OnCursorShape func(shape string)
	OnClipboard   func(text string)
	OnMetaChange  func()
	OnNotice      func(text string)
	OnEnded       func(reason string)
}

type Session struct {
	ctx           context.Context
	cancel        context.CancelCauseFunc
	target        Target
	store         *trust.Store
	quality       link.Quality
	screenW       int
	screenH       int
	cb            SessionCallbacks
	pc            *webrtc.PeerConnection
	dc            *webrtc.DataChannel
	mu            sync.Mutex
	peerName      string
	canControl    bool
	canHear       bool
	privacyActive bool
	exactAspect   bool
	mediaInfo     string
	controlling   atomic.Bool
	liveFired     atomic.Bool
	channelOpen   atomic.Bool
	lastFrame     atomic.Int64
	ended         atomic.Bool
	userClosed    atomic.Bool
	peerStopped   atomic.Bool
	lastPong      atomic.Int64
}

func Start(parent context.Context, target Target, store *trust.Store, quality link.Quality, screenW, screenH int, cb SessionCallbacks) (*Session, error) {
	if store == nil {
		return nil, errors.New("缺少本机身份")
	}
	ctx, cancel := context.WithCancelCause(parent)
	s := &Session{
		ctx:         ctx,
		cancel:      cancel,
		target:      target,
		store:       store,
		quality:     quality,
		screenW:     screenW,
		screenH:     screenH,
		cb:          cb,
		exactAspect: true,
	}
	go s.run()
	return s, nil
}

func (s *Session) Close(reason string) {
	if reason == "" {
		reason = "已断开连接"
	}
	s.userClosed.Store(true)
	_ = s.SendJSON(map[string]any{"type": "bye"})
	s.cancel(errors.New(reason))
}

func (s *Session) UserClosed() bool  { return s.userClosed.Load() }
func (s *Session) PeerStopped() bool { return s.peerStopped.Load() }

func (s *Session) RequestKeyframe() {
	_ = s.SendJSON(map[string]any{"type": "keyframe"})
}

func (s *Session) Controlling() bool { return s.controlling.Load() }

func (s *Session) CanControl() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.canControl
}

func (s *Session) CanHear() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.canHear
}

func (s *Session) PrivacyActive() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.privacyActive
}

func (s *Session) Quality() link.Quality {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.quality
}

func (s *Session) PeerName() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.peerName != "" {
		return s.peerName
	}
	return s.target.Endpoint()
}

func (s *Session) MediaInfo() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.mediaInfo
}

func (s *Session) SetControl(on bool) {
	s.mu.Lock()
	can := s.canControl
	s.mu.Unlock()
	if !on {
		s.controlling.Store(false)
		_ = s.SendJSON(map[string]any{"type": "pause"})
		if s.cb.OnMetaChange != nil {
			s.cb.OnMetaChange()
		}
		return
	}
	if !can {
		return
	}
	s.controlling.Store(true)
	_ = s.SendJSON(map[string]any{"type": "activate"})
	if s.cb.OnMetaChange != nil {
		s.cb.OnMetaChange()
	}
}

// SetQuality changes remote encoding quality without ever disabling user mouse/keyboard control.
func (s *Session) SetQuality(q link.Quality) {
	s.mu.Lock()
	s.quality = q
	s.mu.Unlock()
	_ = s.SendJSON(map[string]any{
		"type": "quality",
		"quality": map[string]int{
			"Width":  q.Width,
			"Height": q.Height,
			"FPS":    q.FPS,
			"Kbps":   q.Kbps,
		},
	})
	if s.cb.OnMetaChange != nil {
		s.cb.OnMetaChange()
	}
}

func (s *Session) SetPrivacy(on bool) {
	_ = s.SendJSON(map[string]any{"type": "privacy", "enabled": on})
}

func (s *Session) SetRelativeCursor(locked bool) {
	if !s.controlling.Load() {
		return
	}
	_ = s.SendJSON(map[string]any{"type": "cursor", "show": locked})
}

func (s *Session) SendMove(x, y float64) {
	if !s.controlling.Load() {
		return
	}
	var buf [96]byte
	b := append(buf[:0], `{"type":"move","x":`...)
	b = strconv.AppendFloat(b, math.Round(x*100000)/100000, 'f', -1, 64)
	b = append(b, `,"y":`...)
	b = strconv.AppendFloat(b, math.Round(y*100000)/100000, 'f', -1, 64)
	b = append(b, '}')
	_ = s.sendRawText(string(b))
}

func (s *Session) SendRelative(dx, dy int) {
	if !s.controlling.Load() || (dx == 0 && dy == 0) {
		return
	}
	var buf [96]byte
	b := append(buf[:0], `{"type":"relative","dx":`...)
	b = strconv.AppendInt(b, int64(dx), 10)
	b = append(b, `,"dy":`...)
	b = strconv.AppendInt(b, int64(dy), 10)
	b = append(b, '}')
	_ = s.sendRawText(string(b))
}

func (s *Session) SendButton(button int, down bool, x, y float64, hasPos bool) {
	if !s.controlling.Load() {
		return
	}
	pkt := map[string]any{"type": "button", "button": button, "down": down}
	if hasPos {
		pkt["x"] = x
		pkt["y"] = y
	}
	_ = s.SendJSON(pkt)
}

func (s *Session) SendWheel(dx, dy int) {
	if !s.controlling.Load() {
		return
	}
	var buf [96]byte
	b := append(buf[:0], `{"type":"wheel","dx":`...)
	b = strconv.AppendInt(b, int64(dx), 10)
	b = append(b, `,"dy":`...)
	b = strconv.AppendInt(b, int64(dy), 10)
	b = append(b, '}')
	_ = s.sendRawText(string(b))
}

func (s *Session) SendKey(scan int, extended, down bool) {
	if !s.controlling.Load() {
		return
	}
	_ = s.SendJSON(map[string]any{"type": "key", "scan": scan, "extended": extended, "down": down})
}

func (s *Session) SendKeyChord(codes ...int) {
	if !s.controlling.Load() {
		return
	}
	s.SendRelease()
	for _, c := range codes {
		s.SendKey(c&0xff, c&0x100 != 0, true)
	}
	for i := len(codes) - 1; i >= 0; i-- {
		c := codes[i]
		s.SendKey(c&0xff, c&0x100 != 0, false)
	}
}

func (s *Session) SendRelease() {
	_ = s.SendJSON(map[string]any{"type": "release"})
}

func (s *Session) SendClipboard(text string) {
	if len(text) == 0 || len(text) > 6000 {
		return
	}
	_ = s.SendJSON(map[string]any{"type": "clipboard", "text": text})
}

func (s *Session) BufferedAmount() uint64 {
	s.mu.Lock()
	ch := s.dc
	s.mu.Unlock()
	if ch == nil || ch.ReadyState() != webrtc.DataChannelStateOpen {
		return 0
	}
	return ch.BufferedAmount()
}

func (s *Session) sendRawText(raw string) error {
	s.mu.Lock()
	ch := s.dc
	s.mu.Unlock()
	if ch == nil || ch.ReadyState() != webrtc.DataChannelStateOpen {
		return nil
	}
	return ch.SendText(raw)
}

func (s *Session) SendJSON(v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return s.sendRawText(string(raw))
}

func (s *Session) finish(reason string) {
	if !s.ended.CompareAndSwap(false, true) {
		return
	}
	s.controlling.Store(false)
	s.cancel(errors.New(reason))
	s.mu.Lock()
	pc := s.pc
	s.pc = nil
	s.dc = nil
	s.mu.Unlock()
	if pc != nil {
		_ = pc.Close()
	}
	if s.cb.OnEnded != nil {
		s.cb.OnEnded(reason)
	}
}

func (s *Session) run() {
	var cfg webrtc.SettingEngine
	cfg.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	cfg.SetICETimeouts(8*time.Second, 15*time.Second, 2*time.Second)
	if addr, err := netip.ParseAddr(s.target.Host); err == nil && addr.IsLoopback() {
		cfg.SetIncludeLoopbackCandidate(true)
	}
	var me webrtc.MediaEngine
	_ = me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeH264,
			ClockRate:   90000,
			SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f",
		},
		PayloadType: 96,
	}, webrtc.RTPCodecTypeVideo)
	_ = me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeOpus,
			ClockRate:   48000,
			Channels:    2,
			SDPFmtpLine: "minptime=10;useinbandfec=1;stereo=1",
		},
		PayloadType: 111,
	}, webrtc.RTPCodecTypeAudio)
	api := webrtc.NewAPI(webrtc.WithSettingEngine(cfg), webrtc.WithMediaEngine(&me))
	pc, err := api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		s.finish("WebRTC 初始化失败")
		return
	}
	s.mu.Lock()
	s.pc = pc
	s.mu.Unlock()

	if _, err := pc.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly}); err != nil {
		s.finish("无法创建视频接收通道")
		return
	}
	if _, err := pc.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly}); err != nil {
		s.finish("无法创建音频接收通道")
		return
	}
	ordered := true
	dc, err := pc.CreateDataChannel("framedesk.v1", &webrtc.DataChannelInit{Ordered: &ordered})
	if err != nil {
		s.finish("无法建立控制通道")
		return
	}
	s.mu.Lock()
	s.dc = dc
	s.mu.Unlock()

	// Accept optional unordered audio DataChannel (used by MacHost ScreenCaptureKit audio).
	pc.OnDataChannel(func(remoteDC *webrtc.DataChannel) {
		if remoteDC.Label() != "framedesk.audio.v1" {
			return
		}
		remoteDC.OnMessage(func(m webrtc.DataChannelMessage) {
			if !m.IsString && len(m.Data) > 4 && s.cb.OnAudioPCM != nil {
				s.cb.OnAudioPCM(m.Data)
			}
		})
	})

	dc.OnOpen(func() {
		s.lastPong.Store(time.Now().UnixNano())
		s.channelOpen.Store(true)
		s.RequestKeyframe()
		s.maybeGoLive()
	})
	dc.OnClose(func() {
		s.finish("对方已断开共享")
	})
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		var msg struct {
			Type        string `json:"type"`
			Message     string `json:"message"`
			Shape       string `json:"shape"`
			Text        string `json:"text"`
			Enabled     *bool  `json:"enabled"`
			ExactAspect *bool  `json:"exactAspect"`
		}
		if json.Unmarshal(m.Data, &msg) != nil {
			return
		}
		switch msg.Type {
		case "pong":
			s.lastPong.Store(time.Now().UnixNano())
		case "cursorShape":
			if msg.Shape != "" && s.cb.OnCursorShape != nil {
				s.cb.OnCursorShape(msg.Shape)
			}
		case "clipboard":
			if len(msg.Text) > 0 && len(msg.Text) <= 6000 && s.cb.OnClipboard != nil {
				s.cb.OnClipboard(msg.Text)
			}
		case "media":
			s.mu.Lock()
			s.mediaInfo = msg.Message
			s.mu.Unlock()
			if s.cb.OnMetaChange != nil {
				s.cb.OnMetaChange()
			}
		case "privacy":
			if msg.Enabled != nil {
				s.mu.Lock()
				s.privacyActive = *msg.Enabled
				s.mu.Unlock()
				if s.cb.OnMetaChange != nil {
					s.cb.OnMetaChange()
				}
			}
			if msg.Message != "" && s.cb.OnNotice != nil {
				s.cb.OnNotice(msg.Message)
			}
		case "display":
			if msg.ExactAspect != nil {
				s.mu.Lock()
				s.exactAspect = *msg.ExactAspect
				s.mu.Unlock()
				if s.cb.OnMetaChange != nil {
					s.cb.OnMetaChange()
				}
			}
		case "quality":
			if msg.Message == "restored" && s.cb.OnNotice != nil {
				s.cb.OnNotice("目标画质无法启动，已自动恢复原画质")
			}
		case "inputNotice":
			if msg.Message != "" && s.cb.OnNotice != nil {
				s.cb.OnNotice(msg.Message)
			}
		case "audioError":
			s.mu.Lock()
			s.canHear = false
			s.mu.Unlock()
			if s.cb.OnMetaChange != nil {
				s.cb.OnMetaChange()
			}
		case "bye":
			s.peerStopped.Store(true)
			s.finish("对方已主动停止共享")
		case "error":
			if msg.Message != "" {
				s.finish(msg.Message)
			} else {
				s.finish("对方画面采集异常")
			}
		}
	})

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
					s.finish("局域网连接已中断")
				})
			}
		case webrtc.PeerConnectionStateClosed, webrtc.PeerConnectionStateFailed:
			if discTimer != nil {
				discTimer.Stop()
				discTimer = nil
			}
			s.finish("局域网连接已中断")
		}
		discMu.Unlock()
	})

	pc.OnTrack(func(track *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		switch track.Kind() {
		case webrtc.RTPCodecTypeVideo:
			go s.readVideo(track)
		case webrtc.RTPCodecTypeAudio:
			go s.readAudio(track)
		}
	})

	offer, err := pc.CreateOffer(nil)
	if err != nil {
		s.finish("无法准备连接")
		return
	}
	complete := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(offer); err != nil {
		s.finish("协商初始化失败")
		return
	}
	select {
	case <-complete:
	case <-time.After(8 * time.Second):
		s.finish("收集局域网地址超时")
		return
	case <-s.ctx.Done():
		s.finish(context.Cause(s.ctx).Error())
		return
	}

	localSDP := pc.LocalDescription().SDP
	digits, fullFP, err := extractFingerprint(localSDP)
	if err != nil {
		s.finish("无法核对本机证书")
		return
	}
	if s.cb.OnDigits != nil {
		s.cb.OnDigits(digits)
	}

	ans, err := Handshake(s.ctx, s.target, s.store, localSDP, fullFP, s.quality, true, s.screenW, s.screenH)
	if err != nil {
		s.finish(err.Error())
		return
	}
	s.mu.Lock()
	s.canControl = ans.Input
	s.canHear = ans.Audio
	s.privacyActive = ans.PrivacyActive
	s.exactAspect = ans.ExactAspect
	if ans.DeviceName != "" {
		s.peerName = ans.DeviceName
		if s.target.TrustedPeer == nil {
			s.target.TrustedPeer = &trust.Peer{Name: ans.DeviceName, PubKey: ans.DevicePub}
		}
	}
	s.mu.Unlock()
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: ans.SDP}); err != nil {
		s.finish("无法识别对方的媒体参数")
		return
	}

	// Heartbeat loop (15s tolerance for smooth Virtual Desktop / Space residency)
	opening := time.Now()
	var firstOpen, requested time.Time
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-s.ctx.Done():
			s.finish(context.Cause(s.ctx).Error())
			return
		case now := <-tick.C:
			if !s.channelOpen.Load() {
				if now.Sub(opening) > 10*time.Second {
					s.finish("控制通道建立超时，请检查局域网 UDP 与防火墙")
					return
				}
				continue
			}
			if firstOpen.IsZero() {
				firstOpen = now
			}
			last := firstOpen
			if ns := s.lastFrame.Load(); ns != 0 {
				last = time.Unix(0, ns)
			}
			stall := now.Sub(last)
			if s.expectsVideo() && stall > 8*time.Second {
				s.finish("未收到可显示的画面，请检查被控端屏幕采集")
				return
			}
			if s.expectsVideo() && (stall > time.Second || !s.liveFired.Load()) && now.Sub(requested) >= 500*time.Millisecond {
				s.RequestKeyframe()
				requested = now
			}
			_ = s.SendJSON(map[string]any{"type": "ping", "seq": uint64(now.UnixMicro())})
			if last := s.lastPong.Load(); last > 0 && time.Since(time.Unix(0, last)) > 15*time.Second {
				s.finish("对方没有响应")
				return
			}
		}
	}
}

// A control-only consumer (e.g. a headless peer) has no presenter.
func (s *Session) expectsVideo() bool { return s.cb.PresentFrame != nil || s.cb.OnFrame != nil }

func (s *Session) maybeGoLive() {
	if !s.channelOpen.Load() || (s.expectsVideo() && s.lastFrame.Load() == 0) || s.ctx.Err() != nil || !s.liveFired.CompareAndSwap(false, true) {
		return
	}
	s.mu.Lock()
	can := s.canControl
	name := s.peerName
	if name == "" {
		name = s.target.Endpoint()
	}
	s.mu.Unlock()
	if can {
		s.SetControl(true)
	}
	if s.cb.OnLive != nil {
		s.cb.OnLive(name, can)
	}
}

func (s *Session) readAudio(track *webrtc.TrackRemote) {
	for s.ctx.Err() == nil {
		pkt, _, err := track.ReadRTP()
		if err != nil {
			return
		}
		if len(pkt.Payload) > 0 && s.cb.OnAudioOpus != nil {
			s.cb.OnAudioOpus(pkt.Payload)
		}
	}
}

var videoFramePool = sync.Pool{
	New: func() any {
		b := make([]byte, 0, 256*1024)
		return &b
	},
}

func (s *Session) readVideo(track *webrtc.TrackRemote) {
	var depkt codecs.H264Packet
	var au bytes.Buffer
	var lastTS uint32
	hasTS := false
	startCode := []byte{0, 0, 0, 1}

	frames := make(chan *[]byte, 24)
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		defer wg.Done()
		for bufPtr := range frames {
			frame := *bufPtr
			if s.ctx.Err() == nil {
				if s.cb.PresentFrame != nil {
					presented, err := s.cb.PresentFrame(frame)
					if err != nil {
						s.cancel(fmt.Errorf("Windows 画面解码失败：%w", err))
					} else if presented {
						s.lastFrame.Store(time.Now().UnixNano())
						s.maybeGoLive()
					}
				} else if s.cb.OnFrame != nil {
					s.cb.OnFrame(frame)
					s.lastFrame.Store(time.Now().UnixNano())
					s.maybeGoLive()
				}
			}
			*bufPtr = frame[:0]
			videoFramePool.Put(bufPtr)
		}
	}()
	defer func() {
		close(frames)
		wg.Wait()
	}()

	flush := func() {
		if au.Len() == 0 {
			return
		}
		bufPtr := videoFramePool.Get().(*[]byte)
		*bufPtr = append((*bufPtr)[:0], au.Bytes()...)
		au.Reset()
		select {
		case frames <- bufPtr:
		case <-s.ctx.Done():
			*bufPtr = (*bufPtr)[:0]
			videoFramePool.Put(bufPtr)
		}
	}

	for s.ctx.Err() == nil {
		pkt, _, err := track.ReadRTP()
		if err != nil {
			return
		}
		if hasTS && pkt.Timestamp != lastTS {
			flush()
		}
		lastTS = pkt.Timestamp
		hasTS = true
		payload, err := depkt.Unmarshal(pkt.Payload)
		if err != nil || len(payload) == 0 {
			continue
		}
		if !bytes.HasPrefix(payload, startCode) && !bytes.HasPrefix(payload, []byte{0, 0, 1}) {
			au.Write(startCode)
		}
		au.Write(payload)
		if pkt.Marker {
			flush()
		}
	}
}

func extractFingerprint(sdp string) (digits, full string, err error) {
	var fp string
	for _, l := range strings.Split(sdp, "\n") {
		l = strings.TrimSpace(l)
		if !strings.HasPrefix(l, "a=fingerprint:") {
			continue
		}
		f := strings.Fields(l)
		if len(f) != 2 || !strings.EqualFold(f[0], "a=fingerprint:sha-256") {
			return "", "", errors.New("bad fingerprint")
		}
		sum := strings.ToUpper(strings.ReplaceAll(f[1], ":", ""))
		if b, e := hex.DecodeString(sum); e != nil || len(b) != 32 || (fp != "" && fp != sum) {
			return "", "", errors.New("mismatch")
		}
		fp = sum
	}
	if fp == "" {
		return "", "", errors.New("missing")
	}
	return strings.Join([]string{fp[:4], fp[4:8], fp[8:12], fp[12:16]}, " "), fp, nil
}

func isRetryableHandshakeErr(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "未能连接") ||
		strings.Contains(msg, "连接已中断") ||
		strings.Contains(msg, "活跃连接")
}

func Handshake(ctx context.Context, target Target, store *trust.Store, sdp, sdpFP string, quality link.Quality, audio bool, screenW, screenH int) (HandshakeResult, error) {
	var lastErr error
	for attempt := 0; attempt < 3; attempt++ {
		if attempt > 0 {
			backoff := time.Duration(350*attempt) * time.Millisecond
			select {
			case <-time.After(backoff):
			case <-ctx.Done():
				return HandshakeResult{}, ctx.Err()
			}
		}
		res, err := handshakeOnce(ctx, target, store, sdp, sdpFP, quality, audio, screenW, screenH)
		if err == nil {
			return res, nil
		}
		lastErr = err
		if !isRetryableHandshakeErr(err) {
			return HandshakeResult{}, err
		}
	}
	return HandshakeResult{}, lastErr
}

func handshakeOnce(ctx context.Context, target Target, store *trust.Store, sdp, sdpFP string, quality link.Quality, audio bool, screenW, screenH int) (HandshakeResult, error) {
	var certHash string
	var certMu sync.Mutex
	tr := &http.Transport{
		DisableKeepAlives:   true,
		DialContext:         (&net.Dialer{Timeout: 3 * time.Second}).DialContext,
		TLSHandshakeTimeout: 4 * time.Second,
		TLSClientConfig: &tls.Config{
			MinVersion:         tls.VersionTLS13,
			InsecureSkipVerify: true, // Pinning enforced explicitly in VerifyPeerCertificate + Ed25519 challenge!
			VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
				if len(rawCerts) == 0 {
					return errors.New("missing server cert")
				}
				sum := sha256.Sum256(rawCerts[0])
				h := hex.EncodeToString(sum[:])
				if !target.IsTrusted() && !strings.HasPrefix(h, target.Pin) {
					return errors.New("配对码与主机不符，请重新核对邀请")
				}
				certMu.Lock()
				if certHash != "" && certHash != h {
					certMu.Unlock()
					return errors.New("设备身份验证失败，连接已拦截")
				}
				certHash = h
				certMu.Unlock()
				return nil
			},
		},
	}
	defer tr.CloseIdleConnections()
	hc := &http.Client{Transport: tr, Timeout: 60 * time.Second}
	baseURL := fmt.Sprintf("https://%s:%d", target.Host, target.Port)

	// Step 1: POST /challenge
	probe, cancelProbe := context.WithTimeout(ctx, 5*time.Second)
	defer cancelProbe()
	req1, err := http.NewRequestWithContext(probe, "POST", baseURL+"/challenge", strings.NewReader("{}"))
	if err != nil {
		return HandshakeResult{}, err
	}
	req1.Header.Set("Content-Type", "application/json")
	resp1, err := hc.Do(req1)
	if err != nil {
		if strings.Contains(err.Error(), "配对码") || strings.Contains(err.Error(), "身份验证") {
			return HandshakeResult{}, err
		}
		return HandshakeResult{}, errors.New("未能连接对方设备，请检查局域网、防火墙或地址是否变更")
	}
	body1, _ := io.ReadAll(io.LimitReader(resp1.Body, 64<<10))
	resp1.Body.Close()
	if resp1.StatusCode != 200 {
		return HandshakeResult{}, errors.New("无法识别被控端的响应")
	}
	var ch struct {
		Nonce      string
		DeviceID   string
		DeviceName string
		DevicePub  string
		Sig        string
	}
	if json.Unmarshal(body1, &ch) != nil || len(ch.Nonce) != 64 {
		return HandshakeResult{}, errors.New("无法识别被控端的响应")
	}
	certMu.Lock()
	pinnedHash := certHash
	certMu.Unlock()
	if target.IsTrusted() && !strings.EqualFold(ch.DevicePub, target.TrustedPeer.PubKey) {
		return HandshakeResult{}, errors.New("设备身份验证失败，连接已拦截")
	}
	if !trust.VerifyHostChallenge(ch.DevicePub, ch.Nonce, pinnedHash, ch.Sig) {
		return HandshakeResult{}, errors.New("设备身份验证失败，连接已拦截")
	}

	// Step 2: POST /pair
	mode := "invite"
	reqTrust := target.RequestTrust
	if target.IsTrusted() {
		mode = "trusted"
		reqTrust = true
	}
	sig := store.SignClientPair(ch.Nonce, pinnedHash, sdpFP)
	privacy := true
	payload := map[string]any{
		"Version":      2,
		"Mode":         mode,
		"Nonce":        ch.Nonce,
		"SDP":          sdp,
		"Quality":      quality,
		"Audio":        audio,
		"DeviceName":   store.DeviceName(),
		"DevicePub":    store.PublicKeyHex(),
		"Signature":    sig,
		"Trust":        reqTrust,
		"ScreenWidth":  screenW,
		"ScreenHeight": screenH,
		"Privacy":      privacy,
	}
	raw, _ := json.Marshal(payload)
	req2, err := http.NewRequestWithContext(ctx, "POST", baseURL+"/pair", bytes.NewReader(raw))
	if err != nil {
		return HandshakeResult{}, err
	}
	req2.Header.Set("Content-Type", "application/json")
	resp2, err := hc.Do(req2)
	if err != nil {
		return HandshakeResult{}, errors.New("连接已中断，请重试")
	}
	body2, _ := io.ReadAll(io.LimitReader(resp2.Body, 128<<10))
	resp2.Body.Close()

	switch resp2.StatusCode {
	case 200:
		var ans HandshakeResult
		if json.Unmarshal(body2, &ans) != nil || ans.SDP == "" {
			return HandshakeResult{}, errors.New("无法识别被控端的响应")
		}
		if ans.Trusted && reqTrust {
			_ = store.Trust(trust.Peer{
				PubKey:     ans.DevicePub,
				Name:       ans.DeviceName,
				AllowInput: true,
				AllowAudio: true,
				Mutual:     true,
				LastAddr:   target.Endpoint(),
			})
		} else if target.IsTrusted() {
			_ = store.Touch(ans.DevicePub, ans.DeviceName, target.Endpoint())
		}
		return ans, nil
	case 403:
		var er struct{ Error string }
		_ = json.Unmarshal(body2, &er)
		switch er.Error {
		case "untrusted":
			return HandshakeResult{}, errors.New("对方已取消对本机的信任，请重新输入控制码配对")
		case "invite_closed":
			return HandshakeResult{}, errors.New("对方未开启配对控制码，请先在对方点击“生成本机控制码”")
		default:
			return HandshakeResult{}, errors.New("对方未批准本次连接，或控制码已过期")
		}
	case 409:
		return HandshakeResult{}, errors.New("对方当前已有活跃连接，请先断开后再试")
	case 422:
		return HandshakeResult{}, errors.New("对方无法协商当前画面设置")
	default:
		return HandshakeResult{}, errors.New("无法识别被控端的响应")
	}
}
