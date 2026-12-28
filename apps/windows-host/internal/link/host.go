package link

import (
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
}

type answer struct {
	SDP               string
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

	mu          sync.Mutex
	running     sync.WaitGroup
	shutting    bool
	inviteUntil time.Time
	nonces      map[string]time.Time
	sessionBusy bool
	sessionStop context.CancelCauseFunc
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
		addrs, _ := f.Addrs()
		for _, a := range addrs {
			p, e := netip.ParsePrefix(a.String())
			if e == nil && p.Addr().Is4() && p.Addr().IsPrivate() {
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
	default:
		w.WriteHeader(404)
	}
}

func (h *Host) handleChallenge(w http.ResponseWriter) {
	nonce, err := h.issueNonce()
	if err != nil {
		w.WriteHeader(500)
		return
	}
	resp := challengeResponse{
		Nonce:      nonce,
		DeviceID:   h.store.DeviceID(),
		DeviceName: h.store.DeviceName(),
		DevicePub:  h.store.PublicKeyHex(),
		Sig:        h.store.SignHostChallenge(nonce, h.certHash),
		CertHash:   h.certHash,
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}

func (h *Host) handlePair(w http.ResponseWriter, r *http.Request, remote netip.Addr) {
	var req offer
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 96<<10))
	if dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF || req.Version != 2 || !req.Quality.valid() {
		w.WriteHeader(400)
		return
	}
	digits, fullFP, err := compareCode(req.SDP)
	if err != nil {
		w.WriteHeader(400)
		return
	}
	if !h.consumeNonce(req.Nonce) {
		writeJSONError(w, 403, "invalid_nonce")
		return
	}
	if !trust.VerifyClientPair(req.DevicePub, req.Nonce, h.certHash, fullFP, req.Signature) {
		writeJSONError(w, 403, "bad_signature")
		return
	}

	// If a previous session is finishing display restoration, wait briefly (up to 1.2s)
	// before rejecting with 409 busy so rapid reconnects & auto-retries succeed cleanly.
	acquired := false
	for attempt := 0; attempt < 30; attempt++ {
		h.mu.Lock()
		if !h.sessionBusy && (h.extBusy == nil || !h.extBusy()) {
			h.sessionBusy = true
			acquired = true
			h.mu.Unlock()
			break
		}
		h.mu.Unlock()
		select {
		case <-r.Context().Done():
			return
		case <-h.ctx.Done():
			writeJSONError(w, 409, "busy")
			return
		case <-time.After(40 * time.Millisecond):
		}
	}
	if !acquired {
		writeJSONError(w, 409, "busy")
		return
	}

	transferred := false
	dispPrepared := false
	defer func() {
		if !transferred {
			if dispPrepared && h.disp != nil {
				h.disp.Restore()
			}
			h.mu.Lock()
			h.sessionBusy = false
			h.sessionStop = nil
			h.mu.Unlock()
		}
	}()

	var allowInput, allowAudio, mutualGranted bool
	peerLabel := strings.TrimSpace(req.DeviceName)
	if peerLabel == "" {
		peerLabel = remote.String()
	}

	if peer, ok := h.store.Get(req.DevicePub); ok {
		allowInput = peer.AllowInput
		allowAudio = peer.AllowAudio && req.Audio
		mutualGranted = peer.Mutual
		_ = h.store.Touch(req.DevicePub, req.DeviceName, remote.String())
		if h.ui.TrustedChanged != nil {
			h.ui.TrustedChanged()
		}
		peerLabel = "已信任 · " + peerLabel
	} else {
		if req.Mode == "trusted" {
			writeJSONError(w, 403, "untrusted")
			return
		}
		if req.Mode != "invite" || !h.InviteActive() {
			writeJSONError(w, 403, "invite_closed")
			return
		}
		if h.ui.Approve == nil {
			writeJSONError(w, 403, "denied")
			return
		}
		res := h.ui.Approve(ApprovalRequest{
			PeerIP:       remote.String(),
			PeerName:     peerLabel,
			PeerID:       trust.Fingerprint(req.DevicePub),
			Digits:       digits,
			RequestTrust: req.Trust,
		})
		if !res.OK || h.ctx.Err() != nil || r.Context().Err() != nil {
			writeJSONError(w, 403, "denied")
			return
		}
		h.CloseInvite()
		allowInput = res.Input
		allowAudio = res.Audio && req.Audio
		if req.Trust && res.Trust {
			mutualGranted = true
			_ = h.store.Trust(trust.Peer{
				PubKey:     req.DevicePub,
				Name:       peerLabel,
				AllowInput: res.Input,
				AllowAudio: res.Audio,
				Mutual:     true,
				LastAddr:   remote.String(),
			})
			if h.ui.TrustedChanged != nil {
				h.ui.TrustedChanged()
			}
		}
	}

	sessCtx, sessCancel := context.WithCancelCause(h.ctx)
	h.mu.Lock()
	h.sessionStop = sessCancel
	h.mu.Unlock()

	var adapt display.AdaptResult
	if h.disp != nil && (req.ScreenWidth > 0 || req.Privacy == nil || *req.Privacy) {
		wantPrivacy := req.Privacy == nil || *req.Privacy
		adapt = h.disp.Prepare(req.ScreenWidth, req.ScreenHeight, wantPrivacy)
		dispPrepared = true
	}

	a, run, err := h.negotiate(sessCtx, sessCancel, req, remote, allowInput, allowAudio, mutualGranted, peerLabel, adapt)
	if err != nil {
		sessCancel(err)
		writeJSONError(w, 422, "negotiate")
		return
	}
	transferred = true
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(a); err != nil || http.NewResponseController(w).Flush() != nil {
		sessCancel(errors.New("对端已离开"))
	}
	h.running.Add(1)
	go func() {
		defer h.running.Done()
		if h.sync.KeepAwake != nil {
			h.sync.KeepAwake(true)
			defer h.sync.KeepAwake(false)
		}
		reason := run()
		if dispPrepared && h.disp != nil {
			h.disp.Restore()
		}
		h.mu.Lock()
		h.sessionBusy = false
		h.sessionStop = nil
		h.mu.Unlock()
		if h.ui.SessionEnded != nil {
			h.ui.SessionEnded(reason)
		}
	}()
}
