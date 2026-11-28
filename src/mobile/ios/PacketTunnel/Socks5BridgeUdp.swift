import os.log
import Foundation

/// DNS 并发上限：forwardDns 内 poll 最长 5s，若无上限，页面加载的查询风暴可占满 GCD 线程池
/// （实测 v13 无超时保护时 174 查询后 bridge 全面停摆）；满额时收包线程等待槽位形成背压。
private let dnsInFlight = DispatchSemaphore(value: 24)

/// UDP ASSOCIATE 转发（RFC 1928；仅放行目标端口 53 → 223.5.5.5，其余丢弃计数；从 Socks5Bridge 拆出控制单文件行数）
extension Socks5Bridge {
    
        func handleUdpAssociate(_ clientFd: Int32, target: (host: String, port: Int, raw: [UInt8])) {
            // hev 按流新建 associate 且不主动关控制连接；上限防长跑累积（DNS 重试可恢复）
            udpAssocLock.lock()
            let overCap = udpAssocActive >= 64
            if !overCap { udpAssocActive += 1 }
            udpAssocLock.unlock()
            guard !overCap else {
                ProbeLog.log("udp: associate 达上限 64，拒绝新建")
                _ = writeAll(clientFd, [0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                return
            }
            defer {
                udpAssocLock.lock(); udpAssocActive -= 1; udpAssocLock.unlock()
            }
            // relay 绑 [::1]：provider 进程内向 v4-mapped/127.0.0.1 的 UDP 发送会被内核拒（EADDRNOTAVAIL）
            let udp = socket(AF_INET6, SOCK_DGRAM, 0)
            guard udp >= 0 else {
                _ = writeAll(clientFd, [0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0]); return
            }
            var v6only: Int32 = 1
            setsockopt(udp, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
            var bound = sockaddr_in6()
            bound.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            bound.sin6_family = sa_family_t(AF_INET6)
            bound.sin6_port = 0
            withUnsafeMutableBytes(of: &bound.sin6_addr) { raw in
                raw.bindMemory(to: UInt8.self)[15] = 1
            }
            let bindOk = withUnsafePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bindOk == 0 else { close(udp); ProbeLog.log("udp: relay bind 失败 errno=\(errno)"); return }
            var addrLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(udp, $0, &addrLen)
                }
            }
            let relayPort = Int(in_port_t(bigEndian: bound.sin6_port))
    
            // 应答 BND.ADDR=::1 BND.PORT（ATYP=IPv6）
            var reply: [UInt8] = [0x05, 0x00, 0x00, 0x04]
            reply += [UInt8](repeating: 0, count: 15) + [1]
            reply.append(UInt8(relayPort >> 8)); reply.append(UInt8(relayPort & 0xFF))
            guard writeAll(clientFd, reply) else { close(udp); return }
            udpFd = udp
            ProbeLog.log("udp: relay 已绑定 [::1]:\(relayPort)")
    
            // UDP 转发循环（超时轮询以便 stop 退出；clientFd EOF → associate 结束，防僵尸）
            var buf = [UInt8](repeating: 0, count: 65535)
            var pfds = [
                pollfd(fd: udp, events: Int16(POLLIN), revents: 0),
                pollfd(fd: clientFd, events: Int16(POLLIN), revents: 0),
            ]
            while running {
                let pr = poll(&pfds, 2, 500)
                if pr <= 0 { continue }
                if pfds[1].revents & Int16(POLLIN) != 0 {
                    var tmp: UInt8 = 0
                    if recv(clientFd, &tmp, 1, Int32(MSG_PEEK)) <= 0 { break }
                }
                if pfds[0].revents & Int16(POLLIN) == 0 { continue }
    
                var srcAddr = sockaddr_storage()
                var srcLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = withUnsafeMutablePointer(to: &srcAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(udp, &buf, buf.count, 0, $0, &srcLen)
                    }
                }
                if n <= 3 { continue }
                let pkt = Array(buf[0..<n])
    
                // RFC 1928：RSV(2) FRAG(1) ATYP(1) ADDR PORT DATA；FRAG!=0 不支持，丢弃
                guard pkt[0] == 0, pkt[1] == 0, pkt[2] == 0 else { stats.addUdpDropped(); continue }
                guard let (dstHost, dstPort, hdrLen) = parseUdpTarget(pkt) else { stats.addUdpDropped(); continue }
                guard dstPort == 53 else { stats.addUdpDropped(); continue } // 非 53 UDP 按设计丢弃
    
                let payload = Array(pkt[hdrLen...])
                ProbeLog.log("udp: datagram → \(dstHost):\(dstPort) \(payload.count)B")
                // 并发查询：forwardDns 内阻塞 poll 最长 5s，不得卡住 UDP 收包循环；并发数受 dnsInFlight 限制
                dnsInFlight.wait()
                DispatchQueue.global(qos: .utility).async {
                    self.forwardDns(payload, to: dstHost, via: udp, client: srcAddr, clientLen: srcLen)
                    dnsInFlight.signal()
                }
            }
            close(udp)
        }
    
