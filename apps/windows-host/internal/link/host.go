package link

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"framedesk/internal/display"
	"framedesk/internal/trust"
	"github.com/pion/ice/v4"
	"github.com/pion/webrtc/v4"
)

const Port = 47988

type Quality struct{ Width, Height, FPS, Kbps int }

func (q Quality) valid() bool {
	return q.Width >= 320 && q.Height >= 180 && q.Width <= 16384 && q.Height <= 16384 && int64(q.Width)*int64(q.Height) <= 67108864 && q.FPS >= 1 && q.FPS <= 240 && q.Kbps >= 250 && q.Kbps <= 500000
}

type challengeResponse struct {
	Nonce      string
	DeviceID   string
	DeviceName string
	DevicePub  string
	Sig        string
	CertHash   string
	RoomID     string
	RelayURL   string          `json:",omitempty"`
	TurnURL    string          `json:",omitempty"`
	TurnUser   string          `json:",omitempty"`
	TurnPass   string          `json:",omitempty"`
	IceServers []IceServerJSON `json:",omitempty"`
}

type offer struct {
	Version      int
	Mode         string // "invite" or "trusted"
	Nonce        string
	SDP          string
	Quality      Quality
	Audio        bool
	DeviceName   string
	DevicePub    string
	Signature    string
	Trust        bool
	ScreenWidth  int
	ScreenHeight int
	Privacy      *bool
	HideCursor   bool
	WANRetry     bool
}

type answer struct {
	SDP               string
	SessionID         string `json:",omitempty"`
	Input             bool
	Audio             bool
	Trusted           bool
	DeviceID          string
	DeviceName        string
	DevicePub         string
	ExactAspect       bool
	CoalescedDisplays int
	HasVirtualDisplay bool
	PrivacyActive     bool
	PrivacyNote       string
}

type ApprovalRequest struct {
	PeerIP       string
	PeerName     string
	PeerID       string
	Digits       string
	RequestTrust bool
}

type ApprovalResult struct {
	Input bool
	Audio bool
	Trust bool
	OK    bool
}

type Input interface {
	Apply([]byte) error
	Release()
}
type Media interface {
	Video(context.Context, Quality, *atomic.Bool, *atomic.Bool, func([]byte, time.Duration) error, func(string)) error
	Audio(context.Context, func([]byte, time.Duration) error) error
}
type UI struct {
	Approve        func(ApprovalRequest) ApprovalResult
	Connected      func(info string)
	SessionEnded   func(reason string)
	TrustedChanged func()
}

type DeskSync struct {
	CursorShape    func() string
	ClipboardSeq   func() uint32
	ReadClipboard  func() string
	WriteClipboard func(string)
	KeepAwake      func(bool)
	ShowDesktop    func()
}

type Host struct {
	addr     netip.Addr
	prefix   netip.Prefix
	listener net.Listener
	store    *trust.Store
	certHash string
	ctx      context.Context
	cancel   context.CancelCauseFunc
	ui       UI
	input    Input
	stream   Media
	disp     display.Controller
	sync     DeskSync
	extBusy  func() bool

	mu            sync.Mutex
	running       sync.WaitGroup
	shutting      bool
	inviteUntil   time.Time
	nonces        map[string]time.Time
	sessionBusy   bool
	sessionStop   context.CancelCauseFunc
	activePeerPub string
	activeSession *session
	activeSessID  string
	relay              RelayConfig
	relayStop          context.CancelFunc
	turnCache          []IceServerJSON
	turnCacheAt        time.Time
	iceTCPLn           net.Listener
	iceTCPMux          ice.TCPMux
	iceTCPPort         int
	discoveredPublicIP string
	mappedExtTCPPort   int
}

func (h *Host) SetDisplay(d display.Controller) { h.disp = d }
func (h *Host) SetDeskSync(s DeskSync)          { h.sync = s }
func (h *Host) SetExternalBusy(fn func() bool)  { h.extBusy = fn }
func (h *Host) Active() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.sessionBusy
}

func Addresses() []string {
	var list []string
	for _, p := range interfaces() {
		list = append(list, p.Addr().String())
	}
	return list
}

