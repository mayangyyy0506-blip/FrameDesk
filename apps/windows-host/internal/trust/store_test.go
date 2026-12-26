package trust

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"strings"
	"testing"
)

func TestStorePersistenceAndCrypto(t *testing.T) {
	dir := t.TempDir()
	s1, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	_, hash1 := s1.TLSCertificate()
	if len(hash1) != 64 || len(s1.PublicKeyHex()) != 64 || s1.DeviceID() == "" {
		t.Fatal("invalid initial identity")
	}
	// Reload from disk and verify identity & TLS cert stay stable.
	s2, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	_, hash2 := s2.TLSCertificate()
	if s1.PublicKeyHex() != s2.PublicKeyHex() || hash1 != hash2 || s1.DeviceID() != s2.DeviceID() {
		t.Fatal("identity changed across reload")
	}

	nonce := strings.Repeat("a", 64)
	sig := s1.SignHostChallenge(nonce, hash1)
	if !VerifyHostChallenge(s1.PublicKeyHex(), nonce, hash1, sig) {
		t.Fatal("host challenge verification failed")
	}
	if VerifyHostChallenge(s1.PublicKeyHex(), nonce, strings.Repeat("b", 64), sig) {
		t.Fatal("accepted mismatched cert hash")
	}

	// Client pair signature
	sdpFP := strings.Repeat("AB", 32)
	cSig := s1.SignClientPair(nonce, hash1, sdpFP)
	if !VerifyClientPair(s1.PublicKeyHex(), nonce, hash1, sdpFP, cSig) {
		t.Fatal("client pair verification failed")
	}
	if VerifyClientPair(s1.PublicKeyHex(), nonce, hash1, strings.Repeat("CD", 32), cSig) {
		t.Fatal("accepted mismatched SDP fingerprint")
	}

	// Trust, touch, reload, revoke
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pubHex := hex.EncodeToString(pub)
	if err := s1.Trust(Peer{PubKey: pubHex, Name: "MacBook Pro", AllowInput: true, AllowAudio: true, Mutual: true, LastAddr: "192.168.1.20"}); err != nil {
		t.Fatal(err)
	}
	s3, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	p, ok := s3.Get(pubHex)
	if !ok || p.Name != "MacBook Pro" || !p.AllowInput || !p.Mutual {
		t.Fatal("trusted peer not persisted", p, ok)
	}
	if err := s3.Touch(pubHex, "Studio Mac", "192.168.1.99"); err != nil {
		t.Fatal(err)
	}
	p, _ = s3.Get(pubHex)
	if p.Name != "Studio Mac" || p.LastAddr != "192.168.1.99" {
		t.Fatal("touch did not update peer", p)
	}
	if err := s3.Revoke(pubHex); err != nil {
		t.Fatal(err)
	}
	if _, ok := s3.Get(pubHex); ok {
		t.Fatal("revoked peer still present")
	}
	s4, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(s4.List()) != 0 {
		t.Fatal("revocation not persisted")
	}
}
