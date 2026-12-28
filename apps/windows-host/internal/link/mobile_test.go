package link

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"

	"framedesk/internal/trust"
)

func TestMobileRoutesAndSameOriginSecurity(t *testing.T) {
	store, err := trust.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	h, err := ListenLoopback(store, UI{}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan string, 1)
	go func() { done <- h.Serve() }()
	defer func() {
		h.Stop()
		<-done
	}()

	client := &http.Client{
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS13},
		},
	}
	base := "https://" + h.Addr()

	// 1. Mobile PWA routes return 200 with expected content types
	for path, wantCT := range map[string]string{
		"/":                     "text/html",
		"/mobile":               "text/html",
		"/manifest.webmanifest": "application/manifest+json",
		"/icon.svg":             "image/svg+xml",
	} {
		resp, err := client.Get(base + path)
		if err != nil {
			t.Fatalf("GET %s failed: %v", path, err)
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != 200 {
			t.Fatalf("GET %s status = %d, want 200", path, resp.StatusCode)
		}
		if ct := resp.Header.Get("Content-Type"); !strings.Contains(ct, wantCT) {
			t.Fatalf("GET %s Content-Type = %q, want %q", path, ct, wantCT)
		}
		if path == "/mobile" && !strings.Contains(string(body), "LuXianCrypto") {
			t.Fatal("/mobile response missing embedded mobile controller script")
		}
	}

	// 2. Same-origin POST /challenge succeeds and returns CertHash + valid signature
	req, _ := http.NewRequest("POST", base+"/challenge", bytes.NewReader([]byte("{}")))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", base)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var ch challengeResponse
	if err := json.NewDecoder(resp.Body).Decode(&ch); err != nil {
		resp.Body.Close()
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("same-origin POST /challenge status = %d, want 200", resp.StatusCode)
	}
	if len(ch.CertHash) != 64 || len(ch.Nonce) != 64 {
		t.Fatalf("invalid challenge fields: certHash=%d nonce=%d", len(ch.CertHash), len(ch.Nonce))
	}
	if !trust.VerifyHostChallenge(ch.DevicePub, ch.Nonce, ch.CertHash, ch.Sig) {
		t.Fatal("host challenge signature verification failed")
	}

	// 3. Cross-origin POST /challenge is strictly blocked (CSRF protection)
	badReq, _ := http.NewRequest("POST", base+"/challenge", bytes.NewReader([]byte("{}")))
	badReq.Header.Set("Content-Type", "application/json")
	badReq.Header.Set("Origin", "https://evil.example")
	badResp, err := client.Do(badReq)
	if err != nil {
		t.Fatal(err)
	}
	badResp.Body.Close()
	if badResp.StatusCode != 403 {
		t.Fatalf("cross-origin POST /challenge status = %d, want 403", badResp.StatusCode)
	}

	// 4. Cross-language Ed25519 interop: embedded mobile JS LuXianCrypto <-> Go trust.Store
	const jscPath = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc"
	if runtime.GOOS == "darwin" {
		if _, err := os.Stat(jscPath); err == nil {
			rawHTML, err := mobileAssets.ReadFile("mobile_assets/index.html")
			if err != nil {
				t.Fatal(err)
			}
			re := regexp.MustCompile(`(?s)const LuXianCrypto = \(\(\) => \{.*?\}\)\(\);`)
			block := re.FindString(string(rawHTML))
			if block == "" {
				t.Fatal("could not extract LuXianCrypto from mobile_assets/index.html")
			}
			sdpFP := strings.Repeat("AB", 32)
			js := fmt.Sprintf(`
function TextEncoder() {}
TextEncoder.prototype.encode = function(s) {
  const b = [];
  for (let i = 0; i < s.length; i++) b.push(s.charCodeAt(i) & 0xff);
  return new Uint8Array(b);
};
%s
const okHost = LuXianCrypto.verify(
  LuXianCrypto.fromHex(%q),
  LuXianCrypto.enc.encode("framedesk-host-v2|" + %q + "|" + %q),
  LuXianCrypto.fromHex(%q)
);
if (!okHost) throw new Error("JS failed to verify Go host challenge");
const seed = LuXianCrypto.fromHex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60");
const pubHex = LuXianCrypto.toHex(LuXianCrypto.publicKeyFromSeed(seed));
const payload = LuXianCrypto.enc.encode("framedesk-client-v2|" + %q + "|" + %q + "|" + %q);
const sigHex = LuXianCrypto.toHex(LuXianCrypto.sign(seed, payload));
print(pubHex + "|" + sigHex + "|" + LuXianCrypto.fingerprint(pubHex));
`, block, ch.DevicePub, strings.ToLower(ch.Nonce), strings.ToLower(ch.CertHash), ch.Sig,
				strings.ToLower(ch.Nonce), strings.ToLower(ch.CertHash), sdpFP)
			jsFile := filepath.Join(t.TempDir(), "interop.js")
			if err := os.WriteFile(jsFile, []byte(js), 0600); err != nil {
				t.Fatal(err)
			}
			out, err := exec.Command(jscPath, jsFile).CombinedOutput()
			if err != nil {
				t.Fatalf("jsc interop failed: %v\n%s", err, out)
			}
			parts := strings.Split(strings.TrimSpace(string(out)), "|")
			if len(parts) != 3 {
				t.Fatalf("unexpected jsc output: %q", out)
			}
			jsPub, jsSig, jsFP := parts[0], parts[1], parts[2]
			if !trust.VerifyClientPair(jsPub, ch.Nonce, ch.CertHash, sdpFP, jsSig) {
				t.Fatal("Go trust.VerifyClientPair rejected JS Ed25519 signature")
			}
			if gotFP := trust.Fingerprint(jsPub); gotFP != jsFP {
				t.Fatalf("fingerprint mismatch: Go=%q JS=%q", gotFP, jsFP)
			}
		}
	}
}