func interfaces() []netip.Prefix {
	var result []netip.Prefix
	faces, _ := net.Interfaces()
	for _, f := range faces {
		if f.Flags&net.FlagUp == 0 || f.Flags&(net.FlagPointToPoint|net.FlagLoopback) != 0 {
			continue
		}
		lname := strings.ToLower(f.Name)
		if strings.Contains(lname, "wintun") || strings.Contains(lname, "clash") || strings.Contains(lname, "mihomo") ||
			strings.Contains(lname, "sing-box") || strings.Contains(lname, "utun") || strings.Contains(lname, "tailscale") {
			continue
		}
		addrs, _ := f.Addrs()
		for _, a := range addrs {
			p, e := netip.ParsePrefix(a.String())
			if e == nil && p.Addr().Is4() && p.Addr().IsPrivate() {
				b := p.Addr().As4()
				if b[0] == 198 && (b[1] == 18 || b[1] == 19) {
					continue
				}
				result = append(result, p)
			}
		}
	}
	return result
}

func Listen(ip string, store *trust.Store, ui UI, input Input, stream Media) (*Host, error) {
	for _, p := range interfaces() {
		if p.Addr().String() == ip {
			return listen(p, Port, store, ui, input, stream)
		}
	}
	return nil, errors.New("请选择已连接的局域网 IPv4 地址")
}

// ListenLoopback is for automated local integration tests (Win-to-Win peer testing).
func ListenLoopback(store *trust.Store, ui UI, input Input, stream Media) (*Host, error) {
	p := netip.PrefixFrom(netip.MustParseAddr("127.0.0.1"), 32)
	return listen(p, 0, store, ui, input, stream)
}

func listen(p netip.Prefix, port int, store *trust.Store, ui UI, input Input, stream Media) (*Host, error) {
	if store == nil {
		return nil, errors.New("缺少设备身份存储")
	}
	cert, certHash := store.TLSCertificate()
	cfg := &tls.Config{
		MinVersion:             tls.VersionTLS13,
		SessionTicketsDisabled: true,
		Certificates:           []tls.Certificate{cert},
	}
	ln, e := tls.Listen("tcp4", fmt.Sprintf("%s:%d", p.Addr(), port), cfg)
	if e != nil {
		return nil, e
	}
	ctx, cancel := context.WithCancelCause(context.Background())
	h := &Host{
		addr:     p.Addr(),
		prefix:   p,
		listener: ln,
		store:    store,
		certHash: certHash,
		ctx:      ctx,
		cancel:   cancel,
		ui:       ui,
		input:    input,
		stream:   stream,
		nonces:   make(map[string]time.Time),
	}
	if !p.Addr().IsLoopback() {
		tcpLn, err := net.Listen("tcp4", fmt.Sprintf("0.0.0.0:%d", DefaultICETCPPort))
		if err != nil {
			tcpLn, _ = net.Listen("tcp4", "0.0.0.0:0")
		}
		if tcpLn != nil {
			h.iceTCPLn = tcpLn
			h.iceTCPMux = webrtc.NewICETCPMux(nil, tcpLn, 32768)
			if ta, ok := tcpLn.Addr().(*net.TCPAddr); ok {
				h.iceTCPPort = ta.Port
			}
			go h.runUPnPPortMapper(ctx, h.iceTCPPort)
		}
	}
	return h, nil
}

func (h *Host) Addr() string { return h.listener.Addr().String() }

// OpenInvite activates a 5-minute pairing window for new devices and returns
// the invitation string ("ip:port#certHash").
func (h *Host) OpenInvite() string {
	h.mu.Lock()
	h.inviteUntil = time.Now().Add(5 * time.Minute)
	h.mu.Unlock()
	return fmt.Sprintf("%s#%s", h.listener.Addr(), h.certHash)
}

func (h *Host) MobileInviteURL(full string) string {
	addr, hash, ok := strings.Cut(full, "#")
	if !ok || len(hash) < 20 {
		return ""
	}
	u := "https://" + addr + "/mobile#code=" + hash[:20]
	relayURL, roomID := h.RelayParams()
	return appendRelayFragment(u, relayURL, roomID)
}

func (h *Host) CloseInvite() {
	h.mu.Lock()
	h.inviteUntil = time.Time{}
	h.mu.Unlock()
}

func (h *Host) InviteActive() bool {
	h.mu.Lock()
	active := time.Now().Before(h.inviteUntil)
	h.mu.Unlock()
	return active
}

// StopSession ends only the active streaming session and returns to ready state.
func (h *Host) StopSession() {
	h.mu.Lock()
	stop := h.sessionStop
	h.mu.Unlock()
	if stop != nil {
		stop(errors.New("已停止共享"))
	}
}

// Stop shuts down the entire listener and any active session.
func (h *Host) Stop() {
	h.StopSession()
	h.cancel(errors.New("已停止服务"))
}