        private func parseUdpTarget(_ pkt: [UInt8]) -> (String, Int, Int)? {
            guard pkt.count >= 5 else { return nil }
            switch pkt[3] {
            case 0x01:
                guard pkt.count >= 11 else { return nil }
                let host = "\(pkt[4]).\(pkt[5]).\(pkt[6]).\(pkt[7])"
                let port = (Int(pkt[8]) << 8) | Int(pkt[9])
                return (host, port, 10)
            case 0x03:
                let n = Int(pkt[4])
                guard pkt.count >= 5 + n + 2 else { return nil }
                guard let host = String(bytes: pkt[5..<(5 + n)], encoding: .utf8) else { return nil }
                let p = 5 + n
                let port = (Int(pkt[p]) << 8) | Int(pkt[p + 1])
                return (host, port, p + 2)
            case 0x04:
                guard pkt.count >= 23 else { return nil }
                var addr = in6_addr()
                withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: pkt[4..<20]) }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
                let port = (Int(pkt[20]) << 8) | Int(pkt[21])
                return (String(cString: buf), port, 22)
            default:
                return nil
            }
        }
    
        /// DNS payload 经扩展进程内 UDP 直连 223.5.5.5（天然不过隧道，等同 Android protect()）
        private func forwardDns(_ payload: [UInt8], to dstHost: String, via udpFd: Int32, client: sockaddr_storage, clientLen: socklen_t) {
            // 设计口径：无论目标 DNS 是谁，一律转发 223.5.5.5（与 Android DnsForwarder 一致）
            _ = dstHost
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_DGRAM
            var resolved: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(ProxyScanPorts.dnsServer, "53", &hints, &resolved) == 0, let rp = resolved else {
                ProbeLog.log("udp: getaddrinfo(\(ProxyScanPorts.dnsServer)) 失败")
                return
            }
    
            let queryFd = socket(rp.pointee.ai_family, rp.pointee.ai_socktype, rp.pointee.ai_protocol)
            guard queryFd >= 0 else {
                ProbeLog.log("udp: dns socket() 失败 errno=\(errno)")
                freeaddrinfo(resolved); return
            }

            let sent = payload.withUnsafeBytes { ptr -> Int in
                sendto(queryFd, ptr.baseAddress, payload.count, 0, rp.pointee.ai_addr, rp.pointee.ai_addrlen)
            }
            let sendErrno = sent < 0 ? errno : 0
            freeaddrinfo(resolved)
            guard sent == payload.count else {
                ProbeLog.log("udp: dns sendto=\(sent)/\(payload.count) errno=\(sendErrno)")
                close(queryFd); return
            }

            // NECP 托管的 socket 上 SO_RCVTIMEO 不生效（实测 recv 永久阻塞），改用 poll 限时
            var pfd = pollfd(fd: queryFd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, 5000)
            guard pr > 0, pfd.revents & Int16(POLLIN) != 0 else {
                ProbeLog.log("udp: dns 等待响应超时 pr=\(pr)")
                close(queryFd); return
            }

            var resp = [UInt8](repeating: 0, count: 65535)
            let rn = recv(queryFd, &resp, resp.count, 0)
            let recvErrno = rn < 0 ? errno : 0
            close(queryFd)
            guard rn > 0 else {
                ProbeLog.log("udp: dns recv=\(rn) errno=\(recvErrno)")
                return
            }
    
            // 回包重封装：RSV FRAG ATYP(IPv4) SRC.ADDR SRC.PORT DATA
            var outPkt: [UInt8] = [0, 0, 0, 0x01]
            // 源地址填实际应答来源（223.5.5.5 四段）
            let dnsParts = ProxyScanPorts.dnsServer.split(separator: ".").compactMap { UInt8($0) }
            outPkt += dnsParts.count == 4 ? dnsParts : [223, 5, 5, 5]
            outPkt += [0, 53]
            outPkt += Array(resp[0..<rn])
    
            withUnsafePointer(to: client) { clientPtr in
                clientPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = outPkt.withUnsafeBytes { ptr in
                        sendto(udpFd, ptr.baseAddress, outPkt.count, 0, sa, clientLen)
                    }
                }
            }
            stats.addDns()
        }
}
