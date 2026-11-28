# Android 端测试任务交接（AI 编程代理接手用）

> 本文档面向接手 Android 端测试的 AI 编程代理，自包含：现状、环境、任务清单、坑与禁区。
> 先读根目录 [AGENTS.md](../AGENTS.md)（硬规则），再读本文件；设计细节以 [architecture.md](architecture.md) 与 [vpn-forwarding-design.md](vpn-forwarding-design.md) 为准。
> 快照日期：2026-11-28（iOS 端 E2E 刚收口，见 §2）。

## 1. 项目一句话

扫码配置 Burp 代理 → 本地 VPN 转发抓包的跨平台工具。Android 数据流：
App TCP → VpnService tun fd → libtun2socks → 127.0.0.1:10808 本地 SOCKS5 桥 → `CONNECT host:port` 到 Burp → 双向 relay；UDP/53 → DnsForwarder 直连公共 DNS。

## 2. 现状快照（截至 2026-11-28）

- **iOS 端**：2026-11-28 真机 E2E 收口（iPhone 7 越狱机，Safari HTTPS 整页经 Burp 抓包，并发 40/40 全通），探针已清理（commit `e478bd9`）。
- **Android 端代码自 2026-11-07 后零改动**（`git log --since=2026-11-07 -- src/mobile/android src/mobile/lib` 为空），最后真机验收记录：
  - 2026-11-05：全链路验通（扫码 → VPN → CONNECT → Burp 出条目；HTTPS 经手动装 CA 后解密）。
  - 2026-11-07（一加 7T / Android 11）：App 内 CA 自动获取+安装引导、相机释放、最近扫码持久化、图标，四项验收通过。
- **当前版本**：pubspec `0.2.1+3`。
- **明确未覆盖（本次测试要补的面）**：
  1. **并发页面加载压力回归**——iOS 曾出"页面只加载第一个资源"缺陷（iOS 专有根因：GCD 线程池+hev 阻塞写），Android 实现不同（Kotlin 线程），从未做过同规模并发回归，**必须实测证明**；
  2. **Pixel 4（Android 11）未跑过本 App 全链路**（历史验证均在一加 7T；2026-11-28 已在 Pixel 2 walleye 补齐全链路）；
  3. 长稳（锁屏/后台）、切网场景未测。

## 3. 环境与设备

### 3.1 构建机（本机 Linux）

- 构建一律走 `script/android-build.sh`（显式 JAVA_HOME=21、SDK `~/dev_env/android/sdk`、代理 7890）；**不要直接 flutter build**（Gradle 需 JVM 17+）。
- adb：`~/dev_env/android/sdk/platform-tools/adb`。

### 3.2 Burp（本机，跑在 Linux 开发机）

- Community 版，`~/pentest_tool/BurpSuiteCommunity`（进程 java，命令行含 burpsuite.jar）。
- **绑定地址会变，用前必查**：`ss -tlnp | grep java`。当前实测绑 `[::ffff:192.168.31.94]:8080`——**连 127.0.0.1:8080 会被拒**（特定地址绑定非通配）。
- 主机侧对照实验：`curl -x http://192.168.31.94:8080 -k https://<可达域名>/`。
- Burp CONNECT 语义：**先连目标才回 200，靶不可达=挂起无响应**——别误判隧道坏；测试只用保证可达的域名。
- 本机局域网 IP 2026-11 为 192.168.31.94（动态分配，用时 `ip addr` 重查）。

### 3.3 测试设备（以 `adb devices -l` 实测为准，序列号↔机型会漂移）

| 设备 | 系统 | 连接 | 备注 |
|---|---|---|---|
| 一加 7T（HD1900） | Android 11 / ColorOS | LAN `192.168.31.37:5555` 或 USB | 历史验收机，ColorOS 坑见 §6.1 |
| Pixel 2（walleye） | Android 11，已 root/Magisk | USB `HT82N1A01056` | **2026-11-28 已跑 T0–T7 全链路**（本表曾误记为 Pixel 4）；无 SIM，蜂窝切换子项无法执行 |
| Pixel 4（flame） | Android 11，已 root/Magisk v31.1 | LAN `192.168.31.114:5555` 或 USB | 秒级 Doze（§6.2）；本 App 全链路未跑过 |

> **一加 15（PLK110，Android 16）是用户的生产生活主机，不是测试机**——本项目任何测试都不要用它、不要往上面装包（2026-11-28 用户明确）。

- LAN adb（`adb tcpip 5555`）**重启手机后失效**，需插 USB 重开；一加 7T 的「无线调试」开关不兼容经典 tcpip（5555 拒绝、mDNS 发现不到），只能插 USB 跑 `adb tcpip 5555`。