func (h *Host) Serve() string {
	s := &http.Server{
		Handler:           h,
		ReadTimeout:       8 * time.Second,
		ReadHeaderTimeout: 4 * time.Second,
		WriteTimeout:      65 * time.Second,
		MaxHeaderBytes:    16384,
		ErrorLog:          log.New(io.Discard, "", 0),
	}
	s.SetKeepAlivesEnabled(false)
	go func() {
		err := s.Serve(h.listener)
		if err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
			h.cancel(errors.New("局域网监听失败"))
		}
	}()
	<-h.ctx.Done()
	h.mu.Lock()
	h.shutting = true
	stop := h.sessionStop
	h.mu.Unlock()
	if stop != nil {
		stop(context.Cause(h.ctx))
	}
	s.Close()
	h.listener.Close()
	if h.iceTCPMux != nil {
		_ = h.iceTCPMux.Close()
	}
	if h.iceTCPLn != nil {
		_ = h.iceTCPLn.Close()
	}
	h.running.Wait()
	return context.Cause(h.ctx).Error()
}

// All SDP media sections must use the same SHA-256 DTLS certificate.
func compareCode(sdp string) (digits, full string, err error) {
	var fp string
	for _, l := range strings.Split(sdp, "\n") {
		l = strings.TrimSpace(l)
		if !strings.HasPrefix(l, "a=fingerprint:") {
			continue
		}
		f := strings.Fields(l)
		if len(f) != 2 || !strings.EqualFold(f[0], "a=fingerprint:sha-256") {
			return "", "", errors.New("fingerprint type")
		}
		sum := strings.ToUpper(strings.ReplaceAll(f[1], ":", ""))
		b, err := hex.DecodeString(sum)
		if err != nil || len(b) != 32 || (fp != "" && fp != sum) {
			return "", "", errors.New("fingerprint mismatch")
		}
		fp = sum
	}
	if fp == "" {
		return "", "", errors.New("missing fingerprint")
	}
	return strings.Join([]string{fp[:4], fp[4:8], fp[8:12], fp[12:16]}, " "), fp, nil
}

func (h *Host) issueNonce() (string, error) {
	var buf [32]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", err
	}
	nonce := hex.EncodeToString(buf[:])
	now := time.Now()
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.nonces == nil {
		h.nonces = make(map[string]time.Time)
	}
	for k, exp := range h.nonces {
		if now.After(exp) {
			delete(h.nonces, k)
		}
	}
	if len(h.nonces) >= 64 {
		// Evict oldest-expiring entry to stay bounded under burst traffic.
		var oldestKey string
		var oldestExp time.Time
		for k, exp := range h.nonces {
			if oldestKey == "" || exp.Before(oldestExp) {
				oldestKey, oldestExp = k, exp
			}
		}
		if oldestKey != "" {
			delete(h.nonces, oldestKey)
		}
	}
	h.nonces[nonce] = now.Add(30 * time.Second)
	return nonce, nil
}

func (h *Host) consumeNonce(nonce string) bool {
	if len(nonce) != 64 {
		return false
	}
	now := time.Now()
	h.mu.Lock()
	defer h.mu.Unlock()
	exp, ok := h.nonces[nonce]
	if !ok {
		return false
	}
	delete(h.nonces, nonce)
	return !now.After(exp)
}

func writeJSONError(w http.ResponseWriter, status int, code string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": code})
	_ = http.NewResponseController(w).Flush()
}

func (h *Host) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h.mu.Lock()
	if h.shutting {
		h.mu.Unlock()
		w.WriteHeader(410)
		return
	}
	h.running.Add(1)
	h.mu.Unlock()
	defer h.running.Done()
	w.Header().Set("Cache-Control", "no-store")
	ap, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil || !h.prefix.Contains(ap.Addr()) || (!ap.Addr().IsPrivate() && !h.addr.IsLoopback()) || r.TLS == nil {
		w.WriteHeader(403)
		return
	}
	if h.serveMobileAsset(w, r) {
		return
	}
	origin := r.Header.Get("Origin")
	sameOrigin := origin == "" || origin == "https://"+r.Host
	if r.Method != "POST" || !sameOrigin || !strings.HasPrefix(r.Header.Get("Content-Type"), "application/json") {
		w.WriteHeader(403)
		return
	}
	switch r.URL.Path {
	case "/challenge":
		h.handleChallenge(w)
	case "/pair":
		h.handlePair(w, r, ap.Addr())
	case "/bye":
		raw, _ := io.ReadAll(io.LimitReader(r.Body, 4096))
		status, out := h.handleBye(raw)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(out)
	case "/ice":
		raw, _ := io.ReadAll(io.LimitReader(r.Body, 32768))
		status, out := h.handleICE(raw)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(out)
	default:
		w.WriteHeader(404)
	}
}

