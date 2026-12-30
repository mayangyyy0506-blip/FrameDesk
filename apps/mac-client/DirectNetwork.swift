import Foundation
import Darwin

/// Physical-NIC Direct Networking for LuXian MacHost:
/// 1. Bypasses Clash / Mihomo / Sing-box Fake-IP TUN (`198.18.0.0/15`, `utun*`) by binding
///    raw DNS & STUN probes directly to the physical BSD interface (`IP_BOUND_IF`, e.g. `en0`),
///    returning literal public STUN IPv4s (`stun:<real-ip>:3478`) and the router's true Public IPv4.
/// 2. Automatically maps a public TCP port on the home router via NAT-PMP or UPnP IGD (when enabled
///    on the router), or uses an optional user-forwarded TCP port.
/// 3. Bridges incoming public WebRTC ICE-TCP connections on fixed local port `47989` directly to
///    `libwebrtc`'s ephemeral passive TCP candidate port — enabling 0-cost, unlimited-traffic TCP
///    remote control even from strict company Wi-Fi networks that block 100% of UDP and have no IPv6.
enum DirectNetwork {
    private static let stunDomains = [
        "stun.hitv.com",
        "stun.miwifi.com",
        "stun.chat.bilibili.com"
    ]
    private static let publicDNS = ["223.5.5.5", "119.29.29.29"]

    struct ProbeCache {
        var localIP: String = ""
        var stunURLs: [String] = []
        var publicIPv4: String = ""
        var updatedAt: Date = .distantPast
    }
    private static let lock = NSLock()
    private static var cache = ProbeCache()