## 4. 构建与安装

```bash
script/android-build.sh build release     # split-per-abi 三包；debug 同理
# 产物：src/mobile/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk 等
```

**安装前三条铁律（都踩过）**：
1. **必查 APK 时间戳**（`ls -l .../flutter-apk/*.apk`）——构建失败被管道吞掉后装旧包的假"修复没生效"一天踩过两次；
2. 安装用 `script/adb-install.sh`（自动重试；USB 装大包易掉线）；
3. 装完 `adb shell am force-stop <pkg>` 再启动——`install -r` 后旧进程可能还活着，验收的是旧代码。

包名 `com.proxyscan.proxy_config_scan`。测试二维码：`script/gen-test-qr.sh 192.168.31.94 8080`（PNG 投屏扫码；二维码内容为回环地址时 App 硬拦截，设计如此）。

## 5. 测试任务清单（逐任务验收，证据留档）

> 通用约定：需用户持机的物理动作（扫码、VPN 授权弹窗、CA 系统确认页）**推到该步停下交用户**；其余 agent 自验。缺陷先定性（缺陷/设计如此/平台限制）再修。

### T0 环境就绪
- `adb devices -l` 确认目标机在线与机型；`ss -tlnp | grep java` 核对 Burp 绑定；host 侧 `curl -x http://<绑定IP>:<端口> -k https://www.baidu.com/ -o /dev/null -w '%{http_code}'` 得 200。
- 判据：三项全通。证据：命令输出。

### T1 装机与扫码配置
- 构建 → 查时间戳 → 安装 → force-stop → 冷启动；用户扫码（或手动输入连接串）→ 配置保存。
- 判据：状态页显示上游 `IP:端口`；历史页出现记录；同码扫两次历史仅一条（去重）。
- 证据：截屏 `adb exec-out screencap -p > x.png`；查库 `adb exec-out "run-as com.proxyscan.proxy_config_scan cat databases/<名>.db" > /tmp/x.db` 本机 sqlite3 查（设备无 sqlite3；debug 包才能 run-as）。

### T2 VPN 启停状态机
- 启动：用户点启动 + 系统授权弹窗（交用户）→ 状态页"运行中"；停止 → idle。
- 判据：UI 状态与 `dumpsys activity services` 中 VpnService 一致；引擎日志有启停记录。
- 证据：`adb shell run-as com.proxyscan.proxy_config_scan cat files/vpn-engine.log`（debug 包；ColorOS 拦 logcat，**别指望 logcat**，见 §6）。

### T3 HTTP 抓包
- 手机浏览器访问 `http://neverssl.com`（或 `adb shell curl http://neverssl.com`——**设备 VPN 开启时 adb shell 的 curl 自动走 VPN**，免 UI 触发；一加 7T 有 /system/bin/curl，他机先 `which curl`）。
- 判据：Burp HTTP history 出现条目；状态页统计计数增长。
- 证据：Burp history 截图 + 状态页截图。

### T4 HTTPS 抓包（CA 流程）
- 按 [build-run.md](build-run.md)「App 内自动获取」：状态页「安装 Burp CA」→ 保存 `Download/BurpSuite-CA.cer` → 跳系统设置 → **系统确认页交用户手动装** → 回 App 复检显示 subject。
- 然后浏览器访问 `https://cn.bing.com/`。
- 判据：无证书警告、页面完整、Burp 可见 HTTPS 请求（CONNECT + 解密后明文）。
- 注意：**删证书重测前必须 `am force-stop`**（进程内信任缓存）；**被抓目标 App（如 Chrome）装 CA 后也要 force-stop 重启**才信任（Conscrypt 启动时载信任锚）。
- Android 14+ 系统禁止程序化直装 CA、最终确认必须系统 UI 手动——平台限制，非缺陷（当前两台测试机均为 Android 11 不受此限；未来换高版本机器时适用）。

### T5 并发页面加载回归（核心新增项）
- 目的：证明 Android 版不存在 iOS 那种"已建隧道连接停收数据"缺陷。
- 设备侧 12 并发（adb shell，VPN 开着时自动走隧道）：
  ```bash
  for i in $(seq 1 12); do (curl -s -o /dev/null -w '%{http_code}\n' --max-time 25 https://cn.bing.com/ > /data/local/tmp/c$i.txt) & done; wait; grep -c 200 /data/local/tmp/c*.txt
  ```
  （`--max-time` 必带，防挂起；curl 不存在时换 `openssl s_client` 数握手完成，判据是"握手完成数"而非 verify 通过——openssl CLI 不读系统信任库。）
