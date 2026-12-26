package trust

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Peer represents a cryptographically trusted remote device identified by its
// Ed25519 public key. Network addresses are routing hints only, never trust anchors.
type Peer struct {
	PubKey     string    `json:"pubKey"`
	DeviceID   string    `json:"deviceId"`
	Name       string    `json:"name"`
	AllowInput bool      `json:"allowInput"`
	AllowAudio bool      `json:"allowAudio"`
	Mutual     bool      `json:"mutual"`
	LastAddr   string    `json:"lastAddr,omitempty"`
	TrustedAt  time.Time `json:"trustedAt"`
	LastSeen   time.Time `json:"lastSeen"`
}

type stateFile struct {
	Version    int    `json:"version"`
	DeviceName string `json:"deviceName"`
	PubKey     string `json:"pubKey"`
	PrivBlob   string `json:"privBlob"` // base64(protect(ed25519 seed))
	TLSCertDER string `json:"tlsCertDer"`
	TLSKeyBlob string `json:"tlsKeyBlob"` // base64(protect(pkcs8 ecdsa key))
	Peers      []Peer `json:"peers"`
}

type Store struct {
	mu       sync.RWMutex
	path     string
	name     string
	pub      ed25519.PublicKey
	priv     ed25519.PrivateKey
	pubHex   string
	deviceID string
	tlsCert  tls.Certificate
	certDER  []byte
	certHash string
	peers    map[string]Peer
}

func DefaultDir() (string, error) {
	if env := strings.TrimSpace(os.Getenv("FRAMEDESK_STATE_DIR")); env != "" {
		return env, nil
	}
	base, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	newDir := filepath.Join(base, "LuXian")
	oldDir := filepath.Join(base, "FrameDesk")
	newFile := filepath.Join(newDir, "trust.json")
	oldFile := filepath.Join(oldDir, "trust.json")
	if _, err := os.Stat(newFile); os.IsNotExist(err) {
		if raw, err := os.ReadFile(oldFile); err == nil {
			_ = os.MkdirAll(newDir, 0700)
			_ = os.WriteFile(newFile, raw, 0600)
		}
	}
	return newDir, nil
}

func Open(dir string) (*Store, error) {
	if dir == "" {
		var err error
		dir, err = DefaultDir()
		if err != nil {
			return nil, err
		}
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	s := &Store{
		path:  filepath.Join(dir, "trust.json"),
		peers: make(map[string]Peer),
	}
	if data, err := os.ReadFile(s.path); err == nil {
		if err := s.load(data); err == nil {
			return s, nil
		}
	}
	if err := s.initialize(); err != nil {
		return nil, err
	}
	if err := s.saveLocked(); err != nil {
		return nil, err
	}
	return s, nil
}

func hostName() string {
	h, err := os.Hostname()
	h = strings.TrimSpace(h)
	if err != nil || h == "" {
		return "Windows 工作站"
	}
	return h
}

func generateTLSCert() (tls.Certificate, []byte, []byte, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, nil, err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return tls.Certificate{}, nil, nil, err
	}
	now := time.Now()
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: "FrameDesk Device"},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, nil, nil, err
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return tls.Certificate{}, nil, nil, err
	}
	cert := tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
	return cert, der, keyDER, nil
}

func (s *Store) initialize() error {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	cert, der, _, err := generateTLSCert()
	if err != nil {
		return err
	}
	s.name = hostName()
	s.pub = pub
	s.priv = priv
	s.pubHex = hex.EncodeToString(pub)
	s.deviceID = Fingerprint(s.pubHex)
	s.tlsCert = cert
	s.certDER = der
	sum := sha256.Sum256(der)
	s.certHash = hex.EncodeToString(sum[:])
	return nil
}