    /// Returns true if an IPv4 string is a real routable public IPv4 (rejects Fake-IP 198.18.0.0/15, RFC1918, CGNAT, loopback).
    static func isPublicRoutableIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        let a = parts[0], b = parts[1]
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 192 && b == 168 { return false }
        if a == 172 && (16...31).contains(b) { return false }
        if a == 100 && (64...127).contains(b) { return false }
        if a == 169 && b == 254 { return false }
        if a == 198 && (b == 18 || b == 19) { return false } // Clash / Mihomo Fake-IP TUN!
        return true
    }

    private static func isBogusTUNAddress(_ rawIP: String) -> Bool {
        let ip = rawIP.lowercased()
        if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") || ip.hasPrefix("169.254.") || ip.hasPrefix("fe80:") {
            return true
        }
        // RFC 4193 IPv6 ULA (fc00::/7, e.g. Clash/Mihomo/Sing-box TUN `fdfe:dcba:9876::1`)
        if ip.count >= 5 {
            let pfx = Array(ip.utf8.prefix(5))
            let isFCOrFD = pfx[0] == 0x66 && (pfx[1] == 0x63 || pfx[1] == 0x64) // "fc" or "fd"
            let isHex2 = (pfx[2] >= 0x30 && pfx[2] <= 0x39) || (pfx[2] >= 0x61 && pfx[2] <= 0x66)
            let isHex3 = (pfx[3] >= 0x30 && pfx[3] <= 0x39) || (pfx[3] >= 0x61 && pfx[3] <= 0x66)
            if isFCOrFD && isHex2 && isHex3 && pfx[4] == 0x3A { // ':'
                return true
            }
        }
        return false
    }

    /// Returns true if an SDP candidate line uses a virtual Fake-IP/ULA TUN (`198.18.0.0/15`, `fc00::/7` e.g. `fdfe:dcba::1`)
    /// either as its primary address OR as its `raddr` base socket (prevents Clash userspace TUN UDP NAT from hijacking real NIC srflx!).
    static func isBogusTUNCandidate(_ candLine: String) -> Bool {
        let trimmed = candLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.hasPrefix("a=") ? String(trimmed.dropFirst(2)) : trimmed
        guard body.hasPrefix("candidate:") else { return false }
        let parts = body.split(separator: " ")
        guard parts.count >= 6 else { return false }
        if isBogusTUNAddress(String(parts[4])) {
            return true
        }
        for i in 0..<(parts.count - 1) where parts[i].lowercased() == "raddr" {
            if isBogusTUNAddress(String(parts[i + 1])) {
                return true
            }
        }
        return false
    }

    /// Finds `libwebrtc`'s passive TCP candidate port on `localIP` from an SDP string.
    static func extractLocalPassiveTCPPort(fromSDP sdp: String, localIP: String) -> UInt16? {
        for rawLine in sdp.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = line.hasPrefix("a=") ? String(line.dropFirst(2)) : line
            guard body.hasPrefix("candidate:") else { continue }
            let parts = body.split(separator: " ")
            guard parts.count >= 8 else { continue }
            let proto = parts[2].lowercased()
            let ip = String(parts[4])
            guard proto == "tcp", ip == localIP, let port = UInt16(parts[5]), port > 0 else { continue }
            if body.lowercased().contains("tcptype passive") {
                return port
            }
        }
        return nil
    }

    /// Sanitizes outgoing Host SDP (strips `198.18.x.x` Fake-IP TUN candidates) and optionally injects
    /// the mapped Public IPv4 passive WebRTC ICE-TCP candidate into the primary bundled media section.
    static func sanitizeAndInjectTCP(sdp: String, publicIPv4: String, externalTCPPort: UInt16) -> (sdp: String, injectedCandidate: String?) {
        let rawLines = sdp.components(separatedBy: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
        var filtered: [String] = []
        filtered.reserveCapacity(rawLines.count + 2)
        for line in rawLines {
            if isBogusTUNCandidate(line) { continue }
            filtered.append(line)
        }
        guard isPublicRoutableIPv4(publicIPv4), externalTCPPort > 0 else {
            return (filtered.joined(separator: "\r\n"), nil)
        }
        let synth = "candidate:8888881 1 tcp 1518280447 \(publicIPv4) \(externalTCPPort) typ host tcptype passive generation 0"
        let sdpLine = "a=\(synth)"
        if filtered.contains(where: { $0.contains("\(publicIPv4) \(externalTCPPort) typ host tcptype passive") }) {
            return (filtered.joined(separator: "\r\n"), synth)
        }
        // Insert right after the first `a=candidate:` or before the second `m=` line (max-bundle uses first media section!)
        var inserted = false
        var out: [String] = []
        var seenFirstMedia = false
        for line in filtered {
            if line.hasPrefix("m=") {
                if seenFirstMedia && !inserted {
                    out.append(sdpLine)
                    inserted = true
                }
                seenFirstMedia = true
            }
            out.append(line)
            if seenFirstMedia && !inserted && line.hasPrefix("a= end-of-candidates") {
                out.insert(sdpLine, at: max(0, out.count - 1))
                inserted = true
            }
        }
        if seenFirstMedia && !inserted {
            if let lastIdx = out.lastIndex(where: { !$0.isEmpty }) {
                out.insert(sdpLine, at: lastIdx + 1)
            } else {
                out.append(sdpLine)
            }
        }
        return (out.joined(separator: "\r\n"), synth)
    }

    /// Finds the BSD physical interface index (e.g. `en0`) owning `localIP`.
    static func physicalInterfaceIndex(forLocalIP localIP: String) -> UInt32 {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return 0 }
        defer { freeifaddrs(first) }

        var fallbackIdx: UInt32 = 0
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("bridge") || name.hasPrefix("gif") || name.hasPrefix("stf") {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                let idx = if_nametoindex(name)
                if ip == localIP && idx > 0 {
                    return idx
                }
                if fallbackIdx == 0 && idx > 0 && ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.") {
                    fallbackIdx = idx
                }
            }
        }
        return fallbackIdx
    }

    /// Creates a POSIX IPv4 UDP socket bound directly to the physical interface (`IP_BOUND_IF`), bypassing all VPN/Clash `utun` routes.
    static func makePhysicalUDPSocket(localIP: String, ifIndex: UInt32, timeoutMs: Int = 1200) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }
        if ifIndex > 0 {
            var idx = ifIndex
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }
        var tv = timeval(tv_sec: timeoutMs / 1000, tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        if !localIP.isEmpty && localIP != "0.0.0.0" {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            if inet_pton(AF_INET, localIP, &addr.sin_addr) == 1 {
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        return fd
    }

    /// Queries AliDNS / DNSPod directly over physical NIC for real `A` record IPv4 (immune to Clash Fake-IP 198.18.x.x!).
    private static func queryDirectDNSA(domain: String, localIP: String, ifIndex: UInt32) -> String? {
        for dnsServer in publicDNS {
            let fd = makePhysicalUDPSocket(localIP: localIP, ifIndex: ifIndex, timeoutMs: 700)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }

            var txid = [UInt8](repeating: 0, count: 2)
            _ = SecRandomCopyBytes(kSecRandomDefault, 2, &txid)
            var pkt = Data([txid[0], txid[1], 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
            for label in domain.split(separator: ".") {
                let bytes = Array(label.utf8)
                guard !bytes.isEmpty && bytes.count < 64 else { return nil }
                pkt.append(UInt8(bytes.count))
                pkt.append(contentsOf: bytes)
            }
            pkt.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01])

            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = UInt16(53).bigEndian
            guard inet_pton(AF_INET, dnsServer, &dst.sin_addr) == 1 else { continue }

            let sent = pkt.withUnsafeBytes { rawBuf -> Int in
                withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sent == pkt.count else { continue }

            var rx = [UInt8](repeating: 0, count: 512)
            let n = recv(fd, &rx, rx.count, 0)
            guard n >= 28, rx[0] == txid[0], rx[1] == txid[1] else { continue }
            if let ip = parseDNSARecord(Data(rx[0..<n])), isPublicRoutableIPv4(ip) {
                return ip
            }
        }
        return nil
    }

    private static func parseDNSARecord(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12 else { return nil }
        let qdCount = (Int(bytes[4]) << 8) | Int(bytes[5])
        let anCount = (Int(bytes[6]) << 8) | Int(bytes[7])
        guard anCount > 0 else { return nil }
        var idx = 12

        func skipName(_ i: inout Int) -> Bool {
            var jumps = 0
            while i < bytes.count && jumps < 16 {
                let len = Int(bytes[i])
                if len == 0 { i += 1; return true }
                if (len & 0xC0) == 0xC0 { i += 2; return i <= bytes.count }
                i += 1 + len
                jumps += 1
            }
            return false
        }

        for _ in 0..<qdCount {
            guard skipName(&idx), idx + 4 <= bytes.count else { return nil }
            idx += 4
        }
        for _ in 0..<anCount {
            guard skipName(&idx), idx + 10 <= bytes.count else { return nil }
            let rtype = (Int(bytes[idx]) << 8) | Int(bytes[idx + 1])
            let rdlen = (Int(bytes[idx + 8]) << 8) | Int(bytes[idx + 9])
            idx += 10
            guard idx + rdlen <= bytes.count else { return nil }
            if rtype == 1 && rdlen == 4 {
                let ip = "\(bytes[idx]).\(bytes[idx + 1]).\(bytes[idx + 2]).\(bytes[idx + 3])"
                if isPublicRoutableIPv4(ip) { return ip }
            }
            idx += rdlen
        }
        return nil
    }

    /// Queries a real STUN IPv4 directly on the physical NIC to discover our router's true Public IPv4.
    private static func queryDirectSTUNPublicIP(stunIP: String, port: UInt16 = 3478, localIP: String, ifIndex: UInt32) -> String? {
        let fd = makePhysicalUDPSocket(localIP: localIP, ifIndex: ifIndex, timeoutMs: 900)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var tid = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, 12, &tid)
        var req = Data([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42])
        req.append(contentsOf: tid)

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = port.bigEndian
        guard inet_pton(AF_INET, stunIP, &dst.sin_addr) == 1 else { return nil }

        let sent = req.withUnsafeBytes { rawBuf -> Int in
            withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == 20 else { return nil }

        var rx = [UInt8](repeating: 0, count: 512)
        let n = recv(fd, &rx, rx.count, 0)
        guard n >= 28, rx[0] == 0x01, rx[1] == 0x01 else { return nil }

        var off = 20
        while off + 4 <= n {
            let atype = (Int(rx[off]) << 8) | Int(rx[off + 1])
            let alen = (Int(rx[off + 2]) << 8) | Int(rx[off + 3])
            guard off + 4 + alen <= n else { break }
            if atype == 0x0020 && alen >= 8 && rx[off + 5] == 0x01 { // XOR-MAPPED-ADDRESS IPv4
                let b0 = rx[off + 8] ^ 0x21
                let b1 = rx[off + 9] ^ 0x12
                let b2 = rx[off + 10] ^ 0xA4
                let b3 = rx[off + 11] ^ 0x42
                let ip = "\(b0).\(b1).\(b2).\(b3)"
                if isPublicRoutableIPv4(ip) { return ip }
            } else if atype == 0x0001 && alen >= 8 && rx[off + 5] == 0x01 { // MAPPED-ADDRESS IPv4
                let ip = "\(rx[off + 8]).\(rx[off + 9]).\(rx[off + 10]).\(rx[off + 11])"
                if isPublicRoutableIPv4(ip) { return ip }
            }
            off += 4 + ((alen + 3) & ~3)
        }
        return nil
    }

    /// Resolves literal IPv4 STUN URLs (`stun:<real-ip>:3478`, immune to Clash Fake-IP!) and discovers true Public IPv4.
    static func resolveWANEndpoints(localIP: String) -> (stunURLs: [String], publicIPv4: String) {
        lock.lock()
        if cache.localIP == localIP && Date().timeIntervalSince(cache.updatedAt) < 300 && !cache.stunURLs.isEmpty {
            let snap = (cache.stunURLs, cache.publicIPv4)
            lock.unlock()
            return snap
        }
        lock.unlock()

        let ifIdx = physicalInterfaceIndex(forLocalIP: localIP)
        var literalIPs: [String] = []
        for domain in stunDomains {
            if let ip = queryDirectDNSA(domain: domain, localIP: localIP, ifIndex: ifIdx), !literalIPs.contains(ip) {
                literalIPs.append(ip)
            }
        }
        var pubIP = ""
        for ip in literalIPs {
            if let discovered = queryDirectSTUNPublicIP(stunIP: ip, localIP: localIP, ifIndex: ifIdx) {
                pubIP = discovered
                break
            }
        }
        var urls = literalIPs.map { "stun:\($0):3478" }
        for d in stunDomains {
            urls.append("stun:\(d):3478")
        }

        lock.lock()
        if !literalIPs.isEmpty {
            cache = ProbeCache(localIP: localIP, stunURLs: urls, publicIPv4: pubIP, updatedAt: Date())
        }
        lock.unlock()
        return (urls, pubIP)
    }

    static func refreshAsync(localIP: String, completion: ((String) -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async {
            let (_, pub) = resolveWANEndpoints(localIP: localIP)
            completion?(pub)
        }
    }
}

/// Fixed-port TCP forwarder (`0.0.0.0:47989`) that relays incoming public WebRTC ICE-TCP connections
/// directly to `libwebrtc`'s ephemeral passive TCP candidate port with `TCP_NODELAY`.
final class WebRTCTCPBridge {
    static let preferredPort: UInt16 = 47989

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private(set) var listeningPort: UInt16 = 0
    private var targetIP: String = "127.0.0.1"
    private var targetPort: UInt16 = 0
    private var stopped = false

    func start(preferredPort: UInt16 = WebRTCTCPBridge.preferredPort) {
        stop()
        stopped = false
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        func tryBind(_ port: UInt16) -> Bool {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }

        if !tryBind(preferredPort) && !tryBind(0) {
            Darwin.close(fd)
            return
        }
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.listeningPort = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let fd = listenFD
        listenFD = -1
        listeningPort = 0
        targetPort = 0
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    func setTarget(ip: String, port: UInt16) {
        lock.lock()
        self.targetIP = ip
        self.targetPort = port
        lock.unlock()
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var cliAddr = sockaddr_in()
            var cliLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &cliAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &cliLen)
                }
            }
            if clientFD < 0 {
                lock.lock()
                let done = stopped || listenFD != fd
                lock.unlock()
                if done { break }
                usleep(20_000)
                continue
            }
            lock.lock()
            let dstIP = targetIP
            let dstPort = targetPort
            lock.unlock()
            guard dstPort > 0 else {
                Darwin.close(clientFD)
                continue
            }
            DispatchQueue.global(qos: .userInteractive).async {
                Self.handleClient(clientFD: clientFD, targetIP: dstIP, targetPort: dstPort)
            }
        }
    }

    private static func handleClient(clientFD: Int32, targetIP: String, targetPort: UInt16) {
        var one: Int32 = 1
        _ = setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let upstreamFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard upstreamFD >= 0 else {
            Darwin.close(clientFD)
            return
        }
        _ = setsockopt(upstreamFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(upstreamFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = targetPort.bigEndian
        guard inet_pton(AF_INET, targetIP, &dst.sin_addr) == 1 else {
            Darwin.close(clientFD)
            Darwin.close(upstreamFD)
            return
        }
        let connected = withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(upstreamFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else {
            Darwin.close(clientFD)
            Darwin.close(upstreamFD)
            return
        }

        let grp = DispatchGroup()
        grp.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            Self.pipeHalf(from: clientFD, to: upstreamFD)
            Darwin.shutdown(upstreamFD, SHUT_WR)
            grp.leave()
        }
        grp.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            Self.pipeHalf(from: upstreamFD, to: clientFD)
            Darwin.shutdown(clientFD, SHUT_WR)
            grp.leave()
        }
        grp.notify(queue: .global(qos: .utility)) {
            Darwin.close(clientFD)
            Darwin.close(upstreamFD)
        }
    }

    private static func pipeHalf(from src: Int32, to dst: Int32) {
        var buf = [UInt8](repeating: 0, count: 32768)
        while true {
            let n = Darwin.recv(src, &buf, buf.count, 0)
            if n <= 0 { break }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { raw -> Int in
                    Darwin.send(dst, raw.baseAddress!.advanced(by: off), n - off, 0)
                }
                if w <= 0 { return }
                off += w
            }
        }
    }
}

