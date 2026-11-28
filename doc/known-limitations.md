# 已知限制登记

> 验收不符或用户反馈问题时先查本文档定性：设计如此 / 平台限制 / 待修缺陷。

## iOS

| 限制 | 定性 | 说明 |
|---|---|---|
| 本机无法编译/调试 iOS | 平台限制 | 开发机为 Linux，Xcode 仅 macOS。验证方式：GitHub Actions macOS runner 构建 unsigned IPA 通过（M5 起双工作流绿）+ 代码评审；真机行为待有 Mac 后补验 |
| iOS 真机运行 | 已验证（越狱真机） | iPhone 7 / iOS 15.8.4（Dopamine rootless + TrollStore）端到端验通（2026-11-28）：扫码 → VPN 启动 → Safari HTTPS 整页经 Burp 抓包，并发 40/40 连接全通。修复历程见 vpn-forwarding-design.md §9.3（DNS 覆盖、桥线程模型、hev 泵阻塞） |
| 安装需侧载或付费账号 | 平台限制 | 越狱机：AppSync Unified + ideviceinstaller 直装 unsigned IPA（先 `launchctl reboot userspace`），二进制需 ldid 2.1.5+ `-Cadhoc` 假签名带 entitlements，完整路线见 build-run.md；TrollStore 路线同样已验通（ldid 双签 Runner/PacketTunnel 后 trollstorehelper install）。非越狱机：免费 Apple ID 侧载 7 天过期、限 3 个 App，且 **Network Extensions 被 Apple API 层拒绝（4100）**，profile 无 networkextension entitlement，保存 VPN 配置 permission denied——免费侧载装得上但 VPN 功能不可用，需 99 美元/年付费账号。注：2026-10-21 起旧 AltServer 全报 -80045，用 jaakkopalvaila NG 版 |
| iOS 无法自动安装/枚举 CA | 平台限制 + 引导待修 | App 只能把 Burp CA 存到临时文件并弹分享面板；iOS 无 API 可打开描述文件安装页。实际路径：分享面板存到「文件」→ **在「文件」中打开 .cer** 触发下载描述文件 → 设置 → 通用 → VPN 与设备管理 安装 → 证书信任设置完全信任。App 现有文案漏了“在文件中打开”一步（仅存储不触发安装），且该流程尚未在真机按文案走通（验收机 CA 为此前装入并已信任）——引导文案/流程待修 |
| App Group UserDefaults 跨进程写不落盘 | 平台限制（已绕过） | TrollStore/侧载签名环境下，扩展与 Runner 共享的 UserDefaults suite 写入不持久（plist mtime 冻结、Runner 恒读旧值，2026-11-28 实证）；状态/统计改为直写 App Group 容器 plist 文件，不依赖 UserDefaults。正常签名环境未验证 |

## 证书（Burp CA）

| 限制 | 定性 | 说明 |
|---|---|---|
| Android 11+ 无法一键静默安装用户 CA | 平台限制 | 系统禁止应用携带证书数据直接调用安装器（`KeyChain.createInstallIntent` 被限制，Reqable 非 root 同样只能下载后手动安装）。App 已做到自动获取 + 保存到 `Download/BurpSuite-CA.cer` + 跳转安全设置 + 回 App 指纹复检，最终确认必须在系统 UI 完成。注：部分设备 MediaStore 落盘名被系统追加成 `BurpSuite-CA.cer.crt`（2026-11-28 Pixel 2 实测），选择器里按此名找，功能无碍 |
| 用户 CA 不被部分被测 App 信任 | 被测 App 侧限制 | targetSdk 24+ 且未配置 `networkSecurityConfig` 的应用默认不信任用户 CA；浏览器通常可用。免 root 无解，需在被测 App 侧处理 |
| 不支持 root / 系统证书 | 设计如此 | 定位免 root 用户证书；不做写入系统信任库、不自动点击系统页面 |
| 非 Burp 代理或被关闭内建端点时取不到 CA | 设计如此 | 证书仅从 `http://burp/cert`、`http://burpsuite/cert` 获取；失败文案明确，保留 build-run.md 的手动导入兜底 |

## 网络能力

| 限制 | 定性 | 说明 |
|---|---|---|
| IPv6 不支持 | 设计如此（本期） | Builder 只配 `0.0.0.0/0`；IPv6 流量不进隧道。后续按需求评估 |
| 非 53 端口 UDP 丢弃 | 设计如此 | Burp 为 HTTP 代理，无法承载 UDP；游戏/语音类 UDP 应用不受影响地直连失败，需断开 VPN 使用。浏览器 QUIC（UDP/443）同样被丢弃，浏览器会超时回退 TCP，首屏可能略慢 |
| DNS 走公共 DNS 直连不过 Burp | 设计如此 | Burp 无法解析 DNS over UDP；域名在 CONNECT 中明文传给 Burp，抓包仍可见 |
| SSL pinning 的 App 抓不到明文 | 被测 App 侧限制 | 隧道层正确，但 App 拒绝 Burp 证书。需在测试机上另行处理（如 Frida/重打包） |
| Burp 看到的全部是 CONNECT 隧道 | 设计如此 | IP 层转发的必然结果；HTTP 明文站点 Burp 可解，HTTPS 需装 CA |

## 设备/厂商

| 限制 | 定性 | 说明 |
|---|---|---|
| ColorOS 后台冻结 | 平台限制 | 一加/OPPO 需在系统设置允许本 App 后台运行并关闭电池优化，否则灭屏后连接中断 |
| ColorOS 拦截应用 logcat | 平台限制（已缓解） | untrusted_app 日志不进 logcat；引擎关键事件落盘 `files/vpn-engine.log`，debug 包用 `adb shell run-as com.proxyscan.proxy_config_scan cat files/vpn-engine.log` 读取 |
| `VpnService.protect()` 不可靠（ColorOS 及原生 Android 11 均观察到） | 平台限制（已缓解） | 一加 ColorOS 离主线程调用返回 false 或抛 @UiThread 异常（即便切主线程也可能 false）；Pixel 2 原生 Android 11 上恒 false（含环回，2026-11-28 实测）。protect 降级为尽力调用，防回环由 `addDisallowedApplication(self)` 兜底（内核级路由排除，与 protect 无关） |
| USB 安装大 APK 易掉线 | 平台限制（已缓解） | 用 `--split-per-abi` 出小包 + `script/adb-install.sh` 自动重试 |

## 其他

| 限制 | 定性 | 说明 |
|---|---|---|
| Burp 插件功能已实现（M4 后迭代） | — | 零配置：进程反查自动发现 Burp 监听地址（见 burp-plugin.md）；无 Listener 时支持手动填写兜底 |
| 切蜂窝网络后 VPN 上游不可达 | 设计如此 | Burp 在局域网；切网后需重新扫码（历史记录一键复用） |
