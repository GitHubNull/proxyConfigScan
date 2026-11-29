# Changelog

## [0.4.0] - 2026-11-29

iOS 证书安装改造：App 内一键拉起 Safari 触发系统描述文件下载，替代"分享面板存文件→文件中打开"的断链路径；iPhone 7 / iOS 15.8.4 真机全流程验通（Safari 允许 → 设置安装 → 完全信任 → HTTPS 经 Burp 抓包）。

### Changed
- iOS `installCa` 改起一次性 127.0.0.1 HTTP 服务（NWListener 限 loopback、`beginBackgroundTask` 保活、60s 未服务自动关闭），以 `application/x-x509-ca-cert` MIME 喂 Safari 直接触发"下载配置描述文件"系统流程；证书仍每次从当前 Burp 代理现取，不缓存
- CA 卡片引导文案按平台区分：iOS 显示 Safari 允许 → 设置安装 → 证书信任设置完全信任三步；确认弹窗同步改浏览器下载口径
- 删除 CA 状态机的 `shared` 阶段（分享面板投递路径废弃，无生产者）

## [0.3.0] - 2026-11-28

iOS 端 VPN 转发全链路真机验通（iPhone 7 / iOS 15.8.4 越狱 + TrollStore 侧载）：扫码 → 启动代理 → Safari HTTPS 整页经 Burp 抓包，并发 40/40 全通。

### Added
- iOS PacketTunnel 落地：hev-socks5-tunnel 经 socketpair 桥接 packetFlow；本地 SOCKS5 桥双栈监听 127.0.0.1 与 [::1]（provider 进程内 v4-mapped 回环被内核拒 errno 49，hev 指向 ::1 真 v6 回环）；隧道内 DNS 转发 223.5.5.5（poll 限时 5s + 并发上限 24）
- 扩展与 Runner 共享状态改 App Group 容器 plist 文件直写（TrollStore/侧载签名下 UserDefaults 跨进程写不落盘）；运行态 UI 以 NEVPNStatus 为事实源
- Android 端测试交接文档 `doc/handover-android-testing.md`（面向接手测试的 AI 代理，自包含环境/任务/坑/禁区）

### Fixed
- iOS 页面只加载第一个资源：hev↔packetFlow 双向泵与桥 accept/单连接/relay 全部改专用 Thread（GCD 全局池 64 上限被长驻任务占满，accept/握手饿死），socketpair 收发缓冲调至 1MB（hev netif_output 为阻塞 writev，缓冲满冻结整个 hev 事件循环）；桥 relay 错误路径双侧 shutdown，修复 RST 后 group.wait 永挂的线程/fd 泄漏
- iOS 不设 NEDNSSettings 时系统丢弃 Wi-Fi resolver 致全设备解析失败：显式下发 223.5.5.5 进隧道
- Android 同进程二次启动 VPN 全 TCP RST：自带 lwip init handler 重编号 netif.num=0（静态递增与监听硬绑 "ho0" 冲突）
- Android 停止 VPN 后服务吊命：ACTION_STOP 补 stopSelf()
- Android CA 检测区分指纹精确/名称兜底：陈旧 Burp CA 给出重新安装入口
- Android 状态栏通知图标显示为实心方块：换专用透明底白图形小图标（系统只取 alpha 蒙版着色）
- 构建：AGP 9.1.0→9.1.1（CI Flutter 稳定版抬最低要求）

## [0.2.1] - 2026-11-28

### Fixed
- Burp 插件在 Windows 上读不到监听器：Windows JDK 17/21 的 `ProcessHandle.Info.commandLine()` 恒为空，`java -jar burpsuite_*.jar` 启动时镜像路径也不含 burpsuite，仅按命令行特征找 Burp 进程必然失败。改为以插件宿主进程 pid 为主反查 netstat，命令行/镜像路径特征降为多实例补充
- Burp 插件 netstat 解析不识别 Windows IPv6 方括号地址（`[::]`/`[::1]`）：绑定全部接口时不会替换本机局域网 IP、回环监听不出改绑指引。现先归一化地址再判定
- Burp 插件 netstat 调用稳健化：Windows 走 `System32` 绝对路径、15s 超时、显式 ASCII 解码；反查失败日志改为带实际 pid 的可诊断信息

## [0.2.0] - 2026-11-07

### Added
- 专属 App 图标：扫码框 + 自下而上隧道箭头（深青渐变底），覆盖 Android 传统/自适应/单色主题图标与 iOS 全尺寸；母版与导出脚本见 `src/mobile/icon/`
- 状态页「HTTPS 抓包证书」卡片：一键从当前/最近的 Burp 代理获取 CA——Android 11+ 保存到 `Download/BurpSuite-CA.cer` 并跳安全设置引导手动安装（<11 直接弹系统安装器），iOS 保存到文件并弹分享面板；安装后按 SHA-256 指纹复检状态
- 「最近一次扫码」持久化：DB v2 新增 `last_scan` 单行表，扫码成功双写；状态页冷启动仍可展示并一键回填启动

### Fixed
- 扫码成功后相机仍占用：相机改为仅在「扫码页可见 + App 前台 + 等待扫码」时运行，成功/失败/切页/退后台/启动代理即释放，连续扫码自动恢复
- 状态页“最近一次扫码”恒为空：改读持久化的最近扫码记录，不再依赖启动后即被清空的内存状态
- 历史记录写入与首次加载竞态：写操作串行化，避免新记录被旧列表覆盖

## [0.1.1] - 2026-11-06

### Added
- GitHub Actions 新增 `burp-plugin.yml`：push main/PR/手动触发，JDK 21 跑 `mvn test` + `mvn package`，上传插件 jar artifact（与 android/ios 工作流同列，doc/build-run.md 已同步）

## [0.1.0] - 2026-11-06

首个发布版本。扫码配置 Burp 代理 → VPN 本地转发抓包全链路可用（Android 实机验证；iOS 编译走 GitHub Actions CI）。

### Added
- APP 扫码启动成功 → 提示 → 自动跳转「运行状态」页；识别失败 2 秒自动恢复扫码
- 动作进行中态（`VpnAction` + `runVpnAction`）：VPN 授权弹窗等 MethodChannel 挂起窗口期间按钮转圈禁用，状态页启停、历史页复用统一走该入口
- 历史记录复用拦截：回环地址（127.0.0.0/8、::1、localhost）直接阻断并提示；非局域网地址二次确认
- Burp 插件回环监听引导面板：选中回环地址时给出四步图文引导 + 本机局域网 IP 一键复制
- Burp 插件 Swing UI 重设计（`Ui`/`Preview` 组件）：主题色跟随 Burp、卡片化布局、统一主/幽灵按钮与输入框样式

### Fixed
- 流量统计恒定为零：统计事件在后台线程投递 EventSink 触发 `@UiThread` 校验异常，`scheduleAtFixedRate` 首次异常后静默停摆——所有事件统一改经主线程 Handler 投递，发送失败仅记日志
- 扫码出结果后相机持续占用：出结果即停相机、返回等待态再重启
- `ProxyListenerDetector` 伴随插件 UI 重设计修正
