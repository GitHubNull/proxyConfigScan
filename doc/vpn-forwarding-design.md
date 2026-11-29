# VPN 转发详细设计

> Android 与 iOS 两套原生实现**共同遵守**本文档的通道 API、CONNECT 转发条款与状态机。平台差异单独标注。

## 1. 数据流

```
App 流量 ── tun ──> libtun2socks(用户态TCP栈) ── SOCKS5 ──> 本地桥(127.0.0.1:10808)
                                                          │
            UDP/53 ── udpgw 协议 ──> DnsForwarder(127.0.0.1:7300)
                                                          │
                                              CONNECT host:port ──> Burp 上游
```

- tun2socks 只做 IP/TCP（含 TCP 重传、乱序），不认识 HTTP；向上游发 CONNECT 是本地桥的职责。
- 本地桥所有出网 socket 必须经 `VpnService.protect()`（Android）/ 系统隧道外发（iOS 扩展内天然不经隧道）。

## 2. Android VpnService.Builder 参数表

| 参数 | 值 | 说明 |
|---|---|---|
| session | `ProxyScan` | 系统 VPN 对话框显示名 |
| address | `10.10.10.2/32` | 私有段，避开常见热点段 |
| route | `0.0.0.0/0` | 全量 IPv4 进 tun（IPv6 不支持，见 known-limitations） |
| DNS | `223.5.5.5` | 公共 DNS 直连，**不过 Burp** |
| MTU | 1500 | |
| disallowed | 自身包名 | 防回环第一道保险 |

tun2socks 侧的 lwip 内网参数必须与 Builder 一致：`--netif-ipaddr 10.10.10.2 --netif-netmask 255.255.255.0`，经 JNI `Tun2Socks.run(tunFd, mtu, netifIp, netifMask, socksAddr, udpgwAddr)` 传入（`src/mobile/android/app/src/main/cpp/tun2socks_jni.c`）。

JNI 用自带 handler 替代 badvpn 原版 `lwip_init_job_hadler`：原版把监听 pcb 硬绑 `"ho0"`，而 lwIP `netif_num` 文件静态跨 run 递增，同进程第二次启动网卡变 `ho1` → `netif_is_named` 永不命中 → pretend_tcp 对所有 SYN 回 RST（UDP 走 udpgw 不受影响）。自带 handler 在 `netif_add` 后立即把 `the_netif.num` 重编号为 0（此刻尚无 pcb 引用，安全）。另注意 `libtun2socks.so` 为预编译产物：改 cpp 必须先 `script/build-tun2socks.sh` 再 `script/android-build.sh`，后者不重编 C。

## 3. 通道 API（双端同面）

### 3.1 MethodChannel `proxy_scan/vpn`（Flutter → 原生）

| 方法 | 参数 | 返回 | 说明 |
|---|---|---|---|
| `start` | `{host: String, port: int}` | `{ok: true}` | 未授权时抛 `PlatformException(code: USER_DECLINED_CONSENT)` |
| `stop` | - | `{ok: true}` | 停止转发、撤 VPN、停服务 |
| `status` | - | `{state, upstream, error}` | 冷启动/重建时同步快照 |
| `prepare` | - | `{granted: bool}` | 仅弹系统 VPN 授权框预热 |
| `clearError` | - | `{ok: true}` | error 态复位 idle |

### 3.2 EventChannel `proxy_scan/vpn_events`（原生 → Flutter，1s 一帧）

```json
{"type":"state","state":"running","upstream":"192.168.1.10:8080"}
{"type":"stats","txBytes":12345,"rxBytes":67890,"activeConnections":3,"dnsQueries":12,"udpDropped":2}
{"type":"error","code":"UPSTREAM_UNREACHABLE","message":"连接上游超时"}
```

### 3.3 状态机

```
idle ──start──> preparing ──授权通过──> running ──stop──> stopping ──> idle
                     │拒绝                    │上游断开/内部错误
                     v                        v
              idle(授权拒绝)              error ──clearError──> idle
```

状态枚举：`idle / preparing / running / stopping / error`。

### 3.4 错误码

