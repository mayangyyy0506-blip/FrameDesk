package link

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"time"
)

const DefaultICETCPPort = 47990

var directSTUNDomains = []string{
	"stun.hitv.com",
	"stun.miwifi.com",
	"stun.chat.bilibili.com",
}

var directPublicDNS = []string{
	"223.5.5.5:53",
	"119.29.29.29:53",
}

type directProbeCache struct {
	mu        sync.Mutex
	localAddr netip.Addr
	stunURLs  []string
	publicIP  string
	updatedAt time.Time
}

var wanEndpointCache directProbeCache

// isPublicRoutableIPv4 rejects Clash/Mihomo Fake-IP TUN (198.18.0.0/15), RFC1918, CGNAT (100.64.0.0/10),
// link-local, loopback, and multicast addresses.
func isPublicRoutableIPv4(addr netip.Addr) bool {
	if !addr.IsValid() || !addr.Is4() {
		return false
	}
	b := addr.As4()
	if b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224 {
		return false
	}
	if b[0] == 192 && b[1] == 168 {
		return false
	}
	if b[0] == 172 && b[1] >= 16 && b[1] <= 31 {
		return false
	}
	if b[0] == 100 && b[1] >= 64 && b[1] <= 127 {
		return false
	}
	if b[0] == 169 && b[1] == 254 {
		return false
	}
	if b[0] == 198 && (b[1] == 18 || b[1] == 19) {
		return false
	}
	return true
}

func isPublicRoutableIPv4Str(s string) bool {
	a, err := netip.ParseAddr(strings.TrimSpace(s))
	return err == nil && isPublicRoutableIPv4(a)
}

// isUsableWANInterfaceIP strictly filters out Windows virtual TUN/VPN/WSL/Hyper-V adapters
// (e.g. Clash Wintun 198.18.0.1, WSL2 172.x, Tailscale 100.x) so Pion WebRTC ONLY gathers
// candidates on the chosen physical LAN NIC (preferredLocal) and global unicast IPv6 (2000::/3).
func isUsableWANInterfaceIP(stdIP net.IP, preferredLocal netip.Addr) bool {
	addr, ok := netip.AddrFromSlice(stdIP)
	if !ok {
		return false
	}
	addr = addr.Unmap()
	if addr.IsLoopback() || addr.IsLinkLocalUnicast() || addr.IsMulticast() || addr.IsUnspecified() {
		return false
	}
	if addr.Is4() {
		b := addr.As4()
		if b[0] == 198 && (b[1] == 18 || b[1] == 19) {
			return false
		}
		if b[0] == 100 && b[1] >= 64 && b[1] <= 127 {
			return false
		}
		if preferredLocal.IsValid() && preferredLocal.Is4() && !preferredLocal.IsLoopback() {
			return addr == preferredLocal
		}
		return true
	}
	// IPv6: allow only global unicast 2000::/3 (exclude Teredo 2001:0000::/32 & 6to4 2002::/16 tunnels)
	b16 := addr.As16()
	if (b16[0] & 0xE0) != 0x20 {
		return false
	}
	if b16[0] == 0x20 && b16[1] == 0x01 && b16[2] == 0x00 && b16[3] == 0x00 {
		return false // Teredo virtual tunnel
	}
	if b16[0] == 0x20 && b16[1] == 0x02 {
		return false // 6to4 tunnel
	}
	return true
}

func isBogusTUNAddrStr(raw string) bool {
	ip := strings.ToLower(strings.TrimSpace(raw))
	if strings.HasPrefix(ip, "198.18.") ||
		strings.HasPrefix(ip, "198.19.") ||
		strings.HasPrefix(ip, "169.254.") ||
		strings.HasPrefix(ip, "fe80:") {
		return true
	}
	if addr, err := netip.ParseAddr(ip); err == nil && addr.Is6() {
		b := addr.As16()
		if (b[0] & 0xFE) == 0xFC { // RFC 4193 fc00::/7 ULA (e.g. Clash/Mihomo fdfe:dcba:9876::1)
			return true
		}
	}
	return false
}

