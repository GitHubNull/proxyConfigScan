import os.log
import NetworkExtension
import Foundation
import SystemConfiguration

/// VPN 转发编排与状态机（iOS 侧，与 Android VpnEngine 同条款；doc/vpn-forwarding-design.md §9）。
/// 状态/统计写 App Group，Runner 轮询后经 EventChannel 推 Dart（双端事件面一致）。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var bridge: Socks5Bridge?
    private var hev: HevBridge?
    private var statsTimer: DispatchSourceTimer?
    private var upstream: (String, Int)?

    /// 连续失败计数（达阈值且期间零成功 → error 态，同 Android UPSTREAM_FAIL_THRESHOLD=5）
    private var consecutiveFailures = 0
    private var sawSuccess = false

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        VpnSharedState.writeState("preparing", upstream: nil)
        ProbeLog.log("shared: selftest \(VpnSharedState.selfTest())")

        // 上游来源：options（Runner startVPNTunnel 传入）→ protocol.serverAddress → App Group 待定值
        let upstreamStr = (options?["upstream"] as? String)
            ?? (protocolConfiguration as? NETunnelProviderProtocol)?.serverAddress
            ?? VpnSharedState.pendingUpstream()
        guard let parsed = Self.parseUpstream(upstreamStr ?? ""), upstreamStr != nil else {
            fail("INTERNAL", "缺少上游地址（options/serverAddress 均为空）")
            completionHandler(nil) // error 态已写共享区，由 Runner 轮询上报
            return
        }
        upstream = parsed
        VpnSharedState.writeState("preparing", upstream: upstreamStr)
        os_log(.default, "[ProxyScan] tunnel: startTunnel upstream=%@ options=%@", upstreamStr ?? "nil", options?["upstream"] as? String ?? "nil")
        ProbeLog.log("tunnel: startTunnel upstream=\(upstreamStr ?? "nil") probe=\(ProbeLog.filePath)")

        let settings = makeTunnelSettings()
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            if let error {
                os_log(.default, "[ProxyScan] tunnel: setTunnelNetworkSettings 失败 %@", error.localizedDescription)
                ProbeLog.log("tunnel: setTunnelNetworkSettings 失败 \(error.localizedDescription)")
                self.fail("TUN_OPEN_FAILED", "网络设置失败：\(error.localizedDescription)")
                completionHandler(nil)
                return
            }
            ProbeLog.log("tunnel: setTunnelNetworkSettings 成功")
            self.startEngine()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        VpnSharedState.writeState("stopping", upstream: upstream.map { "\($0.0):\($0.1)" })
        stopStatsTimer()
        bridge?.stop()
        bridge = nil
        hev?.stop()
        hev = nil
        VpnSharedState.writeState("idle", upstream: nil)
        completionHandler()
    }

    // MARK: - 引擎启停

    private func startEngine() {
        guard let upstream else { return }
        let b = Socks5Bridge(
            upstream: upstream,
            onSuccess: { [weak self] in
                self?.consecutiveFailures = 0
                self?.sawSuccess = true
            },
            onFailure: { [weak self] detail in
                guard let self else { return }
                self.consecutiveFailures += 1
                if !self.sawSuccess && self.consecutiveFailures >= 5 {
                    self.fail("UPSTREAM_UNREACHABLE", "连续 \(self.consecutiveFailures) 次连不上上游 \(upstream.0):\(upstream.1)（\(detail)）")
                }
            }
        )
        do {
            try b.start()
        } catch {
            os_log(.default, "[ProxyScan] tunnel: 本地桥启动失败 %@", error.localizedDescription)
            ProbeLog.log("tunnel: 本地桥启动失败 \(error.localizedDescription)")
            fail("INTERNAL", "本地桥启动失败：\(error.localizedDescription)")
            return
        }
        bridge = b
        os_log(.default, "[ProxyScan] tunnel: socks5 桥已监听 127.0.0.1:%d，hev 启动中", ProxyScanPorts.socks5)
        ProbeLog.log("tunnel: 桥已监听，hev 启动中")
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.runSelfTest(upstream: upstream) }

        let h = HevBridge()
        hev = h
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let rc = h.run()
            ProbeLog.log("tunnel: hev run 返回 rc=\(rc)")
            if rc != 0 && self.bridge != nil {
                self.fail("INTERNAL", "tun2socks 启动失败 rc=\(rc)")
            }
        }
        h.startFlowToHevPump(packetFlow)
        h.startHevToFlowPump(packetFlow)

        consecutiveFailures = 0
        sawSuccess = false
        VpnSharedState.writeState("running", upstream: "\(upstream.0):\(upstream.1)")
        startStatsTimer()
    }

    private func fail(_ code: String, _ message: String) {
        ProbeLog.log("tunnel: fail code=\(code) msg=\(message)")
        stopStatsTimer()
        bridge?.stop(); bridge = nil
        hev?.stop(); hev = nil
        VpnSharedState.writeState("error", upstream: upstream.map { "\($0.0):\($0.1)" },
                                  errorCode: code, errorMessage: message)
    }

    /// 启动自检：不依赖用户流量，直接验证 appex 进程能否出网（TCP 上游 + UDP DNS）。
    /// 结果只落 ProbeLog，不参与连续失败计数（self-test 连接不计入 failureHandler）。
    private func runSelfTest(upstream: (String, Int)) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo(upstream.0, String(upstream.1), &hints, &res)
        if gai != 0 || res == nil {
            ProbeLog.log("selftest: getaddrinfo(上游 \(upstream.0)) rc=\(gai)")
        } else {
            var rp: UnsafeMutablePointer<addrinfo>? = res
            while let cur = rp {
                let fd = socket(cur.pointee.ai_family, cur.pointee.ai_socktype, cur.pointee.ai_protocol)
                if fd >= 0 {
                    var tv = timeval(tv_sec: 5, tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    let rc = connect(fd, cur.pointee.ai_addr, cur.pointee.ai_addrlen)
                    ProbeLog.log("selftest: TCP 上游 \(upstream.0):\(upstream.1) family=\(cur.pointee.ai_family) connect rc=\(rc) errno=\(rc == 0 ? 0 : errno)")
                    close(fd)
                    if rc == 0 { break }
                } else {
                    ProbeLog.log("selftest: 上游 socket() 失败 errno=\(errno)")
                }
                rp = cur.pointee.ai_next
            }
            freeaddrinfo(res)
        }

        runHevShapeSelfTest()
        runLoopbackSelfTest()

        var uh = addrinfo()
        uh.ai_family = AF_INET
        uh.ai_socktype = SOCK_DGRAM
        var ures: UnsafeMutablePointer<addrinfo>?
        let ugai = getaddrinfo(ProxyScanPorts.dnsServer, "53", &uh, &ures)
        guard ugai == 0, let urp = ures else {
            ProbeLog.log("selftest: getaddrinfo(\(ProxyScanPorts.dnsServer)) rc=\(ugai)")
            return
        }
        let ufd = socket(urp.pointee.ai_family, SOCK_DGRAM, 0)
        guard ufd >= 0 else {
            ProbeLog.log("selftest: dns socket() 失败 errno=\(errno)")
            freeaddrinfo(ures); return
        }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(ufd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // 最小 DNS 查询：qq.com A
        let q: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                          0x02, 0x71, 0x71, 0x03, 0x63, 0x6F, 0x6D, 0x00, 0x00, 0x01, 0x00, 0x01]
        let sent = q.withUnsafeBytes { ptr -> Int in
            sendto(ufd, ptr.baseAddress, q.count, 0, urp.pointee.ai_addr, urp.pointee.ai_addrlen)
        }
        let sendErrno = sent < 0 ? errno : 0
        freeaddrinfo(ures)
        if sent != q.count {
            ProbeLog.log("selftest: UDP DNS sendto=\(sent)/\(q.count) errno=\(sendErrno)")
            close(ufd); return
        }
        // SO_RCVTIMEO 在 NECP socket 上不保证生效，用 poll 限时
        var dpfd = pollfd(fd: ufd, events: Int16(POLLIN), revents: 0)
        let dpr = poll(&dpfd, 1, 3000)
        if dpr <= 0 {
            ProbeLog.log("selftest: UDP DNS poll 超时/失败 pr=\(dpr)")
            close(ufd); return
        }
        var rb = [UInt8](repeating: 0, count: 512)
        let rn = recv(ufd, &rb, rb.count, 0)
        ProbeLog.log("selftest: UDP DNS sendto=\(sent) recv=\(rn) errno=\(rn < 0 ? errno : 0)")
        close(ufd)
    }

    /// 复刻 hev 的 connect 形态（AF_INET6 + IPV6_V6ONLY=0 + v4-mapped 127.0.0.1），
    /// 区分「干净 sockaddr / hev 实际未初始化栈字段 / 非阻塞 connect」三种情形。
    private func runHevShapeSelfTest() {
        var mapped = in6_addr()
        withUnsafeMutableBytes(of: &mapped) { raw in
            let b = raw.bindMemory(to: UInt8.self)
            b[10] = 0xff; b[11] = 0xff; b[12] = 127; b[15] = 1
        }

        func attempt(_ name: String, nonblock: Bool, flow: UInt32, scope: UInt32, len: UInt8) {
            let fd = socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else {
                ProbeLog.log("hevshape: \(name) socket() 失败 errno=\(errno)")
                return
            }
            if nonblock {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
            }
            var off: Int32 = 0
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
            var sa = sockaddr_in6()
            sa.sin6_len = len
            sa.sin6_family = sa_family_t(AF_INET6)
            sa.sin6_port = in_port_t(ProxyScanPorts.socks5).bigEndian
            sa.sin6_flowinfo = flow
            sa.sin6_addr = mapped
            sa.sin6_scope_id = scope
            let rc = withUnsafePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            let connectErrno = rc < 0 ? errno : 0
            var soErr: Int32 = 0
            if rc < 0 && connectErrno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&pfd, 1, 2000)
                var sl = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &sl)
            }
            ProbeLog.log("hevshape: \(name) connect rc=\(rc) errno=\(connectErrno) soerr=\(soErr)")
            close(fd)
        }

        attempt("干净阻塞", nonblock: false, flow: 0, scope: 0, len: 28)
        attempt("垃圾flow阻塞", nonblock: false, flow: 0xDEADBEEF, scope: 0x12345678, len: 28)
        attempt("垃圾len阻塞", nonblock: false, flow: 0, scope: 0, len: 0)
        attempt("干净非阻塞", nonblock: true, flow: 0, scope: 0, len: 28)
        attempt("垃圾flow非阻塞", nonblock: true, flow: 0xDEADBEEF, scope: 0x12345678, len: 28)
    }

    /// 探针 v6：appex 进程内回环分叉（AF_INET 直连 / 真 v6 ::1 / v4-mapped 默认 V6ONLY）。
    /// 记录 IPV6_V6ONLY 的 setsockopt 返回与 getsockopt 实际值——区分「NECP 强制 v6only」
    /// 与「v4-mapped 回环在该进程上下文被拒」两种机理。
    private func runLoopbackSelfTest() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd >= 0 {
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            sa.sin_port = in_port_t(ProxyScanPorts.socks5).bigEndian
            sa.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
            let rc = withUnsafePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            ProbeLog.log("looptest: AF_INET 127.0.0.1:\(ProxyScanPorts.socks5) connect rc=\(rc) errno=\(rc == 0 ? 0 : errno)")
            close(fd)
        } else {
            ProbeLog.log("looptest: AF_INET socket() 失败 errno=\(errno)")
        }

        func attempt(_ name: String, v6only: Int32?, addr: (inout in6_addr) -> Void) {
            let fd = socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else {
                ProbeLog.log("looptest: \(name) socket() 失败 errno=\(errno)")
                return
            }
            var setRc: Int32 = -99
            if let v = v6only {
                var vv = v
                setRc = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &vv, socklen_t(MemoryLayout<Int32>.size))
            }
            var cur: Int32 = -1
            var sl = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &cur, &sl)
            var sa = sockaddr_in6()
            sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sa.sin6_family = sa_family_t(AF_INET6)
            sa.sin6_port = in_port_t(ProxyScanPorts.socks5).bigEndian
            addr(&sa.sin6_addr)
            let rc = withUnsafePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            ProbeLog.log("looptest: \(name) setV6ONLY rc=\(setRc) v6only=\(cur) connect rc=\(rc) errno=\(rc == 0 ? 0 : errno)")
            close(fd)
        }

        func loop6(_ a: inout in6_addr) {
            withUnsafeMutableBytes(of: &a) { raw in raw.bindMemory(to: UInt8.self)[15] = 1 }
        }
        func mapped(_ a: inout in6_addr) {
            withUnsafeMutableBytes(of: &a) { raw in
                let b = raw.bindMemory(to: UInt8.self)
                b[10] = 0xff; b[11] = 0xff; b[12] = 127; b[15] = 1
            }
        }
        attempt("::1 set0", v6only: 0, addr: loop6)
        attempt("::1 set1", v6only: 1, addr: loop6)
        attempt("v4mapped 默认", v6only: nil, addr: mapped)
        attempt("v4mapped set0", v6only: 0, addr: mapped)
    }

    // MARK: - 隧道网络设置（与 Android Builder 参数对齐）

    private func makeTunnelSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: upstream?.0 ?? "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.10.10.2"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        // 必须显式给 DNS：默认路由被隧道接管后 iOS 会丢弃 Wi-Fi resolver（实测 resolver #1
        // 无 nameserver、全部解析 EAI_NONAME）。指向系统当前 DNS（Wi-Fi DHCP 下发，通常为
        // 路由器）→ 查询按 LAN 子网路由经 Wi-Fi 直连，不进隧道。
        let dns = currentSystemDnsServers()
        settings.dnsSettings = NEDNSSettings(servers: dns.isEmpty ? ["223.5.5.5"] : dns)
        ProbeLog.log("tunnel: DNS=\(dns.isEmpty ? ["223.5.5.5(fallback)"] : dns)")
        settings.mtu = 1500
        return settings
    }

    /// 系统当前 DNS（State:/Network/Global/DNS）；NEDNSSettings 不接受带 %scope 的 v6 地址。
    private func currentSystemDnsServers() -> [String] {
        guard let store = SCDynamicStoreCreate(nil, "proxyscan" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
              let addrs = dict["ServerAddresses"] as? [String] else { return [] }
        let cleaned = addrs.map { s -> String in
            guard let pct = s.firstIndex(of: "%") else { return s }
            return String(s[..<pct])
        }.filter { !$0.isEmpty }
        let nonLinkLocal = cleaned.filter { !$0.lowercased().hasPrefix("fe80:") }
        return nonLinkLocal.isEmpty ? cleaned : nonLinkLocal
    }

    // MARK: - 统计帧（1s，写共享区由 Runner 转发）

    private func startStatsTimer() {
        stopStatsTimer()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, let b = self.bridge else { return }
            VpnSharedState.writeStats(
                tx: b.stats.tx, rx: b.stats.rx, active: b.stats.active,
                dns: b.stats.dns, udpDropped: b.stats.udpDropped
            )
        }
        timer.resume()
        statsTimer = timer
    }

    private func stopStatsTimer() {
        statsTimer?.cancel()
        statsTimer = nil
    }

    private static func parseUpstream(_ value: String) -> (String, Int)? {
        let idx = value.lastIndex(of: ":") ?? value.endIndex
        let host = String(value[value.startIndex..<idx])
        let portStr = idx < value.endIndex ? String(value[value.index(after: idx)...]) : ""
        guard !host.isEmpty, let port = Int(portStr), port > 0, port <= 65535 else { return nil }
        return (host, port)
    }
}