| code | 含义 |
|---|---|
| `USER_DECLINED_CONSENT` | 用户拒绝 VPN 授权 |
| `UPSTREAM_UNREACHABLE` | 连不上 Burp 上游（10s 超时） |
| `TUNNEL_HANDSHAKE_FAILED` | CONNECT 握手非 2xx/被重置 |
| `TUN_OPEN_FAILED` | VpnService establish 失败 |
| `INTERNAL` | 其他 |

### 3.5 MethodChannel `proxy_scan/system`（Flutter → 原生，双端同面）

| 方法 | 参数 | 返回 | 错误码 | 说明 |
|---|---|---|---|---|
| `caStatus` | - | `{supported: bool, installed: bool?, subject?: String, fingerprintSha256?: String, matchType?: String}` | `CA_INTERNAL` | Android 枚举 `AndroidCAStore`；`installed=null` 表示平台无法枚举（iOS）；`matchType`=`fingerprint`（与本机记录指纹精确匹配）/ `subject`（仅名称兜底，未必属于当前 Burp，UI 须提供重新获取安装入口） |
| `installCa` | `{bytes: Uint8List, name: String}` | `{state: "launched"｜"saved", fileName?: String}` | `CA_INVALID_CERT` / `CA_UNSUPPORTED` / `CA_STORAGE_FAILED` / `CA_INTERNAL` | 立即返回，不挂起等待系统 UI；结果由 App resume 后 `caStatus` 复检 |
| `openAppSettings` | - | `{ok: bool}` | - | 应用详情设置页（相机权限引导） |
| `openSecuritySettings` | - | `{ok: bool}` | - | Android 安全设置；iOS 无对应入口返回 false |

- **证书来源**：Dart 侧仅从当前 VPN 上游（运行中）或最近一次扫码的代理拉取，经该代理请求 `http://burp/cert`（失败回落 `http://burpsuite/cert`）；限时 8s、限长 64 KiB、仅接受 HTTP 200，DER 由原生 `CertificateFactory` / `SecCertificateCreateWithData` 二次校验。
- **Android < 11（API < 30）**：`KeyChain.createInstallIntent` 弹系统安装器，返回 `launched`。
- **Android ≥ 11（API ≥ 30）**：系统禁止应用携带证书数据直装用户 CA；证书落 `Download/BurpSuite-CA.cer`（MediaStore，`IS_PENDING` 两步）后跳安全设置，返回 `saved`。检测优先按保存的 SHA-256 指纹匹配 `AndroidCAStore`，subject 含 `PortSwigger` 仅作兜底。
- **iOS**：起一次性 127.0.0.1 HTTP 服务（NWListener 限定 loopback，`beginBackgroundTask` 换取切到 Safari 后的投递时间，60s 未服务自动关闭），以 `application/x-x509-ca-cert` MIME 返回 DER 并拉起 Safari，触发系统“下载配置描述文件”流程，返回 `launched`；用户在 Safari 点「允许」后到 设置 → 通用 → VPN 与设备管理 安装，再到 证书信任设置 完全信任。iOS 无法枚举用户信任库，`caStatus.installed` 恒为 null。
- 安装的用户 CA 仅对浏览器及主动信任用户证书的应用生效；targetSdk 24+ 且未配置 `networkSecurityConfig` 的被测 App 仍不信任（见 known-limitations）。

## 4. CONNECT 转发条款（双端同规约）

1. 每个目标 TCP 连接，向上游发送：
   ```
   CONNECT host:port HTTP/1.1\r\nHost: host:port\r\n\r\n
   ```
   不携带其他头。
2. **严格解析响应头至 `\r\n\r\n`**；状态码必须 2xx。
3. 非 2xx 响应：**整体原样透传**给应用侧连接后关闭（应用拿到真实 407 等）。
4. **200 前缓冲**：按字节流解析头，越过边界后的残余字节**原样作为首包 payload 转发**，不得丢弃（服务器可能在状态行后立即开始 TLS ClientHello）。
5. 连接/读/写超时 10s → `UPSTREAM_UNREACHABLE`。
6. 双向 relay 8–16KB 缓冲；`read == -1` 时对向 `shutdownOutput()`（**半关闭传播**）；`ECONNRESET` 静默关闭双侧。
7. 字节计数（tx/rx）实时计入统计帧。

## 5. DNS / UDP