func isBogusTUNCandidateLine(line string) bool {
	trimmed := strings.TrimSpace(line)
	body := strings.TrimPrefix(trimmed, "a=")
	if !strings.HasPrefix(body, "candidate:") {
		return false
	}
	fields := strings.Fields(body)
	if len(fields) < 6 {
		return false
	}
	if isBogusTUNAddrStr(fields[4]) {
		return true
	}
	for i := 0; i+1 < len(fields); i++ {
		if strings.EqualFold(fields[i], "raddr") && isBogusTUNAddrStr(fields[i+1]) {
			return true
		}
	}
	return false
}

// sanitizeAndInjectTCPSDP strips bogus Clash Fake-IP TUN candidates and injects our mapped
// Public IPv4 passive WebRTC ICE-TCP candidate so Company Wi-Fi blocking 100% of UDP connects over TCP.
func sanitizeAndInjectTCPSDP(sdp, publicIPv4 string, extTCPPort int) (cleanSDP string, injectedCandidate string) {
	rawLines := strings.Split(strings.ReplaceAll(sdp, "\r\n", "\n"), "\n")
	filtered := make([]string, 0, len(rawLines)+2)
	for _, l := range rawLines {
		if isBogusTUNCandidateLine(l) {
			continue
		}
		filtered = append(filtered, l)
	}
	if !isPublicRoutableIPv4Str(publicIPv4) || extTCPPort <= 0 || extTCPPort > 65535 {
		return strings.Join(filtered, "\r\n"), ""
	}
	synth := fmt.Sprintf("candidate:8888881 1 tcp 1518280447 %s %d typ host tcptype passive generation 0", publicIPv4, extTCPPort)
	needle := fmt.Sprintf("%s %d typ host tcptype passive", publicIPv4, extTCPPort)
	for _, l := range filtered {
		if strings.Contains(l, needle) {
			return strings.Join(filtered, "\r\n"), synth
		}
	}
	sdpLine := "a=" + synth
	out := make([]string, 0, len(filtered)+1)
	seenFirstMedia := false
	inserted := false
	for _, l := range filtered {
		if strings.HasPrefix(l, "m=") {
			if seenFirstMedia && !inserted {
				out = append(out, sdpLine)
				inserted = true
			}
			seenFirstMedia = true
		}
		if seenFirstMedia && !inserted && strings.HasPrefix(l, "a=end-of-candidates") {
			out = append(out, sdpLine)
			inserted = true
		}
		out = append(out, l)
	}
	if seenFirstMedia && !inserted {
		if len(out) > 0 && out[len(out)-1] == "" {
			out[len(out)-1] = sdpLine
			out = append(out, "")
		} else {
			out = append(out, sdpLine)
		}
	}
	return strings.Join(out, "\r\n"), synth
}

// resolveDirectWANEndpoints binds UDP directly to localAddr (bypassing Clash/v2rayN TUN virtual adapters!)
// to resolve real STUN IPv4 literals via 223.5.5.5 / 119.29.29.29 and discover the router's true Public IPv4.
func resolveDirectWANEndpoints(localAddr netip.Addr) (stunURLs []string, publicIPv4 string) {
	if !localAddr.IsValid() || !localAddr.Is4() || localAddr.IsLoopback() {
		for _, d := range directSTUNDomains {
			stunURLs = append(stunURLs, "stun:"+d+":3478")
		}
		return stunURLs, ""
	}

	wanEndpointCache.mu.Lock()
	if wanEndpointCache.localAddr == localAddr && time.Since(wanEndpointCache.updatedAt) < 5*time.Minute && len(wanEndpointCache.stunURLs) > 0 {
		u, p := append([]string(nil), wanEndpointCache.stunURLs...), wanEndpointCache.publicIP
		wanEndpointCache.mu.Unlock()
		return u, p
	}
	wanEndpointCache.mu.Unlock()

	var literalIPs []string
	seen := make(map[string]bool)
	for _, domain := range directSTUNDomains {
		if ip := queryDirectDNSA(localAddr, domain); ip != "" && !seen[ip] {
			seen[ip] = true
			literalIPs = append(literalIPs, ip)
		}
	}
	pubIP := ""
	for _, ip := range literalIPs {
		if discovered := queryDirectSTUNPublicIP(localAddr, ip, 3478); discovered != "" {
			pubIP = discovered
			break
		}
	}
	for _, ip := range literalIPs {
		stunURLs = append(stunURLs, "stun:"+ip+":3478")
	}
	for _, d := range directSTUNDomains {
		stunURLs = append(stunURLs, "stun:"+d+":3478")
	}

	if len(literalIPs) > 0 {
		wanEndpointCache.mu.Lock()
		wanEndpointCache.localAddr = localAddr
		wanEndpointCache.stunURLs = append([]string(nil), stunURLs...)
		wanEndpointCache.publicIP = pubIP
		wanEndpointCache.updatedAt = time.Now()
		wanEndpointCache.mu.Unlock()
	}
	return stunURLs, pubIP
}

