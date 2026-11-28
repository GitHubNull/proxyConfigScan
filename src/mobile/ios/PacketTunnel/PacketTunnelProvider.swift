import os.log
import NetworkExtension
import Foundation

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

    // MARK: - 隧道网络设置（与 Android Builder 参数对齐）

    private func makeTunnelSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: upstream?.0 ?? "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.10.10.2"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        // 必须显式给 DNS：默认路由被隧道接管后 iOS 会丢弃 Wi-Fi resolver（实测 resolver #1
        // 无 nameserver、全部解析 EAI_NONAME）。223.5.5.5 进隧道与 Android 同语义：hev UDP
        // associate → 本地桥 forwardDns 直连转发（poll 限时 + 并发上限 24，见 Socks5BridgeUdp）。
        settings.dnsSettings = NEDNSSettings(servers: [ProxyScanPorts.dnsServer])
        ProbeLog.log("tunnel: DNS=\(ProxyScanPorts.dnsServer)（隧道内转发）")
        settings.mtu = 1500
        return settings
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
