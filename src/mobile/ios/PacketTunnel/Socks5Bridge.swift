import os.log
import Foundation
import Network

/// 线程安全的统计计数（写 App Group 前聚合）
final class BridgeStats {
    private let lock = NSLock()
    private var _tx: Int64 = 0
    private var _rx: Int64 = 0
    private var _active = 0
    private var _dns: Int64 = 0
    private var _udpDropped: Int64 = 0

    var tx: Int64 { lock.lock(); defer { lock.unlock() }; return _tx }
    var rx: Int64 { lock.lock(); defer { lock.unlock() }; return _rx }
    var active: Int { lock.lock(); defer { lock.unlock() }; return _active }
    var dns: Int64 { lock.lock(); defer { lock.unlock() }; return _dns }
    var udpDropped: Int64 { lock.lock(); defer { lock.unlock() }; return _udpDropped }

    func addTx(_ n: Int) { lock.lock(); _tx += Int64(n); lock.unlock() }
    func addRx(_ n: Int) { lock.lock(); _rx += Int64(n); lock.unlock() }
    func addActive(_ n: Int) { lock.lock(); _active += n; lock.unlock() }
    func addDns() { lock.lock(); _dns += 1; lock.unlock() }
    func addUdpDropped() { lock.lock(); _udpDropped += 1; lock.unlock() }
}

/// SOCKS5 本地桥（127.0.0.1:10808）：no-auth + CONNECT 子集 + UDP ASSOCIATE（仅 DNS）。
/// CONNECT 转发条款与 Android Kotlin 版逐条对齐（doc/vpn-forwarding-design.md §4）。
final class Socks5Bridge {
    let stats = BridgeStats()

    /// 当前上游（host, port）；由 PacketTunnelProvider 在 start 前注入
    private var upstream: (String, Int)
    private let successHandler: () -> Void
    private let failureHandler: (String) -> Void

    private var listenFd: Int32 = -1
    private var listenFd6: Int32 = -1
    var udpFd: Int32 = -1
    var running = false
    /// 在活 UDP associate 数（hev 不为 DNS 流主动关控制连接，长驻；超上限拒绝新 associate）
    var udpAssocActive = 0
    let udpAssocLock = NSLock()

    init(upstream: (String, Int), onSuccess: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
        self.upstream = upstream
        self.successHandler = onSuccess
        self.failureHandler = onFailure
    }