func queryDirectDNSA(localAddr netip.Addr, domain string) string {
	for _, server := range directPublicDNS {
		dst, err := net.ResolveUDPAddr("udp4", server)
		if err != nil {
			continue
		}
		conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: localAddr.AsSlice(), Port: 0})
		if err != nil {
			continue
		}
		var txid [2]byte
		_, _ = rand.Read(txid[:])
		pkt := []byte{txid[0], txid[1], 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
		valid := true
		for _, label := range strings.Split(domain, ".") {
			if len(label) == 0 || len(label) > 63 {
				valid = false
				break
			}
			pkt = append(pkt, byte(len(label)))
			pkt = append(pkt, label...)
		}
		if !valid {
			conn.Close()
			return ""
		}
		pkt = append(pkt, 0x00, 0x00, 0x01, 0x00, 0x01)
		_ = conn.SetDeadline(time.Now().Add(700 * time.Millisecond))
		_, err = conn.WriteToUDP(pkt, dst)
		if err != nil {
			conn.Close()
			continue
		}
		var rx [512]byte
		n, _, err := conn.ReadFromUDP(rx[:])
		conn.Close()
		if err != nil || n < 28 || rx[0] != txid[0] || rx[1] != txid[1] {
			continue
		}
		if ip := parseDNSARecord(rx[:n]); ip != "" {
			return ip
		}
	}
	return ""
}

func parseDNSARecord(msg []byte) string {
	if len(msg) < 12 {
		return ""
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	if an == 0 {
		return ""
	}
	idx := 12
	skipName := func() bool {
		for jumps := 0; idx < len(msg) && jumps < 16; jumps++ {
			l := int(msg[idx])
			if l == 0 {
				idx++
				return true
			}
			if (l & 0xC0) == 0xC0 {
				idx += 2
				return idx <= len(msg)
			}
			idx += 1 + l
		}
		return false
	}
	for i := 0; i < qd; i++ {
		if !skipName() || idx+4 > len(msg) {
			return ""
		}
		idx += 4
	}
	for i := 0; i < an; i++ {
		if !skipName() || idx+10 > len(msg) {
			return ""
		}
		rtype := binary.BigEndian.Uint16(msg[idx : idx+2])
		rdlen := int(binary.BigEndian.Uint16(msg[idx+8 : idx+10]))
		idx += 10
		if idx+rdlen > len(msg) {
			return ""
		}
		if rtype == 1 && rdlen == 4 {
			addr := netip.AddrFrom4([4]byte{msg[idx], msg[idx+1], msg[idx+2], msg[idx+3]})
			if isPublicRoutableIPv4(addr) {
				return addr.String()
			}
		}
		idx += rdlen
	}
	return ""
}

func queryDirectSTUNPublicIP(localAddr netip.Addr, stunIP string, port int) string {
	dst, err := net.ResolveUDPAddr("udp4", fmt.Sprintf("%s:%d", stunIP, port))
	if err != nil {
		return ""
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: localAddr.AsSlice(), Port: 0})
	if err != nil {
		return ""
	}
	defer conn.Close()
	var req [20]byte
	binary.BigEndian.PutUint16(req[0:2], 0x0001)
	binary.BigEndian.PutUint16(req[2:4], 0x0000)
	binary.BigEndian.PutUint32(req[4:8], 0x2112A442)
	_, _ = rand.Read(req[8:20])

	_ = conn.SetDeadline(time.Now().Add(900 * time.Millisecond))
	if _, err := conn.WriteToUDP(req[:], dst); err != nil {
		return ""
	}
	var rx [512]byte
	n, _, err := conn.ReadFromUDP(rx[:])
	if err != nil || n < 28 || rx[0] != 0x01 || rx[1] != 0x01 {
		return ""
	}
	for off := 20; off+4 <= n; {
		atype := binary.BigEndian.Uint16(rx[off : off+2])
		alen := int(binary.BigEndian.Uint16(rx[off+2 : off+4]))
		if off+4+alen > n {
			break
		}
		if atype == 0x0020 && alen >= 8 && rx[off+5] == 0x01 {
			addr := netip.AddrFrom4([4]byte{rx[off+8] ^ 0x21, rx[off+9] ^ 0x12, rx[off+10] ^ 0xA4, rx[off+11] ^ 0x42})
			if isPublicRoutableIPv4(addr) {
				return addr.String()
			}
		} else if atype == 0x0001 && alen >= 8 && rx[off+5] == 0x01 {
			addr := netip.AddrFrom4([4]byte{rx[off+8], rx[off+9], rx[off+10], rx[off+11]})
			if isPublicRoutableIPv4(addr) {
				return addr.String()
			}
		}
		off += 4 + ((alen + 3) & ^3)
	}
	return ""
}