func (h *Host) handleBye(raw []byte) (int, []byte) {
	var body struct {
		DevicePub string
		SessionID string
	}
	if json.Unmarshal(raw, &body) == nil && body.DevicePub != "" && body.SessionID != "" {
		pub := strings.ToLower(strings.TrimSpace(body.DevicePub))
		h.mu.Lock()
		match := h.activeSessID == body.SessionID && h.activePeerPub != "" && h.activePeerPub == pub
		stop := h.sessionStop
		h.mu.Unlock()
		if match && stop != nil {
			stop(errors.New("对端已退出远程"))
		}
	}
	return 200, []byte(`{"ok":true}`)
}

func (h *Host) buildChallengeJSON() (int, []byte) {
	nonce, err := h.issueNonce()
	if err != nil {
		return 500, []byte(`{"error":"internal"}`)
	}
	h.mu.Lock()
	relay := h.relay
	h.mu.Unlock()
	turnServers := h.resolveTurnServers()
	resp := challengeResponse{
		Nonce:      nonce,
		DeviceID:   h.store.DeviceID(),
		DeviceName: h.store.DeviceName(),
		DevicePub:  h.store.PublicKeyHex(),
		Sig:        h.store.SignHostChallenge(nonce, h.certHash),
		CertHash:   h.certHash,
		RoomID:     h.RelayRoomID(),
	}
	if relay.Enabled && relay.RelayURL != "" {
		resp.RelayURL = relay.RelayURL
	}
	if len(turnServers) > 0 {
		resp.IceServers = turnServers
		if len(turnServers[0].URLs) > 0 {
			resp.TurnURL = turnServers[0].URLs[0]
			resp.TurnUser = turnServers[0].Username
			resp.TurnPass = turnServers[0].Credential
		}
	}
	b, _ := json.Marshal(resp)
	return 200, b
}

func (h *Host) handleChallenge(w http.ResponseWriter) {
	status, b := h.buildChallengeJSON()
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(b)
}

func (h *Host) dispatchProtocol(reqCtx context.Context, path string, raw []byte, remote netip.Addr, isWAN bool) (int, []byte) {
	switch path {
	case "/bye":
		return h.handleBye(raw)
	case "/ice":
		return h.handleICE(raw)
	case "/challenge":
		return h.buildChallengeJSON()
	case "/pair":
		return h.processPair(reqCtx, raw, remote, isWAN)
	default:
		return 404, []byte(`{"error":"not_found"}`)
	}
}

func (h *Host) handlePair(w http.ResponseWriter, r *http.Request, remote netip.Addr) {
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 96<<10))
	if err != nil {
		w.WriteHeader(400)
		return
	}
	status, out := h.processPair(r.Context(), raw, remote, false)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(out)
	_ = http.NewResponseController(w).Flush()
}

