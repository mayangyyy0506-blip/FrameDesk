package client

import (
	"context"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"framedesk/internal/link"
	"framedesk/internal/trust"
)

func TestParseInviteAndPointerMapping(t *testing.T) {
	inv, err := ParseInvite("192.168.1.10#a0123b4567c89abdef01", "", false)
	if err != nil || inv.Host != "192.168.1.10" || inv.Port != 47988 || inv.Pin != "a0123b4567c89abdef01" {
		t.Fatalf("unexpected invite: %+v err=%v", inv, err)
	}
	if _, err := ParseInvite("8.8.8.8", "a0123b4567c89abdef01", false); err == nil {
		t.Fatal("accepted public ip in LAN parser")
	}
	u, v, ok := PointerPosition(0, 45, 1440, 900, 1920, 1080, false, false)
	if !ok || math.Abs(u) > 1e-6 || math.Abs(v) > 1e-6 {
		t.Fatalf("fit top-left wrong: %f %f %v", u, v, ok)
	}
	if _, _, ok := PointerPosition(720, 10, 1440, 900, 1920, 1080, false, false); ok {
		t.Fatal("fit accepted black bar pixel")
	}
	u, v, ok = PointerPosition(720, 0, 1440, 900, 1920, 1080, false, true)
	if !ok || math.Abs(u-0.5) > 1e-6 || math.Abs(v) > 1e-6 {
		t.Fatalf("fill top-center wrong: %f %f %v", u, v, ok)
	}
	u, v, ok = PointerPosition(0, 900, 1440, 900, 1920, 1080, false, true)
	if !ok || u <= 0.04 || u >= 0.06 || math.Abs(v-1) > 1e-6 {
		t.Fatalf("fill bottom-left wrong: %f %f %v", u, v, ok)
	}
	// Verify notched 120-detent mouse wheels stay exact while Precision Touchpad spikes linearize smoothly.
	if NormalizeWheelDelta(120) != 120 || NormalizeWheelDelta(-120) != -120 || NormalizeWheelDelta(240) != 240 {
		t.Fatal("notched mouse wheel detents altered")
	}
	if NormalizeWheelDelta(18) != 18 || NormalizeWheelDelta(-36) != -36 {
		t.Fatal("fine precision touchpad deltas altered")
	}
	if got := NormalizeWheelDelta(-95); got >= -36 || got <= -95 {
		t.Fatalf("precision touchpad spike not linearized: %d", got)
	}
}

type winProbe struct {
	moves, buttons, keys, releases, frames atomic.Int32
}

func (p *winProbe) Apply(b []byte) error {
	var m struct{ Type string }
	if json.Unmarshal(b, &m) != nil {
		return nil
	}
	switch m.Type {
	case "move":
		p.moves.Add(1)
	case "button":
		p.buttons.Add(1)
	case "key":
		p.keys.Add(1)
	}
	return nil
}
func (p *winProbe) Release() { p.releases.Add(1) }
func (p *winProbe) Audio(ctx context.Context, send func([]byte, time.Duration) error) error {
	<-ctx.Done()
	return ctx.Err()
}
func (p *winProbe) Video(ctx context.Context, q link.Quality, force, cursor *atomic.Bool, send func([]byte, time.Duration) error, notify func(string)) error {
	// Minimal Annex-B SPS/PPS/IDR-like NAL unit for RTP packetization round-trip testing.
	nal := []byte{0, 0, 0, 1, 0x67, 0x42, 0xe0, 0x1f, 0, 0, 0, 1, 0x68, 0xce, 0x38, 0x80, 0, 0, 0, 1, 0x65, 0x88, 0x84, 0x21}
	tick := time.NewTicker(33 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-tick.C:
			if err := send(nal, 33*time.Millisecond); err != nil {
				return err
			}
			p.frames.Add(1)
		}
	}
}

