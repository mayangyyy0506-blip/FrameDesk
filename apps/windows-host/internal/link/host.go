package link

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const Port = 47988

type Quality struct{ Width, Height, FPS, Kbps int }

func (q Quality) valid() bool {
	return q.Width >= 320 && q.Height >= 180 && q.Width <= 16384 && q.Height <= 16384 && int64(q.Width)*int64(q.Height) <= 67108864 && q.FPS >= 1 && q.FPS <= 240 && q.Kbps >= 250 && q.Kbps <= 500000
}

type offer struct {
	Version int
	SDP     string
	Quality Quality
	Audio   bool
}
type answer struct {
	SDP          string
	Input, Audio bool
}

type Input interface {
	Apply([]byte) error
	Release()
}
type Media interface {
	Video(context.Context, Quality, *atomic.Bool, func([]byte, time.Duration) error, func(string)) error
	Audio(context.Context, func([]byte, time.Duration) error) error
}
type UI struct {
	Approve   func(peer, digits string) (input, audio, ok bool)
	Connected func(info string)
}
type Host struct {
	addr     netip.Addr
	prefix   netip.Prefix
	listener net.Listener
	ctx      context.Context
	cancel   context.CancelCauseFunc
	claimed  atomic.Bool
	ui       UI
	input    Input
	stream   Media
	mu       sync.Mutex
	running  sync.WaitGroup
	shutting bool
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
func Listen(ip string, ui UI, input Input, stream Media) (*Host, string, error) {
	for _, p := range interfaces() {
		if p.Addr().String() == ip {
			return listen(p, Port, ui, input, stream)
		}
	}
	return nil, "", errors.New("请选择已连接的局域网 IPv4 地址")
}

func listen(p netip.Prefix, port int, ui UI, input Input, stream Media) (*Host, string, error) {
	key, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if e != nil {
		return nil, "", e
	}
	serial, e := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if e != nil {
		return nil, "", e
	}
	now := time.Now()
	leaf := &x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: "FrameDesk LAN"}, IPAddresses: []net.IP{p.Addr().AsSlice()},
		NotBefore: now.Add(-time.Minute), NotAfter: now.Add(10 * time.Minute), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, e := x509.CreateCertificate(rand.Reader, leaf, leaf, &key.PublicKey, key)
	if e != nil {
		return nil, "", e
	}
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, SessionTicketsDisabled: true, Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
	ln, e := tls.Listen("tcp4", fmt.Sprintf("%s:%d", p.Addr(), port), cfg)
	if e != nil {
		return nil, "", e
	}
	ctx, cancel := context.WithCancelCause(context.Background())
	h := &Host{addr: p.Addr(), prefix: p, listener: ln, ctx: ctx, cancel: cancel, ui: ui, input: input, stream: stream}
	return h, fmt.Sprintf("%s#%x", ln.Addr(), sha256.Sum256(der)), nil
}

func (h *Host) Stop() { h.cancel(errors.New("已停止共享")) }
func (h *Host) Serve() string {
	s := &http.Server{Handler: h, ReadTimeout: 8 * time.Second, ReadHeaderTimeout: 4 * time.Second, WriteTimeout: 65 * time.Second, MaxHeaderBytes: 4096, ErrorLog: log.New(io.Discard, "", 0)}
	s.SetKeepAlivesEnabled(false)
	timer := time.AfterFunc(5*time.Minute, func() {
		if h.claimed.CompareAndSwap(false, true) {
			h.cancel(errors.New("邀请已过期，请重新开始"))
		}
	})
	defer timer.Stop()
	go func() {
		err := s.Serve(h.listener)
		if err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
			h.cancel(errors.New("局域网监听失败"))
		}
	}()
	<-h.ctx.Done()
	h.mu.Lock()
	h.shutting = true
	h.mu.Unlock()
	s.Close()
	h.listener.Close()
	h.running.Wait()
	return context.Cause(h.ctx).Error()
}

// All SDP media sections must use the same SHA-256 DTLS certificate.
func compareCode(sdp string) (string, error) {
	var fp string
	for _, l := range strings.Split(sdp, "\n") {
		l = strings.TrimSpace(l)
		if !strings.HasPrefix(l, "a=fingerprint:") {
			continue
		}
		f := strings.Fields(l)
		if len(f) != 2 || !strings.EqualFold(f[0], "a=fingerprint:sha-256") {
			return "", errors.New("fingerprint type")
		}
		sum := strings.ToUpper(strings.ReplaceAll(f[1], ":", ""))
		b, err := hex.DecodeString(sum)
		if err != nil || len(b) != 32 || (fp != "" && fp != sum) {
			return "", errors.New("fingerprint mismatch")
		}
		fp = sum
	}
	if fp == "" {
		return "", errors.New("missing fingerprint")
	}
	return strings.Join([]string{fp[:4], fp[4:8], fp[8:12], fp[12:16]}, " "), nil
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
	if err != nil || !h.prefix.Contains(ap.Addr()) || (!ap.Addr().IsPrivate() && !h.addr.IsLoopback()) || r.TLS == nil || r.Method != "POST" || r.URL.Path != "/pair" || r.Header.Get("Origin") != "" || r.Header.Get("Content-Type") != "application/json" {
		w.WriteHeader(403)
		return
	}
	var req offer
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 96<<10))
	if dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF || req.Version != 1 || !req.Quality.valid() {
		w.WriteHeader(400)
		return
	}
	digits, err := compareCode(req.SDP)
	if err != nil {
		w.WriteHeader(400)
		return
	}
	if !h.claimed.CompareAndSwap(false, true) {
		w.WriteHeader(409)
		return
	}
	// Stop accepting new TCP connections as soon as one invite is claimed.
	// The currently accepted socket stays alive to send the answer.
	_ = h.listener.Close()
	input, audio, ok := h.ui.Approve(ap.Addr().String(), digits)
	if !ok || h.ctx.Err() != nil || r.Context().Err() != nil {
		w.WriteHeader(403)
		_ = http.NewResponseController(w).Flush()
		h.cancel(errors.New("未授权或申请已取消"))
		return
	}
	a, run, err := h.negotiate(req, ap.Addr(), input, audio && req.Audio)
	if err != nil {
		w.WriteHeader(422)
		_ = http.NewResponseController(w).Flush()
		h.cancel(fmt.Errorf("协商失败 · %w", err))
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(a); err != nil || http.NewResponseController(w).Flush() != nil {
		h.cancel(errors.New("对端已离开"))
	}
	// The driver owns the peer until teardown, even if sending the answer failed.
	h.running.Add(1)
	go func() { defer h.running.Done(); run() }()
}