func (s *Store) load(raw []byte) error {
	var f stateFile
	if err := json.Unmarshal(raw, &f); err != nil {
		return err
	}
	pubBytes, err := hex.DecodeString(f.PubKey)
	if err != nil || len(pubBytes) != ed25519.PublicKeySize {
		return errors.New("invalid public key")
	}
	privEnc, err := base64.StdEncoding.DecodeString(f.PrivBlob)
	if err != nil {
		return err
	}
	seed, err := unprotectBytes(privEnc)
	if err != nil || len(seed) != ed25519.SeedSize {
		return errors.New("invalid private key")
	}
	priv := ed25519.NewKeyFromSeed(seed)
	if !priv.Public().(ed25519.PublicKey).Equal(ed25519.PublicKey(pubBytes)) {
		return errors.New("keypair mismatch")
	}
	certDER, err := base64.StdEncoding.DecodeString(f.TLSCertDER)
	if err != nil || len(certDER) == 0 {
		return errors.New("invalid tls cert")
	}
	parsedCert, err := x509.ParseCertificate(certDER)
	if err != nil {
		return err
	}
	keyEnc, err := base64.StdEncoding.DecodeString(f.TLSKeyBlob)
	if err != nil {
		return err
	}
	keyDER, err := unprotectBytes(keyEnc)
	if err != nil {
		return err
	}
	tlsKey, err := x509.ParseECPrivateKey(keyDER)
	if err != nil {
		return err
	}
	s.name = strings.TrimSpace(f.DeviceName)
	if s.name == "" {
		s.name = hostName()
	}
	s.pub = ed25519.PublicKey(pubBytes)
	s.priv = priv
	s.pubHex = strings.ToLower(f.PubKey)
	s.deviceID = Fingerprint(s.pubHex)
	if time.Now().Add(30 * 24 * time.Hour).After(parsedCert.NotAfter) {
		cert, der, _, err := generateTLSCert()
		if err != nil {
			return err
		}
		s.tlsCert = cert
		s.certDER = der
	} else {
		s.tlsCert = tls.Certificate{Certificate: [][]byte{certDER}, PrivateKey: tlsKey}
		s.certDER = certDER
	}
	sum := sha256.Sum256(s.certDER)
	s.certHash = hex.EncodeToString(sum[:])
	s.peers = make(map[string]Peer, len(f.Peers))
	for _, p := range f.Peers {
		k := strings.ToLower(strings.TrimSpace(p.PubKey))
		if b, err := hex.DecodeString(k); err == nil && len(b) == ed25519.PublicKeySize {
			p.PubKey = k
			p.DeviceID = Fingerprint(k)
			s.peers[k] = p
		}
	}
	return nil
}

func (s *Store) saveLocked() error {
	privEnc, err := protectBytes(s.priv.Seed())
	if err != nil {
		return err
	}
	ecKey, ok := s.tlsCert.PrivateKey.(*ecdsa.PrivateKey)
	if !ok {
		return errors.New("unexpected tls key type")
	}
	keyDER, err := x509.MarshalECPrivateKey(ecKey)
	if err != nil {
		return err
	}
	keyEnc, err := protectBytes(keyDER)
	if err != nil {
		return err
	}
	peers := make([]Peer, 0, len(s.peers))
	for _, p := range s.peers {
		peers = append(peers, p)
	}
	sort.Slice(peers, func(i, j int) bool { return peers[i].TrustedAt.Before(peers[j].TrustedAt) })
	f := stateFile{
		Version:    1,
		DeviceName: s.name,
		PubKey:     s.pubHex,
		PrivBlob:   base64.StdEncoding.EncodeToString(privEnc),
		TLSCertDER: base64.StdEncoding.EncodeToString(s.certDER),
		TLSKeyBlob: base64.StdEncoding.EncodeToString(keyEnc),
		Peers:      peers,
	}
	raw, err := json.MarshalIndent(f, "", "  ")
	if err != nil {
		return err
	}
	tmp := s.path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, s.path)
}

func (s *Store) DeviceName() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.name
}

func (s *Store) DeviceID() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.deviceID
}

func (s *Store) PublicKeyHex() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.pubHex
}

func (s *Store) TLSCertificate() (tls.Certificate, string) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.tlsCert, s.certHash
}

func (s *Store) SignHostChallenge(nonce, certHash string) string {
	s.mu.RLock()
	priv := s.priv
	s.mu.RUnlock()
	msg := hostChallengePayload(nonce, certHash)
	return hex.EncodeToString(ed25519.Sign(priv, msg))
}

func (s *Store) SignClientPair(nonce, certHash, sdpFingerprint string) string {
	s.mu.RLock()
	priv := s.priv
	s.mu.RUnlock()
	msg := clientPairPayload(nonce, certHash, sdpFingerprint)
	return hex.EncodeToString(ed25519.Sign(priv, msg))
}