// Automatic NAT-PMP + UPnP IGD TCP Port Mapper for Windows/Go Host
func (h *Host) runUPnPPortMapper(ctx context.Context, internalPort int) {
	if !h.addr.IsValid() || !h.addr.Is4() || h.addr.IsLoopback() || internalPort <= 0 {
		return
	}
	preferredExt := preferredDeviceExternalPort(h.store.DeviceID())
	mapOnce := func() {
		_, pubIP := resolveDirectWANEndpoints(h.addr)
		if pubIP != "" {
			h.mu.Lock()
			h.discoveredPublicIP = pubIP
			h.mu.Unlock()
		}
		gw := guessIPv4Gateway(h.addr)
		if gw != "" {
			if p := tryNATPMPTCP(h.addr, gw, internalPort, preferredExt); p > 0 {
				h.mu.Lock()
				h.mappedExtTCPPort = p
				h.mu.Unlock()
				return
			}
		}
		for _, cand := range []int{8444, preferredExt, internalPort} {
			if tryUPnPIGDTCP(ctx, h.addr, internalPort, cand) {
				h.mu.Lock()
				h.mappedExtTCPPort = cand
				h.mu.Unlock()
				return
			}
		}
	}
	mapOnce()
	tick := time.NewTicker(8 * time.Minute)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			mapOnce()
		}
	}
}

func preferredDeviceExternalPort(deviceID string) int {
	var h uint32 = 2166136261
	for i := 0; i < len(deviceID); i++ {
		h ^= uint32(deviceID[i])
		h *= 16777619
	}
	return 38000 + int(h%15000)
}

func guessIPv4Gateway(addr netip.Addr) string {
	if !addr.Is4() {
		return ""
	}
	b := addr.As4()
	return fmt.Sprintf("%d.%d.%d.1", b[0], b[1], b[2])
}

func tryNATPMPTCP(localAddr netip.Addr, gateway string, internalPort, externalPort int) int {
	dst, err := net.ResolveUDPAddr("udp4", gateway+":5351")
	if err != nil {
		return 0
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: localAddr.AsSlice(), Port: 0})
	if err != nil {
		return 0
	}
	defer conn.Close()

	var req [12]byte
	req[0] = 0
	req[1] = 2 // TCP mapping
	binary.BigEndian.PutUint16(req[4:6], uint16(internalPort))
	binary.BigEndian.PutUint16(req[6:8], uint16(externalPort))
	binary.BigEndian.PutUint32(req[8:12], 3600)

	_ = conn.SetDeadline(time.Now().Add(900 * time.Millisecond))
	if _, err := conn.WriteToUDP(req[:], dst); err != nil {
		return 0
	}
	var rx [32]byte
	n, _, err := conn.ReadFromUDP(rx[:])
	if err != nil || n < 16 || rx[1] != 130 || rx[2] != 0 || rx[3] != 0 {
		return 0
	}
	return int(binary.BigEndian.Uint16(rx[10:12]))
}