// TestWinToWinPeer verifies full Windows-to-Windows bidirectional flow:
// 1. First-time invite + mutual trust + video + clicks/keys.
// 2. Second-time code-free trusted direct reconnect (no approval callback).
// 3. Trust revocation cleanly blocks reconnect.
func TestWinToWinPeer(t *testing.T) {
	hostStore, err := trust.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	clientStore, err := trust.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	probe := &winProbe{}
	var approvals atomic.Int32
	h, err := link.ListenLoopback(hostStore, link.UI{
		Approve: func(req link.ApprovalRequest) link.ApprovalResult {
			approvals.Add(1)
			return link.ApprovalResult{Input: true, Audio: false, Trust: req.RequestTrust, OK: true}
		},
	}, probe, probe)
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = h.Serve() }()
	defer h.Stop()

	invStr := h.OpenInvite()
	target1, err := ParseInvite(invStr, "", true)
	if err != nil {
		t.Fatal(err)
	}
	target1.RequestTrust = true

	// Phase 1: First-time invite + mutual trust
	live1 := make(chan struct{}, 1)
	ended1 := make(chan string, 1)
	var rxFrames1 atomic.Int32
	s1, err := Start(context.Background(), target1, clientStore, link.Quality{Width: 1280, Height: 720, FPS: 30, Kbps: 8000}, 1920, 1080, SessionCallbacks{
		OnLive:  func(string, bool) { select { case live1 <- struct{}{}: default: } },
		OnFrame: func([]byte) { rxFrames1.Add(1) },
		OnEnded: func(r string) { select { case ended1 <- r: default: } },
	})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-live1:
	case r := <-ended1:
		t.Fatalf("phase 1 ended early: %s", r)
	case <-time.After(8 * time.Second):
		t.Fatal("phase 1 timeout")
	}
	s1.SendMove(0.5, 0.5)
	s1.SendButton(0, true, 0.5, 0.5, true)
	s1.SendButton(0, false, 0.5, 0.5, true)
	s1.SendKey(17, false, true)
	s1.SendKey(17, false, false)
	time.Sleep(300 * time.Millisecond)
	s1.Close("done1")
	<-ended1

	if approvals.Load() != 1 || rxFrames1.Load() < 2 || probe.buttons.Load() < 2 || probe.keys.Load() < 2 {
		t.Fatalf("phase 1 failed: approvals=%d rxFrames=%d buttons=%d keys=%d", approvals.Load(), rxFrames1.Load(), probe.buttons.Load(), probe.keys.Load())
	}
	peers := clientStore.List()
	if len(peers) != 1 || !peers[0].Mutual {
		t.Fatalf("client did not save mutual trust: %+v", peers)
	}

	// Phase 2: Code-free trusted direct connect (host invite is CLOSED!)
	time.Sleep(150 * time.Millisecond)
	saved := peers[0]
	host, port, err := ParseEndpoint(saved.LastAddr, true)
	if err != nil {
		t.Fatal(err)
	}
	live2 := make(chan struct{}, 1)
	ended2 := make(chan string, 1)
	var rxFrames2 atomic.Int32
	s2, err := Start(context.Background(), Target{Host: host, Port: port, TrustedPeer: &saved, RequestTrust: true}, clientStore, link.Quality{Width: 1280, Height: 720, FPS: 30, Kbps: 8000}, 1920, 1080, SessionCallbacks{
		OnLive:  func(string, bool) { select { case live2 <- struct{}{}: default: } },
		OnFrame: func([]byte) { rxFrames2.Add(1) },
		OnEnded: func(r string) { select { case ended2 <- r: default: } },
	})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-live2:
	case r := <-ended2:
		t.Fatalf("phase 2 trusted connect failed: %s", r)
	case <-time.After(8 * time.Second):
		t.Fatal("phase 2 timeout")
	}
	s2.SendButton(0, true, 0.25, 0.25, true)
	s2.SendButton(0, false, 0.25, 0.25, true)
	time.Sleep(300 * time.Millisecond)
	s2.Close("done2")
	<-ended2

	if approvals.Load() != 1 || rxFrames2.Load() < 2 || probe.buttons.Load() < 4 {
		t.Fatalf("phase 2 failed: approvals=%d rxFrames=%d buttons=%d", approvals.Load(), rxFrames2.Load(), probe.buttons.Load())
	}

	// Phase 3: Revoke trust on host -> next trusted connect MUST be rejected!
	time.Sleep(150 * time.Millisecond)
	for _, p := range hostStore.List() {
		_ = hostStore.Revoke(p.PubKey)
	}
	ended3 := make(chan string, 1)
	_, err = Start(context.Background(), Target{Host: host, Port: port, TrustedPeer: &saved, RequestTrust: true}, clientStore, link.Quality{Width: 1280, Height: 720, FPS: 30, Kbps: 8000}, 1920, 1080, SessionCallbacks{
		OnEnded: func(r string) { select { case ended3 <- r: default: } },
	})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case r := <-ended3:
		if r != "对方已取消对本机的信任，请重新输入控制码配对" {
			t.Fatalf("unexpected phase 3 rejection: %s", r)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("phase 3 timeout")
	}
}