- Android：tun2socks `--udpgw-remote-server-addr 127.0.0.1:7300 --udpgw-transparent-dns`；badvpn 的 udpgw 走 **TCP** 且帧封装为 PacketProto（2B **小端**长度 + 载荷，badvpn 协议全小端；BAddr 端口为网络字节序直通），载荷 = `udpgw_header`(1B flags + 2B conid) + 地址(IPv4 4B IP + 2B 端口) + payload；flags：KEEPALIVE=1 / DNS=4 / IPV6=8。`DnsForwarder` 为 TCP 服务器：KEEPALIVE 原样回显；仅放行目标端口 53，payload 经 protected UDP 发 223.5.5.5:53，响应按原 conid/原始地址回填；其余 UDP 丢弃并 `udpDropped++`；多查询并发线程 + 写口加锁防帧交错。
- 注意：tun2socks 会把 udpgw 目标（127.0.0.1:7300）也作为普通目标走 SOCKS CONNECT，本地桥对**环回目标一律本机直连**，不经上游代理。
- iOS：**NEDNSSettings 必须显式下发（223.5.5.5，进隧道）**——不设时 iOS 在默认路由被隧道接管后会丢弃 Wi-Fi resolver（实测 resolver #1 无 nameserver、全设备解析 EAI_NONAME）；系统全局 DNS 不可编程读取（SCDynamicStore 仅 macOS；iOS 无 /etc/resolv.conf），无法指回 Wi-Fi DNS。查询经 hev 的 SOCKS5 UDP ASSOCIATE 到本地桥：仅放行 53、bridge 忽略目标地址一律直连转发 223.5.5.5（与 Android DnsForwarder 同语义）、poll 限时 5s、并发上限 24（防查询风暴占满 GCD 线程池）、clientFd EOF 退出防僵尸；其余 UDP 丢弃计数。

## 6. 前台服务（Android，targetSdk 36 合规）

- `foregroundServiceType="specialUse"` + `PROPERTY_SPECIAL_USE_FGS_SUBTYPE`；权限 `FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_SPECIAL_USE`、`POST_NOTIFICATIONS`、`INTERNET`。
- `START_STICKY`；通知 channel `vpn_service` 低重要性，内容显示"运行中 · 上游 host:port"。
- `onDestroy` 逆序清理：relay 线程中断 → 本地桥关闭 → `Tun2Socks.stop()` → tun fd close → 通知移除。

## 7. 清理顺序（stop 全链路）

1. EventChannel 推 `stopping`。
2. 关闭本地桥监听 socket（accept 循环退出，在途连接由 relay 完成或随 socket close 终止）。
3. `Tun2Socks.stop()`（内部 `terminate()`：quitting=1 + BReactor_Quit，TCP 定时器保证 ≤250ms 退出事件循环并释放 lwip/netif）。
4. `vpnInterface.close()`。
5. 停前台服务、释放 wake lock。
6. 推 `idle`。

## 8. 电量与休眠

- running 态持有 `PARTIAL_WAKE_LOCK`（引用计数），关屏不断连。
- 首次启动引导用户对本 App 关闭电池优化（跳系统设置页）；ColorOS 后台冻结另见 known-limitations。

## 9. iOS 实现（M5 定案）

### 9.1 TCP 栈选型结论（评估于 2026-11-06）

**选定 hev-socks5-tunnel（heiher/hev-socks5-tunnel）**，证据：

- 官方支持 iOS/macOS：`build-apple.sh` 一键产出 `HevSocks5Tunnel.xcframework`；README 明示
  平台列表含 iOS；MIT；纯 C；活跃维护（评估当日仍有提交，2k+ star）。
- 库模式：静态库 + `run(config_path)` / `quit()` 嵌入式 API，适合编进 PacketTunnel extension。
- NetworkExtension 集成模式（issue #12 结论 + 官方 Apple 构建）：扩展进程自建 utun 接口、
  把 fd 交给隧道（`hev_socks5_tunnel_main` 系列入口），NE 侧只管网络设置与生命周期。

否决项：mieru（Go 内核，iOS 构建需引入 Go 工具链，重）；NEKit 系（Swift 用户态栈，维护风险）；
自写 TCP 栈（计划既定否决）。

### 9.2 Android → iOS 对应关系