- 用户侧：Safari/Chrome 开 `https://cn.bing.com/`，**整页完整加载**（图片脚本全出）+ Burp 看到全部请求。
- 判据：12/12 × 2 轮 + 16 并发一轮全通；用户确认整页。
- 若不通过：按 iOS 同款分层证据链定位（设备并发计数 → 单连接细节 → host 侧 `ss -tin state established '( sport = :8080 )'` 看 bytes_acked/Recv-Q → vpn-engine.log 收尾行）。

### T6 稳定性
- 锁屏 10 分钟后回前台：隧道仍 Running、再开页面仍通（ColorOS 需先按状态页引导关电池优化，否则灭屏断连属平台限制，登记不算缺陷）。
- 切 Wi-Fi→蜂窝：上游不可达为设计如此（known-limitations），断 VPN 重扫码恢复。

### T7 UI/功能回归
- 状态页统计（tx/rx/活动连接）、停止按钮、CA 卡片状态、历史页复用、相机释放（退扫码页后相机关闭）。
- 证据：截屏逐页核对（Read 看图，数值级核对统计行）。

## 6. 已知坑速查（详表见 [known-limitations.md](known-limitations.md)）

### 6.1 ColorOS（一加 7T）

- **拦应用 logcat**：untrusted_app 的 `Log.*` 完全不进 logcat 主 buffer（`logcat --pid=<app>` 只剩系统标签；crash buffer 正常）。排障别指望 logcat——引擎关键事件已落盘 `files/vpn-engine.log`，debug 包用 `adb shell run-as com.proxyscan.proxy_config_scan cat files/vpn-engine.log` 读。
- **`VpnService.protect()` 不可靠**：工作线程调用返回 false 或抛 @UiThread 异常，切主线程也可能 false。防回环已由 `addDisallowedApplication(自身)` 兜底（uid 级路由排除，内核强制），**勿改回依赖 protect**。
- **后台冻结/灭屏断连**：状态页有「关闭电池优化」引导卡片（跳系统设置）；未加白名单时灭屏断连属平台限制，登记不算缺陷。
- **USB 装大包易掉线**：用 split-per-abi 小包 + `script/adb-install.sh` 自动重试；装完校验前掉线先怀疑线材。

### 6.2 Pixel 4（flame）专属

- **秒级 Doze**：闲置立即回 Doze（截屏全黑、`mWakefulness=Dozing`），AOD 上滑只展开通知栏且焦点卡死。稳定化：`settings put system screen_off_timeout 600000` + `settings put secure doze_always_on 0`，再 `input keyevent 224` 唤醒 + `wm dismiss-keyguard`（无锁屏密码时直接解锁）。
- **Magisk su 授权**：adb shell 的 `su` 默认被瞬时拒绝（logcat 报 `request rejected (2000)`，无弹窗）——须在 Magisk 超级用户页给 Shell(com.android.shell) 与目标 App 各勾一次授权。
- LAN `192.168.31.114:5555`（重启失效，插 USB `adb tcpip 5555` 重开）。

### 6.3 adb / UI 驱动通用