// TestWinToMacHost runs when FRAMEDESK_MAC_HOST_DIR is supplied by tools/test-native.sh,
// exercising the real Go Windows Client against the real Swift MacHost!
func TestWinToMacHost(t *testing.T) {
	dir := os.Getenv("FRAMEDESK_MAC_HOST_DIR")
	if dir == "" {
		t.Skip("run tools/test-native.sh to test Go Windows Client <-> Swift MacHost")
	}
	invRaw, err := os.ReadFile(filepath.Join(dir, "mac-invite"))
	if err != nil {
		t.Fatal(err)
	}
	clientStore, err := trust.Open(filepath.Join(dir, "win-client-state"))
	if err != nil {
		t.Fatal(err)
	}
	target1, err := ParseInvite(string(invRaw), "", true)
	if err != nil {
		t.Fatal(err)
	}
	target1.RequestTrust = true

	// Phase 1: Invite + mutual trust to Swift MacHost
	live1 := make(chan struct{}, 1)
	ended1 := make(chan string, 1)
	s1, err := Start(context.Background(), target1, clientStore, link.Quality{Width: 1280, Height: 720, FPS: 30, Kbps: 8000}, 1920, 1080, SessionCallbacks{
		OnDigits: func(d string) { _ = os.WriteFile(filepath.Join(dir, "win-digits"), []byte(d), 0600) },
		OnLive:   func(string, bool) { select { case live1 <- struct{}{}: default: } },
		OnEnded:  func(r string) { select { case ended1 <- r: default: } },
	})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-live1:
	case r := <-ended1:
		t.Fatalf("Win->Mac phase 1 failed: %s", r)
	case <-time.After(10 * time.Second):
		t.Fatal("Win->Mac phase 1 timeout")
	}
	s1.SendMove(0.5, 0.5)
	s1.SendButton(0, true, 0.5, 0.5, true)
	s1.SendButton(0, false, 0.5, 0.5, true)
	time.Sleep(350 * time.Millisecond)
	s1.Close("done1")
	<-ended1

	peers := clientStore.List()
	if len(peers) != 1 || !peers[0].Mutual {
		t.Fatalf("Win->Mac did not persist mutual trust: %+v", peers)
	}

	// Phase 2: Code-free trusted direct connect to Swift MacHost!
	time.Sleep(300 * time.Millisecond)
	saved := peers[0]
	host, port, err := ParseEndpoint(saved.LastAddr, true)
	if err != nil {
		t.Fatal(err)
	}
	live2 := make(chan struct{}, 1)
	ended2 := make(chan string, 1)
	s2, err := Start(context.Background(), Target{Host: host, Port: port, TrustedPeer: &saved, RequestTrust: true}, clientStore, link.Quality{Width: 1280, Height: 720, FPS: 30, Kbps: 8000}, 1920, 1080, SessionCallbacks{
		OnLive:  func(string, bool) { select { case live2 <- struct{}{}: default: } },
		OnEnded: func(r string) { select { case ended2 <- r: default: } },
	})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-live2:
	case r := <-ended2:
		t.Fatalf("Win->Mac phase 2 trusted connect failed: %s", r)
	case <-time.After(10 * time.Second):
		t.Fatal("Win->Mac phase 2 timeout")
	}
	s2.SendButton(0, true, 0.3, 0.3, true)
	s2.SendButton(0, false, 0.3, 0.3, true)
	time.Sleep(350 * time.Millisecond)
	s2.Close("done2")
	<-ended2
	_ = os.WriteFile(filepath.Join(dir, "win2mac-done"), []byte("ok"), 0600)
}
