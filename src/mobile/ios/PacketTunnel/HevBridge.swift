import os.log
import Foundation
import NetworkExtension

/// hev-socks5-tunnel C API（xcframework 静态库头文件 hev-main.h，见 doc/vpn-forwarding-design.md §9）
@_silgen_name("hev_socks5_tunnel_main_from_str")
private func hev_main_from_str(_ config: UnsafePointer<CChar>, _ len: UInt32, _ tunFd: Int32) -> Int32

@_silgen_name("hev_socks5_tunnel_quit")
private func hev_quit() -> Void

/// NEPacketTunnelFlow ↔ hev 的 fd 桥。
///
/// hev 在 Apple 平台的内置 utun 仅支持 macOS（hev-tunnel-macos.c 的 iOS 分支返回 dummy fd），
/// iOS 侧标准接法：自建 socketpair，把一端当 tun fd 交给 hev；hev 按 utun 帧格式读写——
/// 每个 IP 包前带 4 字节地址族头（本端补/剥）。
final class HevBridge {
    private var pair: (Int32, Int32) = (-1, -1)
    private var running = false

    /// hev 侧收包缓冲（family header 4B + MTU）
    private static let mtu = 1500

    /// 配置：隧道内部地址与 Android 对齐（10.10.10.2/32、MTU 1500、SOCKS5 指向本地桥）
    private func makeConfig() -> String {
        let logFile = NSTemporaryDirectory() + "hev.log"
        return """
        tunnel:
          name: utun
          mtu: \(Self.mtu)
          ipv4: 10.10.10.2
          icmp: 'off'
        socks5:
          # provider 进程内连 v4-mapped 127.0.0.1 被拒（errno 49），桥双栈监听，故指向 ::1 真 v6 回环
          address: '::1'
          port: \(ProxyScanPorts.socks5)
          udp: 'udp'
        misc:
          log-level: debug
          log-file: \(logFile)
        """
    }

    /// 启动 hev（阻塞调用，内部自建线程跑事件循环；本函数在后台线程调用）
    func run() -> Int32 {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else { return -1 }
        pair = (fds[0], fds[1])
        running = true
        // hev 侧 netif_output 是阻塞 writev：socketpair 缓冲满会把 hev 事件循环整体卡死。
        // 加大收发缓冲吸收突发（TLS 握手 flight 一次性 2-4KB，页面并发下瞬时多连接突发）。
        var sz: Int32 = 1 << 20
        for fd in [fds[0], fds[1]] {
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, socklen_t(MemoryLayout<Int32>.size))
        }
        os_log(.default, "[ProxyScan] hev: socketpair ok fds=%d,%d", fds[0], fds[1])

        let config = makeConfig()
        let rc: Int32 = config.withCString { ptr in
            hev_main_from_str(ptr, UInt32(config.utf8.count), fds[1])
        }
        os_log(.default, "[ProxyScan] hev: main_from_str returned rc=%d (0=quit 正常退出)", rc)
        return rc
    }

    func stop() {
        running = false
        hev_quit()
        // socketpair 两端关闭：读泵解除阻塞
        if pair.0 >= 0 { close(pair.0); pair.0 = -1 }
        if pair.1 >= 0 { close(pair.1); pair.1 = -1 }
    }

    /// packetFlow → hev：IP 包前补 4 字节地址族头（utun 帧格式，小端）
    ///
    /// readPackets 是完成回调式异步 API，必须在回调内串行发起下一次读取；
    /// 用同步 while 包一层会瞬间堆积海量未完成读取（CPU 打满、入包被复制多份）。
    /// 专用 Thread 起泵：GCD 全局池在页面并发下会被长驻任务占满（v16 桥事故同机理）。
    func startFlowToHevPump(_ packetFlow: NEPacketTunnelFlow) {
        Thread.detachNewThread { [weak self] in self?.readNext(packetFlow) }
    }

    private var flowPacketCount = 0
    private var flowByteCount = 0
    private var toFlowPacketCount = 0

    private func readNext(_ packetFlow: NEPacketTunnelFlow) {
        guard running else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            for (i, pkt) in packets.enumerated() {
                var header = UInt32(protocols[i].intValue == AF_INET6 ? AF_INET6 : AF_INET)
                var frame = withUnsafeBytes(of: &header) { Array($0) } + pkt
                let frameLen = frame.count
                let sent = frame.withUnsafeMutableBytes { ptr -> Int in
                    send(self.pair.0, ptr.baseAddress, frameLen, 0)
                }
                self.flowPacketCount += 1
                self.flowByteCount += pkt.count
                if self.flowPacketCount <= 80 || self.flowPacketCount % 25 == 0 || sent != frameLen {
                    ProbeLog.log("hev: flow→hev #\(self.flowPacketCount) len=\(pkt.count) proto=\(protocols[i].intValue) sent=\(sent)")
                }
                if sent != frameLen {
                    ProbeLog.log("hev: flow→hev send 失败 errno=\(errno) (pkt \(frameLen)B)")
                }
            }
            self.readNext(packetFlow)
        }
    }

    /// hev → packetFlow：读 utun 帧（4B 头 + IP 包），剥头后注入
    func startHevToFlowPump(_ packetFlow: NEPacketTunnelFlow) {
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            var buf = [UInt8](repeating: 0, count: 4 + Self.mtu + 64)
            while self.running {
                let n = recv(self.pair.0, &buf, buf.count, 0)
                if n > 4 {
                    // hev GENERIC_HEAD 写路径用 htonl(AF_INET) 大端族头（hev-tunnel.h），
                    // 取末字节；写方向 hev 不解释族头，本端小端补头即可
                    let family = Int(buf[3])
                    let pkt = Array(buf[4..<n])
                    if family == AF_INET {
                        packetFlow.writePackets([Data(pkt)], withProtocols: [NSNumber(value: AF_INET)])
                    } else if family == AF_INET6 {
                        packetFlow.writePackets([Data(pkt)], withProtocols: [NSNumber(value: AF_INET6)])
                    }
                    self.toFlowPacketCount += 1
                    if self.toFlowPacketCount <= 80 || self.toFlowPacketCount % 25 == 0 {
                        ProbeLog.log("hev: hev→flow #\(self.toFlowPacketCount) len=\(n - 4) fam=\(family)")
                    }
                    continue
                }
                if n < 0, errno == EINTR { continue }
                ProbeLog.log("hev: hev→flow 泵退出 n=\(n) errno=\(errno) 首字节=\(Array(buf[0..<min(4, max(n, 0))]))")
                break // 短帧/EOF/错误（含 stop 关 fd 唤醒）：退出避免忙等
            }
        }
    }
}