/// Automatic NAT-PMP + UPnP IGD TCP Port Mapper bound directly to the physical LAN interface.
/// Maps an external TCP port on the home router to `WebRTCTCPBridge`'s local port (`47989`)
/// so Company Wi-Fi networks blocking 100% of UDP connect directly over TCP at 0 cost & unlimited traffic.
final class UPnPPortMapper {
    private let queue = DispatchQueue(label: "luxian.upnp.mapper", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private(set) var mappedExternalPort: UInt16 = 0
    private(set) var mappedProtocolName: String = ""

    func start(localIP: String, internalPort: UInt16, deviceID: String, onUpdate: @escaping (UInt16, String) -> Void) {
        stop()
        guard !localIP.isEmpty, localIP != "127.0.0.1", internalPort > 0 else { return }
        stopped = false
        let preferredExt = Self.preferredExternalPort(deviceID: deviceID)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.4, repeating: 480) // refresh every 8 minutes (lease 3600s)
        t.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let ifIdx = DirectNetwork.physicalInterfaceIndex(forLocalIP: localIP)
            let gw = Self.guessGateway(localIP: localIP)
            if !gw.isEmpty, let pmpPort = Self.tryNATPMP(gateway: gw, localIP: localIP, ifIndex: ifIdx, internalPort: internalPort, externalPort: preferredExt) {
                self.mappedExternalPort = pmpPort
                self.mappedProtocolName = "NAT-PMP"
                onUpdate(pmpPort, "NAT-PMP")
                return
            }
            for candPort in [UInt16(8443), preferredExt, internalPort] {
                if Self.tryUPnPIGD(localIP: localIP, ifIndex: ifIdx, internalPort: internalPort, externalPort: candPort) {
                    self.mappedExternalPort = candPort
                    self.mappedProtocolName = "UPnP"
                    onUpdate(candPort, "UPnP")
                    return
                }
            }
            self.mappedExternalPort = 0
            self.mappedProtocolName = ""
            onUpdate(0, "")
        }
        t.resume()
        timer = t
    }

    func stop() {
        stopped = true
        timer?.cancel()
        timer = nil
        mappedExternalPort = 0
        mappedProtocolName = ""
    }

    private static func preferredExternalPort(deviceID: String) -> UInt16 {
        var h: UInt32 = 2166136261
        for b in deviceID.utf8 {
            h ^= UInt32(b)
            h &*= 16777619
        }
        return UInt16(38000 + (h % 15000))
    }

    private static func guessGateway(localIP: String) -> String {
        let parts = localIP.split(separator: ".")
        guard parts.count == 4 else { return "" }
        return "\(parts[0]).\(parts[1]).\(parts[2]).1"
    }

    private static func tryNATPMP(gateway: String, localIP: String, ifIndex: UInt32, internalPort: UInt16, externalPort: UInt16) -> UInt16? {
        let fd = DirectNetwork.makePhysicalUDPSocket(localIP: localIP, ifIndex: ifIndex, timeoutMs: 900)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var req = Data([0x00, 0x02, 0x00, 0x00]) // version 0, opcode 2 (TCP)
        req.append(UInt8((internalPort >> 8) & 0xFF))
        req.append(UInt8(internalPort & 0xFF))
        req.append(UInt8((externalPort >> 8) & 0xFF))
        req.append(UInt8(externalPort & 0xFF))
        req.append(contentsOf: [0x00, 0x00, 0x0E, 0x10]) // 3600s lease

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(5351).bigEndian
        guard inet_pton(AF_INET, gateway, &dst.sin_addr) == 1 else { return nil }

        let sent = req.withUnsafeBytes { rawBuf -> Int in
            withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == 12 else { return nil }

        var rx = [UInt8](repeating: 0, count: 32)
        let n = recv(fd, &rx, rx.count, 0)
        guard n >= 16, rx[1] == 130, rx[2] == 0, rx[3] == 0 else { return nil }
        let mapped = (UInt16(rx[10]) << 8) | UInt16(rx[11])
        return mapped > 0 ? mapped : nil
    }

    private static func tryUPnPIGD(localIP: String, ifIndex: UInt32, internalPort: UInt16, externalPort: UInt16) -> Bool {
        let fd = DirectNetwork.makePhysicalUDPSocket(localIP: localIP, ifIndex: ifIndex, timeoutMs: 1100)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var mcastIf = in_addr()
        if inet_pton(AF_INET, localIP, &mcastIf) == 1 {
            _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &mcastIf, socklen_t(MemoryLayout<in_addr>.size))
        }

        let targets = [
            "urn:schemas-upnp-org:service:WANIPConnection:1",
            "urn:schemas-upnp-org:service:WANPPPConnection:1",
            "urn:schemas-upnp-org:device:InternetGatewayDevice:1"
        ]
        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(1900).bigEndian
        guard inet_pton(AF_INET, "239.255.255.250", &dst.sin_addr) == 1 else { return false }

        for st in targets {
            let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\n\r\n"
            _ = msg.withCString { ptr in
                withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, ptr, strlen(ptr), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        var locationURL: URL?
        var rx = [UInt8](repeating: 0, count: 2048)
        for _ in 0..<4 {
            let n = recv(fd, &rx, rx.count, 0)
            if n <= 0 { break }
            if let text = String(bytes: rx[0..<n], encoding: .utf8) {
                for line in text.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("location:") {
                        let raw = line.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines)
                        if let u = URL(string: raw), let host = u.host, host.hasPrefix("192.168.") || host.hasPrefix("10.") || host.hasPrefix("172.") {
                            locationURL = u
                            break
                        }
                    }
                }
                if locationURL != nil { break }
            }
        }
        guard let descURL = locationURL,
              let xml = directHTTPRequest(url: descURL, method: "GET", headers: [:], body: nil, ifIndex: ifIndex),
              let (serviceType, controlURL) = parseIGDControlURL(xml: xml, baseURL: descURL) else {
            return false
        }

        let soap = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:AddPortMapping xmlns:u="\(serviceType)">
        <NewRemoteHost></NewRemoteHost>
        <NewExternalPort>\(externalPort)</NewExternalPort>
        <NewProtocol>TCP</NewProtocol>
        <NewInternalPort>\(internalPort)</NewInternalPort>
        <NewInternalClient>\(localIP)</NewInternalClient>
        <NewEnabled>1</NewEnabled>
        <NewPortMappingDescription>LuXian-Remote-TCP</NewPortMappingDescription>
        <NewLeaseDuration>3600</NewLeaseDuration>
        </u:AddPortMapping>
        </s:Body>
        </s:Envelope>
        """
        let headers = [
            "Content-Type": "text/xml; charset=\"utf-8\"",
            "SOAPAction": "\"\(serviceType)#AddPortMapping\""
        ]
        guard let resp = directHTTPRequest(url: controlURL, method: "POST", headers: headers, body: soap, ifIndex: ifIndex) else {
            return false
        }
        return resp.contains("AddPortMappingResponse") && !resp.contains("UPnPError")
    }

    private static func parseIGDControlURL(xml: String, baseURL: URL) -> (String, URL)? {
        for svc in [
            "urn:schemas-upnp-org:service:WANIPConnection:2",
            "urn:schemas-upnp-org:service:WANIPConnection:1",
            "urn:schemas-upnp-org:service:WANPPPConnection:1"
        ] {
            guard let svcRange = xml.range(of: svc) else { continue }
            let tail = String(xml[svcRange.upperBound...])
            guard let cStart = tail.range(of: "<controlURL>"),
                  let cEnd = tail.range(of: "</controlURL>"),
                  cStart.upperBound <= cEnd.lowerBound else { continue }
            let path = String(tail[cStart.upperBound..<cEnd.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let u = URL(string: path, relativeTo: baseURL)?.absoluteURL {
                return (svc, u)
            }
        }
        return nil
    }

    /// Raw POSIX TCP HTTP 1.0 request bound to `ifIndex` (`IP_BOUND_IF`) so local router HTTP never traverses Clash proxy/TUN!
    private static func directHTTPRequest(url: URL, method: String, headers: [String: String], body: String?, ifIndex: UInt32) -> String? {
        guard let host = url.host else { return nil }
        let port = UInt16(url.port ?? 80)
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        if ifIndex > 0 {
            var idx = ifIndex
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &dst.sin_addr) == 1 else { return nil }

        let ok = withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { return nil }

        let path = (url.path.isEmpty ? "/" : url.path) + (url.query.map { "?\($0)" } ?? "")
        let bodyBytes = body.map { Array($0.utf8) } ?? []
        var req = "\(method) \(path) HTTP/1.0\r\nHost: \(host):\(port)\r\nConnection: close\r\n"
        for (k, v) in headers { req += "\(k): \(v)\r\n" }
        if !bodyBytes.isEmpty { req += "Content-Length: \(bodyBytes.count)\r\n" }
        req += "\r\n"
        var payload = Array(req.utf8)
        payload.append(contentsOf: bodyBytes)

        let sent = payload.withUnsafeBytes { raw -> Int in
            Darwin.send(fd, raw.baseAddress!, raw.count, 0)
        }
        guard sent == payload.count else { return nil }

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while respData.count < 131072 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            respData.append(contentsOf: buf[0..<n])
        }
        guard let str = String(data: respData, encoding: .utf8),
              let sep = str.range(of: "\r\n\r\n") else { return nil }
        let head = str[..<sep.lowerBound]
        guard head.contains(" 200 ") else { return nil }
        return String(str[sep.upperBound...])
    }
}
