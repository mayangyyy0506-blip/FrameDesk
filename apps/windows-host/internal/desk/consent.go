package desk

import (
	"strings"
	"time"
)

// All Win32 state belongs to the locked UI thread. Background sessions enqueue
// notifications; the UI polls them and checks the pending approval deadline.
type grant struct{ input, audio, trust, ok bool }
type request struct {
	peer, peerName, peerID, digits string
	requestTrust                   bool
	expires                        time.Time
	result                         chan grant
}

func (r *request) resolve(g grant) {
	if !time.Now().Before(r.expires) {
		g = grant{}
	}
	select {
	case r.result <- g:
	default:
	}
}

type ended string
type connected string
type progress string
type trustUpdated struct{}

var (
	notices = make(chan any, 32)
	done    = make(chan struct{})
)

// Approve requests explicit local consent for an untrusted incoming connection.
// A timeout, close, or cancellation returns no permissions.
func Approve(peer, peerName, peerID, digits string, requestTrust bool) (input, audio, trust, ok bool) {
	return approve(peer, peerName, peerID, digits, requestTrust, 45*time.Second, notices, done)
}

func approve(peer, peerName, peerID, digits string, requestTrust bool, timeout time.Duration, queue chan<- any, closed <-chan struct{}) (bool, bool, bool, bool) {
	r := &request{peer: peer, peerName: peerName, peerID: peerID, digits: digits, requestTrust: requestTrust, expires: time.Now().Add(timeout), result: make(chan grant, 1)}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case queue <- r:
	case <-timer.C:
		return false, false, false, false
	case <-closed:
		return false, false, false, false
	}
	select {
	case g := <-r.result:
		return g.input && g.ok, g.audio && g.ok, g.trust && g.ok && requestTrust, g.ok
	case <-timer.C:
	case <-closed:
	}
	return false, false, false, false
}

func Connected(info string) {
	select {
	case notices <- connected(info):
	case <-done:
	}
}

// Status is a best-effort, non-blocking update. Preserve queue space for Ended.
func Status(line string) {
	if len(notices) >= cap(notices)/2 {
		return
	}
	select {
	case notices <- progress(line):
	default:
	}
}

func Ended(reason string) {
	select {
	case notices <- ended(reason):
	case <-done:
	}
}

func TrustedChanged() {
	select {
	case notices <- trustUpdated{}:
	default:
	}
}

func shortInvite(full string) (address, pin string) {
	addr, hash, ok := strings.Cut(full, "#")
	if !ok || len(hash) < 20 {
		return full, ""
	}
	return addr, strings.Join([]string{hash[:5], hash[5:10], hash[10:15], hash[15:20]}, " ")
}

// The compact QR must retain the room for first pairing over mobile data.
// A long optional custom relay is also advertised in the signed-in session.
func qrInvite(full string) string {
	if len(full) <= 106 {
		return full
	}
	short, _, _ := strings.Cut(full, "&relay=")
	return short
}