func (s *Store) List() []Peer {
	s.mu.RLock()
	defer s.mu.RUnlock()
	list := make([]Peer, 0, len(s.peers))
	for _, p := range s.peers {
		list = append(list, p)
	}
	sort.Slice(list, func(i, j int) bool {
		if !list[i].LastSeen.Equal(list[j].LastSeen) {
			return list[i].LastSeen.After(list[j].LastSeen)
		}
		return list[i].TrustedAt.After(list[j].TrustedAt)
	})
	return list
}

func (s *Store) Get(pubHex string) (Peer, bool) {
	k := strings.ToLower(strings.TrimSpace(pubHex))
	s.mu.RLock()
	defer s.mu.RUnlock()
	p, ok := s.peers[k]
	return p, ok
}

func (s *Store) Trust(p Peer) error {
	k := strings.ToLower(strings.TrimSpace(p.PubKey))
	b, err := hex.DecodeString(k)
	if err != nil || len(b) != ed25519.PublicKeySize {
		return errors.New("invalid peer public key")
	}
	now := time.Now().UTC()
	p.PubKey = k
	p.DeviceID = Fingerprint(k)
	p.Name = sanitizeName(p.Name)
	if p.TrustedAt.IsZero() {
		p.TrustedAt = now
	}
	p.LastSeen = now
	s.mu.Lock()
	defer s.mu.Unlock()
	s.peers[k] = p
	return s.saveLocked()
}

func (s *Store) Touch(pubHex, name, addr string) error {
	k := strings.ToLower(strings.TrimSpace(pubHex))
	s.mu.Lock()
	defer s.mu.Unlock()
	p, ok := s.peers[k]
	if !ok {
		return nil
	}
	if clean := sanitizeName(name); clean != "" {
		p.Name = clean
	}
	if addr != "" {
		p.LastAddr = addr
	}
	p.LastSeen = time.Now().UTC()
	s.peers[k] = p
	return s.saveLocked()
}

func (s *Store) Revoke(pubHex string) error {
	k := strings.ToLower(strings.TrimSpace(pubHex))
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.peers[k]; !ok {
		return nil
	}
	delete(s.peers, k)
	return s.saveLocked()
}

func sanitizeName(s string) string {
	s = strings.TrimSpace(s)
	if len(s) > 64 {
		s = string([]rune(s)[:min(len([]rune(s)), 64)])
	}
	if s == "" {
		return "未知设备"
	}
	return s
}

func Fingerprint(pubHex string) string {
	b, err := hex.DecodeString(strings.ToLower(strings.TrimSpace(pubHex)))
	if err != nil || len(b) != ed25519.PublicKeySize {
		return ""
	}
	sum := sha256.Sum256(b)
	h := strings.ToUpper(hex.EncodeToString(sum[:8]))
	return fmt.Sprintf("%s %s %s %s", h[0:4], h[4:8], h[8:12], h[12:16])
}

func hostChallengePayload(nonce, certHash string) []byte {
	return []byte("framedesk-host-v2|" + strings.ToLower(nonce) + "|" + strings.ToLower(certHash))
}

func clientPairPayload(nonce, certHash, sdpFingerprint string) []byte {
	return []byte("framedesk-client-v2|" + strings.ToLower(nonce) + "|" + strings.ToLower(certHash) + "|" + strings.ToUpper(sdpFingerprint))
}

func VerifyHostChallenge(pubHex, nonce, certHash, sigHex string) bool {
	pub, err := hex.DecodeString(strings.ToLower(strings.TrimSpace(pubHex)))
	if err != nil || len(pub) != ed25519.PublicKeySize {
		return false
	}
	sig, err := hex.DecodeString(strings.ToLower(strings.TrimSpace(sigHex)))
	if err != nil || len(sig) != ed25519.SignatureSize {
		return false
	}
	return ed25519.Verify(ed25519.PublicKey(pub), hostChallengePayload(nonce, certHash), sig)
}

func VerifyClientPair(pubHex, nonce, certHash, sdpFingerprint, sigHex string) bool {
	pub, err := hex.DecodeString(strings.ToLower(strings.TrimSpace(pubHex)))
	if err != nil || len(pub) != ed25519.PublicKeySize {
		return false
	}
	sig, err := hex.DecodeString(strings.ToLower(strings.TrimSpace(sigHex)))
	if err != nil || len(sig) != ed25519.SignatureSize {
		return false
	}
	return ed25519.Verify(ed25519.PublicKey(pub), clientPairPayload(nonce, certHash, sdpFingerprint), sig)
}