func (h *Host) processPair(reqCtx context.Context, raw []byte, remote netip.Addr, isWAN bool) (int, []byte) {
	var req offer
	dec := json.NewDecoder(bytes.NewReader(raw))
	if dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF || req.Version != 2 || !req.Quality.valid() {
		return 400, []byte(`{"error":"bad_request"}`)
	}
	digits, fullFP, err := compareCode(req.SDP)
	if err != nil {
		return 400, []byte(`{"error":"bad_sdp"}`)
	}
	if !h.consumeNonce(req.Nonce) {
		return 403, []byte(`{"error":"invalid_nonce"}`)
	}
	if !trust.VerifyClientPair(req.DevicePub, req.Nonce, h.certHash, fullFP, req.Signature) {
		return 403, []byte(`{"error":"bad_signature"}`)
	}

	reqPubLower := strings.ToLower(strings.TrimSpace(req.DevicePub))
	_, isTrustedPeer := h.store.Get(req.DevicePub)
	takeoverTriggered := false
	acquired := false
	for attempt := 0; attempt < 40; attempt++ {
		h.mu.Lock()
		if !h.sessionBusy && (h.extBusy == nil || !h.extBusy()) {
			h.sessionBusy = true
			acquired = true
			h.mu.Unlock()
			break
		}
		var staleStop context.CancelCauseFunc
		if !takeoverTriggered && h.sessionBusy && isTrustedPeer && h.activePeerPub == reqPubLower && h.sessionStop != nil {
			takeoverTriggered = true
			staleStop = h.sessionStop
		}
		h.mu.Unlock()
		if staleStop != nil {
			staleStop(errors.New("同设备发起新连接，接管旧会话"))
		}
		select {
		case <-reqCtx.Done():
			return 499, []byte(`{"error":"cancelled"}`)
		case <-h.ctx.Done():
			return 409, []byte(`{"error":"busy"}`)
		case <-time.After(40 * time.Millisecond):
		}
	}
	if !acquired {
		return 409, []byte(`{"error":"busy"}`)
	}

	transferred := false
	defer func() {
		if !transferred {
			h.mu.Lock()
			h.sessionBusy = false
			h.sessionStop = nil
			h.activePeerPub = ""
			h.activeSession = nil
			h.activeSessID = ""
			h.mu.Unlock()
		}
	}()

	remoteStr := "外网 5G/WAN"
	if remote.IsValid() {
		remoteStr = remote.String()
	}
	var allowInput, allowAudio, mutualGranted bool
	peerLabel := strings.TrimSpace(req.DeviceName)
	if peerLabel == "" {
		peerLabel = remoteStr
	}

	if peer, ok := h.store.Get(req.DevicePub); ok {
		allowInput = peer.AllowInput
		allowAudio = peer.AllowAudio && req.Audio
		mutualGranted = peer.Mutual
		addrToSave := remoteStr
		if isWAN {
			addrToSave = peer.LastAddr
		}
		_ = h.store.Touch(req.DevicePub, req.DeviceName, addrToSave)
		if h.ui.TrustedChanged != nil {
			h.ui.TrustedChanged()
		}
		peerLabel = "已信任 · " + peerLabel
	} else {
		if req.Mode == "trusted" {
			return 403, []byte(`{"error":"untrusted"}`)
		}
		if req.Mode != "invite" || !h.InviteActive() {
			return 403, []byte(`{"error":"invite_closed"}`)
		}
		if h.ui.Approve == nil {
			return 403, []byte(`{"error":"denied"}`)
		}
		res := h.ui.Approve(ApprovalRequest{
			PeerIP:       remoteStr,
			PeerName:     peerLabel,
			PeerID:       trust.Fingerprint(req.DevicePub),
			Digits:       digits,
			RequestTrust: req.Trust,
		})
		if !res.OK || h.ctx.Err() != nil || reqCtx.Err() != nil {
			return 403, []byte(`{"error":"denied"}`)
		}
		h.CloseInvite()
		allowInput = res.Input
		allowAudio = res.Audio && req.Audio
		if req.Trust && res.Trust {
			mutualGranted = true
			addrToSave := remoteStr
			if isWAN {
				addrToSave = ""
			}
			_ = h.store.Trust(trust.Peer{
				PubKey:     req.DevicePub,
				Name:       peerLabel,
				AllowInput: res.Input,
				AllowAudio: res.Audio,
				Mutual:     true,
				LastAddr:   addrToSave,
			})
			if h.ui.TrustedChanged != nil {
				h.ui.TrustedChanged()
			}
		}
	}

	var sidBytes [16]byte
	_, _ = rand.Read(sidBytes[:])
	sessID := hex.EncodeToString(sidBytes[:])
	sessCtx, sessCancel := context.WithCancelCause(h.ctx)
	h.mu.Lock()
	h.sessionStop = sessCancel
	h.activePeerPub = reqPubLower
	h.activeSessID = sessID
	h.mu.Unlock()

	a, run, err := h.negotiate(sessCtx, sessCancel, sessID, req, remote, isWAN, allowInput, allowAudio, mutualGranted, peerLabel)
	if err != nil {
		sessCancel(err)
		return 422, []byte(`{"error":"negotiate"}`)
	}
	transferred = true
	out, _ := json.Marshal(a)
	h.running.Add(1)
	go func() {
		defer h.running.Done()
		if h.sync.KeepAwake != nil {
			h.sync.KeepAwake(true)
			defer h.sync.KeepAwake(false)
		}
		reason := run()
		h.mu.Lock()
		h.sessionBusy = false
		h.sessionStop = nil
		h.activePeerPub = ""
		h.activeSession = nil
		h.activeSessID = ""
		h.mu.Unlock()
		if h.ui.SessionEnded != nil {
			h.ui.SessionEnded(reason)
		}
	}()
	return 200, out
}