func tryUPnPIGDTCP(ctx context.Context, localAddr netip.Addr, internalPort, externalPort int) bool {
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: localAddr.AsSlice(), Port: 0})
	if err != nil {
		return false
	}
	defer conn.Close()

	mcast, _ := net.ResolveUDPAddr("udp4", "239.255.255.250:1900")
	for _, st := range []string{
		"urn:schemas-upnp-org:service:WANIPConnection:1",
		"urn:schemas-upnp-org:service:WANPPPConnection:1",
		"urn:schemas-upnp-org:device:InternetGatewayDevice:1",
	} {
		msg := "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: " + st + "\r\n\r\n"
		_, _ = conn.WriteToUDP([]byte(msg), mcast)
	}

	_ = conn.SetReadDeadline(time.Now().Add(1100 * time.Millisecond))
	var locURL *url.URL
	var rx [2048]byte
	for i := 0; i < 4; i++ {
		n, _, err := conn.ReadFromUDP(rx[:])
		if err != nil || n <= 0 {
			break
		}
		for _, line := range strings.Split(string(rx[:n]), "\r\n") {
			if len(line) > 9 && strings.EqualFold(line[:9], "location:") {
				u, err := url.Parse(strings.TrimSpace(line[9:]))
				if err == nil && u.Host != "" {
					if hAddr, err := netip.ParseAddr(u.Hostname()); err == nil && hAddr.IsPrivate() {
						locURL = u
						break
					}
				}
			}
		}
		if locURL != nil {
			break
		}
	}
	if locURL == nil {
		return false
	}

	dialer := &net.Dialer{
		Timeout:   2 * time.Second,
		LocalAddr: &net.TCPAddr{IP: localAddr.AsSlice(), Port: 0},
	}
	client := &http.Client{
		Timeout: 2500 * time.Millisecond,
		Transport: &http.Transport{
			Proxy:       nil, // Never send local router UPnP SOAP through system HTTP proxy!
			DialContext: dialer.DialContext,
		},
	}
	reqDesc, err := http.NewRequestWithContext(ctx, "GET", locURL.String(), nil)
	if err != nil {
		return false
	}
	respDesc, err := client.Do(reqDesc)
	if err != nil {
		return false
	}
	xmlBytes, _ := io.ReadAll(io.LimitReader(respDesc.Body, 128<<10))
	respDesc.Body.Close()
	if respDesc.StatusCode != 200 {
		return false
	}

	svcType, ctrlURL := parseIGDControlURL(string(xmlBytes), locURL)
	if ctrlURL == nil {
		return false
	}
	soap := fmt.Sprintf(`<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
<s:Body>
<u:AddPortMapping xmlns:u="%s">
<NewRemoteHost></NewRemoteHost>
<NewExternalPort>%d</NewExternalPort>
<NewProtocol>TCP</NewProtocol>
<NewInternalPort>%d</NewInternalPort>
<NewInternalClient>%s</NewInternalClient>
<NewEnabled>1</NewEnabled>
<NewPortMappingDescription>LuXian-Remote-TCP</NewPortMappingDescription>
<NewLeaseDuration>3600</NewLeaseDuration>
</u:AddPortMapping>
</s:Body>
</s:Envelope>`, svcType, externalPort, internalPort, localAddr.String())

	reqSOAP, err := http.NewRequestWithContext(ctx, "POST", ctrlURL.String(), bytes.NewReader([]byte(soap)))
	if err != nil {
		return false
	}
	reqSOAP.Header.Set("Content-Type", `text/xml; charset="utf-8"`)
	reqSOAP.Header.Set("SOAPAction", fmt.Sprintf(`"%s#AddPortMapping"`, svcType))
	respSOAP, err := client.Do(reqSOAP)
	if err != nil {
		return false
	}
	outBytes, _ := io.ReadAll(io.LimitReader(respSOAP.Body, 32<<10))
	respSOAP.Body.Close()
	outStr := string(outBytes)
	return respSOAP.StatusCode == 200 && strings.Contains(outStr, "AddPortMappingResponse") && !strings.Contains(outStr, "UPnPError")
}

