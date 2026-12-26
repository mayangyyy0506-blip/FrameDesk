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
	"net/http"
	"net/netip"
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

type HandshakeResult struct {
	SDP         string
	Input       bool
	Audio       bool
	Trusted     bool
	DeviceID    string
	DeviceName  string
	DevicePub   string
	ExactAspect bool
	Privacy     bool
}

type SessionCallbacks struct {
	OnDigits func(digits string)
	OnLive   func(peerName string, canControl bool)
	OnFrame  func(annexB []byte)
	OnEnded  func(reason string)
}

type Session struct {
	ctx        context.Context
	cancel     context.CancelCauseFunc
	target     Target
	store      *trust.Store
	quality    link.Quality
	screenW    int
	screenH    int
	cb         SessionCallbacks
	pc         *webrtc.PeerConnection
	dc         *webrtc.DataChannel
	mu         sync.Mutex
	canControl bool
	controlling atomic.Bool
	liveFired  atomic.Bool
	ended      atomic.Bool
	lastPong   atomic.Int64
}

func Start(parent context.Context, target Target, store *trust.Store, quality link.Quality, screenW, screenH int, cb SessionCallbacks) (*Session, error) {
	if store == nil {
		return nil, errors.New("缺少本机身份")
	}
	ctx, cancel := context.WithCancelCause(parent)
	s := &Session{
		ctx:     ctx,
		cancel:  cancel,
		target:  target,
		store:   store,
		quality: quality,
		screenW: screenW,
		screenH: screenH,
		cb:      cb,
	}
	go s.run()
	return s, nil
}

func (s *Session) Close(reason string) {
	if reason == "" {
		reason = "已断开连接"
	}
	_ = s.SendJSON(map[string]any{"type": "bye"})
	s.cancel(errors.New(reason))
}

func (s *Session) Controlling() bool { return s.controlling.Load() }

func (s *Session) SetControl(on bool) {
	s.mu.Lock()
	can := s.canControl
	s.mu.Unlock()
	if !on {
		s.controlling.Store(false)
		_ = s.SendJSON(map[string]any{"type": "pause"})
		return
	}
	if !can {
		return
	}
	s.controlling.Store(true)
	_ = s.SendJSON(map[string]any{"type": "activate"})
}

func (s *Session) SendMove(x, y float64) {
	if !s.controlling.Load() {
		return
	}
	_ = s.SendJSON(map[string]any{"type": "move", "x": x, "y": y})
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
	_ = s.SendJSON(map[string]any{"type": "wheel", "dx": dx, "dy": dy})
}

func (s *Session) SendKey(scan int, extended, down bool) {
	if !s.controlling.Load() {
		return
	}
	_ = s.SendJSON(map[string]any{"type": "key", "scan": scan, "extended": extended, "down": down})
}

func (s *Session) SendRelease() {
	_ = s.SendJSON(map[string]any{"type": "release"})
}

func (s *Session) SendJSON(v any) error {
	s.mu.Lock()
	ch := s.dc
	s.mu.Unlock()
	if ch == nil || ch.ReadyState() != webrtc.DataChannelStateOpen {
		return nil
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return ch.SendText(string(raw))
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
	cfg.SetICETimeouts(4*time.Second, 8*time.Second, 1*time.Second)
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
	ordered := true
	dc, err := pc.CreateDataChannel("framedesk.v1", &webrtc.DataChannelInit{Ordered: &ordered})
	if err != nil {
		s.finish("无法建立控制通道")
		return
	}
	s.mu.Lock()
	s.dc = dc
	s.mu.Unlock()

	dc.OnOpen(func() {
		s.lastPong.Store(time.Now().UnixNano())
		s.maybeGoLive()
	})
	dc.OnClose(func() {
		s.finish("对方已断开共享")
	})
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		var msg struct {
			Type    string `json:"type"`
			Message string `json:"message"`
		}
		if json.Unmarshal(m.Data, &msg) != nil {
			return
		}
		switch msg.Type {
		case "pong":
			s.lastPong.Store(time.Now().UnixNano())
		case "error":
			if msg.Message != "" {
				s.finish(msg.Message)
			} else {
				s.finish("对方画面采集异常")
			}
		}
	})

	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		switch state {
		case webrtc.PeerConnectionStateClosed, webrtc.PeerConnectionStateFailed, webrtc.PeerConnectionStateDisconnected:
			s.finish("局域网连接已中断")
		}
	})

	pc.OnTrack(func(track *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		if track.Kind() != webrtc.RTPCodecTypeVideo {
			return
		}
		go s.readVideo(track)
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

	ans, err := Handshake(s.ctx, s.target, s.store, localSDP, fullFP, s.quality, false, s.screenW, s.screenH)
	if err != nil {
		s.finish(err.Error())
		return
	}
	s.mu.Lock()
	s.canControl = ans.Input
	s.mu.Unlock()
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: ans.SDP}); err != nil {
		s.finish("无法识别对方的媒体参数")
		return
	}
	if ans.DeviceName != "" {
		s.mu.Lock()
		if s.target.TrustedPeer == nil {
			s.target.TrustedPeer = &trust.Peer{Name: ans.DeviceName, PubKey: ans.DevicePub}
		}
		s.mu.Unlock()
	}

	// Heartbeat loop
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-s.ctx.Done():
			s.finish(context.Cause(s.ctx).Error())
			return
		case now := <-tick.C:
			_ = s.SendJSON(map[string]any{"type": "ping", "seq": uint64(now.UnixMicro())})
			if last := s.lastPong.Load(); last > 0 && time.Since(time.Unix(0, last)) > 3500*time.Millisecond {
				s.finish("对方没有响应")
				return
			}
		}
	}
}

func (s *Session) maybeGoLive() {
	if !s.liveFired.CompareAndSwap(false, true) {
		return
	}
	s.mu.Lock()
	can := s.canControl
	name := s.target.Endpoint()
	if s.target.TrustedPeer != nil && s.target.TrustedPeer.Name != "" {
		name = s.target.TrustedPeer.Name
	}
	s.mu.Unlock()
	if can {
		s.SetControl(true)
	}
	if s.cb.OnLive != nil {
		s.cb.OnLive(name, can)
	}
}

func (s *Session) readVideo(track *webrtc.TrackRemote) {
	var depkt codecs.H264Packet
	var au bytes.Buffer
	var lastTS uint32
	hasTS := false
	startCode := []byte{0, 0, 0, 1}

	flush := func() {
		if au.Len() == 0 {
			return
		}
		frame := append([]byte(nil), au.Bytes()...)
		au.Reset()
		if s.cb.OnFrame != nil {
			s.cb.OnFrame(frame)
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

func Handshake(ctx context.Context, target Target, store *trust.Store, sdp, sdpFP string, quality link.Quality, audio bool, screenW, screenH int) (HandshakeResult, error) {
	var certHash string
	var certMu sync.Mutex
	tr := &http.Transport{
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
	req1, err := http.NewRequestWithContext(ctx, "POST", baseURL+"/challenge", strings.NewReader("{}"))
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