    /// 启动监听；失败抛错（端口占用等）。
    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            ProbeLog.log("bridge: socket() 失败 errno=\(errno)")
            throw errnoError("socket")
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(ProxyScanPorts.socks5).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            ProbeLog.log("bridge: bind 10808 失败 errno=\(errno)")
            close(fd); throw errnoError("bind 10808")
        }
        guard listen(fd, 128) == 0 else {
            ProbeLog.log("bridge: listen 失败 errno=\(errno)")
            close(fd); throw errnoError("listen")
        }

        listenFd = fd
        running = true
        // 长驻阻塞循环一律用专用 Thread：GCD 全局池上限 64，页面并发下被长驻任务占满会饿死
        // accept/握手（实测 hev 20 会话仅 11 个得到桥响应、其余卡在 SOCKS5 响应）。
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
        ProbeLog.log("bridge: 监听 127.0.0.1:\(ProxyScanPorts.socks5) fd=\(fd)")

        // 探针 v6：同端口 [::1] 监听（验证 appex 内真 v6 回环；hev 若连 ::1 也复用此面）
        let fd6 = socket(AF_INET6, SOCK_STREAM, 0)
        if fd6 >= 0 {
            var one6: Int32 = 1
            setsockopt(fd6, SOL_SOCKET, SO_REUSEADDR, &one6, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &one6, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = in_port_t(ProxyScanPorts.socks5).bigEndian
            withUnsafeMutableBytes(of: &addr6.sin6_addr) { raw in
                raw.bindMemory(to: UInt8.self)[15] = 1
            }
            let bind6 = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bind6 == 0, listen(fd6, 128) == 0 {
                listenFd6 = fd6
                Thread.detachNewThread { [weak self] in self?.acceptLoop(fd6) }
                ProbeLog.log("bridge: 监听 [::1]:\(ProxyScanPorts.socks5) fd=\(fd6)")
            } else {
                ProbeLog.log("bridge: [::1]:\(ProxyScanPorts.socks5) bind/listen 失败 errno=\(errno)")
                close(fd6)
            }
        } else {
            ProbeLog.log("bridge: [::1] socket() 失败 errno=\(errno)")
        }
    }

    func stop() {
        running = false
        ProbeLog.log("bridge: stop")
        if listenFd >= 0 { shutdown(listenFd, SHUT_RDWR); close(listenFd); listenFd = -1 }
        if listenFd6 >= 0 { shutdown(listenFd6, SHUT_RDWR); close(listenFd6); listenFd6 = -1 }
        if udpFd >= 0 { close(udpFd); udpFd = -1 }
    }

    // MARK: - accept 循环

    private func acceptLoop(_ lfd: Int32) {
        while running {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(lfd, $0, &len)
                }
            }
            if client < 0 { continue }
            os_log(.default, "[ProxyScan] 桥: accept 新客户端 fd=%d", client)
            ProbeLog.log("bridge: accept fd=\(client)")
            Thread.detachNewThread { [weak self] in self?.handleConnection(client) }
        }
    }

    // MARK: - 单连接：方法协商 + 命令分发

    private func handleConnection(_ fd: Int32) {
        stats.addActive(1)
        defer { close(fd); stats.addActive(-1) }

        // 方法协商：VER=5, NMETHODS, METHODS... → 05 00（no-auth）
        var head = [UInt8](repeating: 0, count: 2)
        guard readFully(fd, &head, 2) else { return }
        guard head[0] == 5 else { return }
        var methods = [UInt8](repeating: 0, count: Int(head[1]))
        guard readFully(fd, &methods, methods.count) else { return }
        guard methods.contains(0) else {
            _ = writeAll(fd, [0x05, 0xFF]); return
        }
        guard writeAll(fd, [0x05, 0x00]) else { return }

        // 请求：VER CMD RSV ATYP DST.ADDR DST.PORT
        var req = [UInt8](repeating: 0, count: 4)
        guard readFully(fd, &req, 4), req[0] == 5 else { return }
        guard let target = readAddress(fd, atyp: req[3]) else { return }
        os_log(.default, "[ProxyScan] socks5: 新连接 cmd=%d target=%@:%d", req[1], target.host, target.port)
        ProbeLog.log("socks5: 新连接 cmd=\(req[1]) target=\(target.host):\(target.port)")

        switch req[1] {
        case 0x01: // CONNECT
            handleConnect(fd, target: target)
        case 0x03: // UDP ASSOCIATE
            handleUdpAssociate(fd, target: target)
        default:
            _ = writeAll(fd, [0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) // command not supported
        }
    }

    /// 解析 SOCKS5 地址字段；返回 (host, port) 与原始字节（回包用）
    private func readAddress(_ fd: Int32, atyp: UInt8) -> (host: String, port: Int, raw: [UInt8])? {
        var raw = [atyp]
        switch atyp {
        case 0x01: // IPv4
            var b = [UInt8](repeating: 0, count: 6)
            guard readFully(fd, &b, 6) else { return nil }
            raw += b
            let host = "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
            let port = (Int(b[4]) << 8) | Int(b[5])
            return (host, port, raw)
        case 0x03: // 域名
            var lenBuf = [UInt8](repeating: 0, count: 1)
            guard readFully(fd, &lenBuf, 1) else { return nil }
            let n = Int(lenBuf[0])
            var b = [UInt8](repeating: 0, count: n + 2)
            guard readFully(fd, &b, b.count) else { return nil }
            raw += lenBuf + b
            guard let host = String(bytes: b[0..<n], encoding: .utf8) else { return nil }
            let port = (Int(b[n]) << 8) | Int(b[n + 1])
            return (host, port, raw)
        case 0x04: // IPv6
            var b = [UInt8](repeating: 0, count: 18)
            guard readFully(fd, &b, 18) else { return nil }
            raw += b
            var addr = in6_addr()
            withUnsafeMutableBytes(of: &addr) { dst in
                dst.copyBytes(from: b[0..<16])
            }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            let host = String(cString: buf)
            let port = (Int(b[16]) << 8) | Int(b[17])
            return (host, port, raw)
        default:
            return nil
        }
    }

    // MARK: - CONNECT（§4 条款）

    private func handleConnect(_ clientFd: Int32, target: (host: String, port: Int, raw: [UInt8])) {
        // 目标为环回 → 本机直连（与 Android 一致，防套娃）
        if target.host == "127.0.0.1" || target.host == "::1" || target.host.lowercased() == "localhost" {
            ProbeLog.log("bridge: CONNECT \(target.host):\(target.port) 环回→本机直连")
            guard directConnectAndRelay(clientFd, target: target) else { return }
            return
        }

        let up = upstream
        os_log(.default, "[ProxyScan] 桥: CONNECT %@:%d → 上游 %@:%d", target.host, target.port, up.0, up.1)
        ProbeLog.log("bridge: CONNECT \(target.host):\(target.port) → 上游 \(up.0):\(up.1)")
        let bracketedHost = target.host.contains(":") ? "[\(target.host)]" : target.host
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var resolved: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo(up.0, String(up.1), &hints, &resolved)
        guard gai == 0, resolved != nil else {
            ProbeLog.log("bridge: getaddrinfo(上游 \(up.0)) 失败 rc=\(gai)")
            failureHandler("DNS 解析上游失败 \(up.0)")
            _ = writeAll(clientFd, [0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) // host unreachable
            return
        }

        var upstreamFd: Int32 = -1
        var rp: UnsafeMutablePointer<addrinfo>? = resolved
        while let cur = rp {
            let cand = socket(cur.pointee.ai_family, cur.pointee.ai_socktype, cur.pointee.ai_protocol)
            if cand >= 0 {
                // 10s 连接超时
                var tv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(cand, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let ok = connect(cand, cur.pointee.ai_addr, cur.pointee.ai_addrlen)
                ProbeLog.log("bridge: 连上游候选 family=\(cur.pointee.ai_family) connect rc=\(ok) errno=\(ok == 0 ? 0 : errno)")
                if ok == 0 { upstreamFd = cand; break }
                close(cand)
            } else {
                ProbeLog.log("bridge: 上游 socket() 失败 errno=\(errno)")
            }
            rp = cur.pointee.ai_next
        }
        freeaddrinfo(resolved)

        guard upstreamFd >= 0 else {
            os_log(.default, "[ProxyScan] 桥: 上游连接失败 errno=%d", errno)
            ProbeLog.log("bridge: 上游全部候选连接失败 errno=\(errno)")
            failureHandler("连不上上游 \(up.0):\(up.1)")
            _ = writeAll(clientFd, [0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) // connection refused
            return
        }
        os_log(.default, "[ProxyScan] 桥: 上游已连接，发送 CONNECT 握手")
        ProbeLog.log("bridge: 上游已连接，发 CONNECT 握手")

        // CONNECT 握手：发请求 → 严格解析响应头；非 2xx 透传给客户端；200 后残余字节原样转发
        let request = "CONNECT \(bracketedHost):\(target.port) HTTP/1.1\r\nHost: \(bracketedHost):\(target.port)\r\n\r\n"
        guard writeAll(upstreamFd, Array(request.utf8)) else { close(upstreamFd); return }

        guard let (status, leftover) = readConnectResponse(upstreamFd) else {
            ProbeLog.log("bridge: 上游 CONNECT 握手无响应")
            failureHandler("上游 \(up.0):\(up.1) 握手无响应")
            close(upstreamFd)
            _ = writeAll(clientFd, [0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            return
        }

        guard (200...299).contains(status) else {
            // 非 2xx：响应头 + 残余字节原样透传给应用侧
            ProbeLog.log("bridge: 上游 CONNECT 返回 \(status)")
            failureHandler("上游返回非 2xx（\(status)）")
            _ = writeAll(clientFd, leftover)
            close(upstreamFd)
            return
        }

        // 成功：回 SOCKS5 成功应答（残余 leftover 是隧道内首包数据）
        guard writeAll(clientFd, [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) else {
            close(upstreamFd); return
        }
        if !leftover.isEmpty {
            guard writeAll(clientFd, leftover) else { close(upstreamFd); return }
        }
        ProbeLog.log("bridge: CONNECT \(target.host):\(target.port) 隧道建立")
        successHandler()

        relayBidirectional(clientFd: clientFd, upstreamFd: upstreamFd, label: "\(target.host):\(target.port)")
    }

    /// 读取 CONNECT 响应直到 \r\n\r\n；返回 (状态码, 头后残余字节)
    private func readConnectResponse(_ fd: Int32) -> (Int, [UInt8])? {
        var buf = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buf.count < 64 * 1024 {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buf.append(contentsOf: chunk[0..<n])
            if let range = findHeaderEnd(buf) {
                let header = buf[0..<range.0]
                let leftover = Array(buf[range.1...])
                let lineEnd = header.firstIndex(of: 0x0D) ?? header.endIndex
                let statusLine = String(bytes: header[header.startIndex..<lineEnd], encoding: .ascii) ?? ""
                // 状态行形如 "HTTP/1.1 200 Connection established"
                let parts = statusLine.split(separator: " ")
                if parts.count >= 2, let status = Int(parts[1]) {
                    return (status, leftover)
                }
                return nil
            }
        }
        return nil
    }

    private func findHeaderEnd(_ buf: [UInt8]) -> (Int, Int)? {
        // 返回 (\r\n\r\n 起始下标, 其后首字节下标)
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) where buf[i] == 0x0D && buf[i+1] == 0x0A && buf[i+2] == 0x0D && buf[i+3] == 0x0A {
            return (i, i + 4)
        }
        return nil
    }

    // MARK: - 双向 relay（半关闭传播 + RST 静默关双 + 字节计数，§4）

    private func relayBidirectional(clientFd: Int32, upstreamFd: Int32, label: String) {
        let group = DispatchGroup()
        let abortLock = NSLock()
        var aborted = false
        // 一侧 RST/写失败 → 双侧 shutdown，唤醒对向阻塞的 read；否则 group.wait 永挂、fd/线程泄漏
        func abortBoth() {
            abortLock.lock()
            let already = aborted
            aborted = true
            abortLock.unlock()
            guard !already else { return }
            shutdown(clientFd, SHUT_RDWR)
            shutdown(upstreamFd, SHUT_RDWR)
        }
        group.enter()
        Thread.detachNewThread { [weak self] in
            let err = self?.pump(src: upstreamFd, dst: clientFd, countTx: false, label: label) ?? true
            if err { abortBoth() }
            group.leave()
        }
        // 当前（每连接专用）线程方向：client → upstream，之后关 upstream 写口
        if pump(src: clientFd, dst: upstreamFd, countTx: true, label: label) { abortBoth() }
        group.wait()
        shutdown(clientFd, SHUT_RDWR); close(clientFd)
        shutdown(upstreamFd, SHUT_RDWR); close(upstreamFd)
    }

    /// 单向泵：src read → dst write；EOF → shutdown(dst, WR)；错误 → 返回 true（上层关双侧）
    @discardableResult
    private func pump(src: Int32, dst: Int32, countTx: Bool, label: String) -> Bool {
        var buf = [UInt8](repeating: 0, count: 16384)
        var total = 0
        let dir = countTx ? "c→u" : "u→c"
        while true {
            let n = read(src, &buf, buf.count)
            if n == 0 {
                ProbeLog.log("bridge: relay eof \(label) \(dir) bytes=\(total)")
                shutdown(dst, SHUT_WR) // 半关闭传播
                return false
            }
            if n < 0 {
                if errno == EINTR { continue }
                ProbeLog.log("bridge: relay err \(label) \(dir) bytes=\(total) errno=\(errno)")
                return true // RST 或错误：静默退出，上层关闭双侧
            }
            total += n
            if countTx { stats.addTx(n) } else { stats.addRx(n) }
            if !writeAll(dst, Array(buf[0..<n])) {
                ProbeLog.log("bridge: relay 写失败 \(label) \(dir) bytes=\(total) errno=\(errno)")
                return true
            }
        }
    }

    // MARK: - 环回目标本机直连

    private func directConnectAndRelay(_ clientFd: Int32, target: (host: String, port: Int, raw: [UInt8])) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var resolved: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(target.host, String(target.port), &hints, &resolved) == 0, resolved != nil else {
            _ = writeAll(clientFd, [0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            return false
        }
        var fd: Int32 = -1
        var rp: UnsafeMutablePointer<addrinfo>? = resolved
        while let cur = rp {
            let cand = socket(cur.pointee.ai_family, cur.pointee.ai_socktype, cur.pointee.ai_protocol)
            if cand >= 0 {
                let ok = connect(cand, cur.pointee.ai_addr, cur.pointee.ai_addrlen)
                ProbeLog.log("bridge: 直连 \(target.host):\(target.port) family=\(cur.pointee.ai_family) connect rc=\(ok) errno=\(ok == 0 ? 0 : errno)")
                if ok == 0 { fd = cand; break }
                close(cand)
            }
            rp = cur.pointee.ai_next
        }
        freeaddrinfo(resolved)
        guard fd >= 0 else {
            ProbeLog.log("bridge: 直连 \(target.host):\(target.port) 全部失败")
            _ = writeAll(clientFd, [0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            return false
        }
        guard writeAll(clientFd, [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) else { close(fd); return false }
        successHandler()
        relayBidirectional(clientFd: clientFd, upstreamFd: fd, label: "\(target.host):\(target.port)")
        return true
    }

    // MARK: - 读写工具

    private func readFully(_ fd: Int32, _ buf: inout [UInt8], _ n: Int) -> Bool {
        var off = 0
        while off < n {
            let r = read(fd, &buf[off], n - off)
            if r <= 0 { return false }
            off += r
        }
        return true
    }

    func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var off = 0
        while off < bytes.count {
            let w = bytes[off...].withUnsafeBytes { ptr in
                write(fd, ptr.baseAddress, bytes.count - off)
            }
            if w <= 0 { return false }
            off += w
        }
        return true
    }

    private func errnoError(_ what: String) -> NSError {
        NSError(domain: "ProxyScanBridge", code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "\(what) 失败: errno \(errno)"])
    }
}

enum ProxyScanPorts {
    static let socks5: UInt16 = 10808
    static let dnsServer = "223.5.5.5"
}