| Android | iOS |
|---|---|
| VpnService + Builder | NEPacketTunnelProvider + NETunnelNetworkSettings |
| `protect(socket)` | 扩展进程内 socket 天然不经隧道 |
| badvpn tun2socks（BTAP_INIT_FD） | hev-socks5-tunnel（xcframework 静态库，扩展内同进程） |
| MethodChannel 桥 | FlutterMethodChannel（同方法名/参数/错误码） |
| VpnEngine 状态机 | PacketTunnel 内 Swift 状态机 + App Group 共享状态 |
| START_STICKY 前台服务 | NE 系统托管（无 FGS 概念） |

### 9.3 与 Android 的关键差异（实现注意）

1. **本地桥位置**：CONNECT 桥（SOCKS5 no-auth + CONNECT 子集 + 字节计数/半关闭）以 Swift
   重写在 **PacketTunnel extension 进程内**，监听 `127.0.0.1:10808`，同端口另起 `[::1]:10808`
   独立监听；hev 配置 `socks5.address` 指向 `::1`——provider 进程内 hev 连 v4-mapped
   127.0.0.1 被拒（errno 49，2026-11-28 实测），TCP 与 UDP relay（ATYP=IPv6 指向 `[::1]`）
   均走真 v6 回环。Swift 桥遵守 §4 CONNECT 转发条款（与 Kotlin 版逐条对齐）。
   **线程模型**：accept/单连接/单向泵全部用专用 Thread，不得用 GCD 全局队列跑长驻阻塞任务
   （全局池上限 64，页面并发下被连接泵+长驻 UDP associate 占满会饿死 accept/握手：实测 hev
   20 个 TCP 会话仅 11 个得到桥响应、其余卡死在 SOCKS5 响应，页面只出首资源）；UDP associate
   各占一条专用 Thread 且并发上限 64（hev 按流新建 associate 且不主动关控制连接）；仅 DNS
   转发短任务走全局池（并发上限 24）。packetFlow 双向泵同样专用 Thread；hev 的 netif_output
   为阻塞 writev，socketpair 缓冲调至 1MB（缓冲满会卡死 hev 事件循环，表现为已建隧道连接
   全部停收数据）。
2. **UDP/DNS 协议不同**：hev 走标准 **SOCKS5 UDP ASSOCIATE**（RFC 1928），不是 badvpn udpgw。
   **iOS DNS 覆盖**：NEDNSSettings 必须显式下发 223.5.5.5（进隧道）——不设时 iOS 丢弃 Wi-Fi
   resolver（实测 resolver #1 无 nameserver、全设备解析 EAI_NONAME）；系统全局 DNS 不可编程
   读取（SCDynamicStore 仅 macOS，iOS 无 /etc/resolv.conf），故无法指回 Wi-Fi DNS。查询经
   hev UDP associate 到本地桥，bridge 忽略目标地址一律直连转发 223.5.5.5（与 Android
   DnsForwarder 同语义），poll 限时 5s + 并发上限 24（v13 实测 NECP 托管 socket 上
   `SO_RCVTIMEO` 不生效、recv 永久阻塞致 174 查询后 GCD 线程池耗尽、bridge 停摆；限时+限并发
   即该事故的结构性修复）+ clientFd EOF 退出防僵尸；其余 UDP 丢弃 `udpDropped++`。
   Android 的 PacketProto/udpgw 帧格式**不适用** iOS 侧。
3. **上游下发**：Runner 侧 `NEVPNManager` 保存配置（`serverAddress` 存 `host:port`），
   `startVPNTunnel(options:)` 传参；extension 从 `options`/protocol 读取。
4. **状态回传**：extension 与 container 经 App Group **容器内 plist 文件**共享状态/统计
   （UserDefaults suite 在 TrollStore/侧载签名下跨进程写不落盘——plist mtime 冻结、Runner
   永远读旧值，2026-11-28 改文件直写）；Runner 侧 EventChannel 轮询转发给 Dart（双端事件面不变）。
   运行态 UI 的事实源是 `NEVPNStatus`，共享区只承载 stats/error/upstream 细节。
5. **签名**：NetworkExtension（packet-tunnel-provider）+ App Groups entitlement；
   免费 Apple ID 7 天侧载，长期需付费账号（99$/年），见 known-limitations。

## 10. 流量统计

`VpnEngine` 内 `AtomicLong txBytes/rxBytes/dnsQueries/udpDropped` + `activeConnections`，1s 定时推 EventChannel；UI 状态页展示。