func parseIGDControlURL(xml string, base *url.URL) (string, *url.URL) {
	for _, svc := range []string{
		"urn:schemas-upnp-org:service:WANIPConnection:2",
		"urn:schemas-upnp-org:service:WANIPConnection:1",
		"urn:schemas-upnp-org:service:WANPPPConnection:1",
	} {
		pos := strings.Index(xml, svc)
		if pos < 0 {
			continue
		}
		tail := xml[pos:]
		cStart := strings.Index(tail, "<controlURL>")
		cEnd := strings.Index(tail, "</controlURL>")
		if cStart < 0 || cEnd <= cStart+12 {
			continue
		}
		rel, err := url.Parse(strings.TrimSpace(tail[cStart+12 : cEnd]))
		if err == nil {
			return svc, base.ResolveReference(rel)
		}
	}
	return "", nil
}

// dialTCPWithLocalProxyFallback dials direct first; if overseas MQTT WSS port 8084/8884 is throttled
// or blocked directly on Windows, automatically tunnels via HTTP CONNECT through environment or common
// local Windows proxy ports (Clash / Clash Verge / Mihomo / v2rayN) so Windows signaling stays 100% online.
func dialTCPWithLocalProxyFallback(ctx context.Context, targetAddr string) (net.Conn, error) {
	directCtx, cancel := context.WithTimeout(ctx, 4500*time.Millisecond)
	dialer := &net.Dialer{Timeout: 4500 * time.Millisecond, KeepAlive: 30 * time.Second}
	conn, directErr := dialer.DialContext(directCtx, "tcp", targetAddr)
	cancel()
	if directErr == nil {
		return conn, nil
	}

	var proxyCandidates []string
	for _, envKey := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"} {
		if u, err := url.Parse(strings.TrimSpace(getenvSafe(envKey))); err == nil && u.Host != "" && (u.Scheme == "http" || u.Scheme == "") {
			proxyCandidates = append(proxyCandidates, u.Host)
		}
	}
	proxyCandidates = append(proxyCandidates, "127.0.0.1:7897", "127.0.0.1:7890", "127.0.0.1:10809")

	for _, proxyAddr := range proxyCandidates {
		pDialer := &net.Dialer{Timeout: 1200 * time.Millisecond, KeepAlive: 30 * time.Second}
		pConn, err := pDialer.DialContext(ctx, "tcp", proxyAddr)
		if err != nil {
			continue
		}
		_ = pConn.SetDeadline(time.Now().Add(4 * time.Second))
		connectReq := fmt.Sprintf("CONNECT %s HTTP/1.1\r\nHost: %s\r\nProxy-Connection: Keep-Alive\r\n\r\n", targetAddr, targetAddr)
		if _, err := pConn.Write([]byte(connectReq)); err != nil {
			pConn.Close()
			continue
		}
		br := bufio.NewReader(pConn)
		statusLine, err := br.ReadString('\n')
		if err != nil || !strings.Contains(statusLine, " 200") {
			pConn.Close()
			continue
		}
		ok := true
		for {
			line, err := br.ReadString('\n')
			if err != nil {
				ok = false
				break
			}
			if line == "\r\n" || line == "\n" {
				break
			}
		}
		if !ok {
			pConn.Close()
			continue
		}
		_ = pConn.SetDeadline(time.Time{})
		return pConn, nil
	}
	return nil, directErr
}

func getenvSafe(k string) string {
	v, _ := lookupEnv(k)
	return v
}