- **序列号↔机型漂移**：每次会话以 `adb devices -l` 的 product/model 为准，勿凭记忆钉死。连接异常时 `adb kill-server && adb start-server` → `lsusb` 查厂商 ID（2a70/22d9/05c6/18d1 均在规则内）→ `dmesg | tail` 确认枚举。
- **装包后旧进程存活**：`install -r` 后 `am start` 可能投递给仍在运行的旧进程（验收的是旧代码）——装完先 `am force-stop <pkg>` 再 start。
- **CA 相关两次 force-stop**：删证书重测前必须 force-stop（App 进程内信任缓存，否则页面保持"已安装"）；被抓目标 App（Chrome 等）装 CA 后也必须 force-stop 重启才信任（Conscrypt 进程启动时载信任锚）。
- **`input text` 含 `&` 静默截断**：单引号只被本机 shell 消费，设备端 `&` 被当后台符。正解双层引号：`adb shell "input text 'a&b'"`。
- **键盘收起后对话框移位**：`input text` 后软键盘把对话框顶到下排，`keyevent 4` 收键盘后按钮回到上排——收键盘后**重新截屏取坐标**再 tap；盲点旧坐标会点到空白处 dismissed 且无任何报错。
- **坐标换算**：Read 展示图有缩放（一加 7T 1080×2400→900×2000 即 ×1.2；Pixel 4 1080×2280→约 947×2000 即 ×1.14）——tap 前用 `ffprobe` 拿截屏真实分辨率换算；页面状态不同按钮纵向位置会变，**每次 tap 前重新截屏**。
- **通知栏展开吞掉所有 tap**（dump 里出现 `content-desc="Android 系统通知..."` 即是）：先 `cmd statusbar collapse`，点之前 `dumpsys window | grep mCurrentFocus` 确认目标 App 在前台。
- **Flutter UI dump**：`uiautomator dump` 的语义标签在 `content-desc`，换行编码为 `&#10;`（如 `已连接，抓包中&#10;运行时长&#10;00:10…`）；dump → pull → grep 取 `bounds` 算 tap 中心点，既能读状态也能定位。
- **断连/崩溃回归断言三件套**：操作前后 `pidof <pkg>` 相同；`logcat -d | grep -acE 'FATAL|fdsan'` 为 0（**必须加 `-a`**，含转义序列的日志不加会被当二进制处理误判 0 计数）；`logcat -s <Tag>:*` 看到状态流转。
- **设备无 sqlite3**：`adb exec-out "run-as <pkg> cat databases/<名>.db" > /tmp/x.db` 导出本机查（别用 run-as 包 `sh -c`，引号嵌套易踩语法错误）。
- **adb shell 网络即在 VPN 内**：VPN 开启时 adb shell（uid 2000 落在 VPN uid 范围）里的 curl 自动走隧道，可免 UI 触发流量；`curl --socks5 127.0.0.1:10808` 可单测本地桥。
- **exported=false 服务起不了**：`am startservice` 报 "Requires permission not exported"——非导出组件只能靠 App UI 触发，步骤交用户。
- **设备无 curl/openssl 时**：用自编译 Go 探针（自定义 resolver 显式拨 223.5.5.5:53；纯 Go resolver 在 Android 读 /etc/resolv.conf 会指 ::1 失败）。

### 6.4 构建/引擎层

| 坑 | 对策 |
|---|---|
| cpp 改了但行为没变 | `libtun2socks.so` 是预编译产物（jniLibs/），`android-build.sh` 不编 C——先 `script/build-tun2socks.sh` 再构建，核对 cpp<.so<APK 时间戳链 |
| 同进程二次启动 VPN 全 TCP RST | 已修（2026-11-28，自带 init handler 重编号 netif.num=0，见 vpn-forwarding-design.md §2）；若复现先查是否用了旧 .so |

## 7. 缺陷处理与提交规程

- 验收不符项先定性：**缺陷**（改代码）/ **设计如此**（对齐文档）/ **平台限制**（登记 known-limitations.md）。限制若要藏用户可见控件，先给"藏 vs 做"二选一。
- 修复闭环：改码 → 构建 → **查 APK 时间戳** → 安装 → force-stop → 原步骤复验 + 相关面回归。
- 提交：**只在用户明确要求时 commit**；push/release 需明确授权。Conventional Commits + 中文描述。
- 单源文件 ≤500 行硬上限；默认不写注释（仅"为什么"不显然时一行）。
- 报告口径：骨架就是骨架，诚实报告剩余范围；零告警验收，区分"本次引入 vs 存量"。

## 8. 禁区

1. 真机物理动作（扫码、授权弹窗、CA 系统确认）交用户；**用户持机时不盲点**（坐标落空曾误触系统相机）。
2. 禁止逆向 Burp 的 jar（监听检测走 OS 层 /proc 反查）。
3. 不删负面测试/诱饵文件过门禁（用 ignore-config 排除）。
4. 不给用户环境做未授权变更（Burp 改绑定、系统设置等先问）。
5. 真机危险操作（关机/断网类）不做；同类设备真实破坏性操作只做一次。

## 9. 参考索引

- [AGENTS.md](../AGENTS.md)：硬规则与构建验证命令
- [architecture.md](architecture.md)：架构与目录规范
- [vpn-forwarding-design.md](vpn-forwarding-design.md)：双端共同规约（通道 API、CONNECT 条款、状态机）
- [build-run.md](build-run.md)：构建运行手册、CA 安装两路线
- [known-limitations.md](known-limitations.md)：已知限制登记（定性先查这里）
- [qr-format-spec.md](qr-format-spec.md)：二维码格式唯一事实源

## 10. 接手开工检查表

- [ ] `adb devices -l` 在线，机型/系统版本已记录（`getprop ro.build.version.release`）
- [ ] Burp 绑定已用 `ss -tlnp` 核实，host 侧经代理 curl 200
- [ ] 构建产物时间戳是本次构建
- [ ] 目标设备 VPN 授权、电池优化白名单已处理（或已引导用户）
- [ ] 上一节 T0–T7 的当前进度已读（避免重复已通过的项）
