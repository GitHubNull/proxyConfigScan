# iPhone 7 越狱测试机环境说明

本文档面向在本仓库工作的 AI 代理与开发者，记录 2026-11-27 在真机上验证过的调试环境，
目标是：拿到本仓库后 **不重装、不摸索**，直接 SSH 连上手机调试 iOS 端 VPN 转发。

> 仓库为公开仓库：本文档**不含** SSH 密码、设备 UDID、私钥内容与设备账号密码。
> 需要凭据时向维护者索取；凭据不得写入仓库、Issue、PR 或日志。

## 1. 设备概况

| 项 | 值 |
|---|---|
| 型号 | iPhone 7（iPhone9,1，A10，arm64） |
| 系统 | iOS 15.8.4（19H390），Darwin 21.6.0 |
| 越狱 | Dopamine 3.0.13，**rootless**（jbroot = `/var/jb`） |
| 越狱特性 | 半受控：**重启后必须在 Dopamine 里点一次 Jailbreak**，否则 SSH 与越狱工具全部不可用 |
| 旁路安装 | TrollStore 2.1.1（可直装未签名 IPA，无过期） |
| SSH | Procursus OpenSSH 9.7，监听 22 与 2222（两个端口都合法，见 §2.3） |
| 局域网 | 192.168.161.245（DHCP 分配，会变；今日观测 PC 为 192.168.161.3） |
| 被测 App | Runner bundle id `com.proxyscan.proxyConfigScan`（appex id 以 CI 产物 Info.plist 为准） |

iPhone 7 是 arm64（非 arm64e），安装越狱包时优先选 `iphoneos-arm64` 架构的 deb。

## 2. SSH 接入（PC 侧，Windows + Git Bash）

### 2.1 已配置免密登录

PC 上已生成专用密钥并写好别名，直接：

```bash
ssh iphone7              # 以 mobile 登录，密钥认证
ssh -t iphone7 'sudo -s' # 提权到 root（需 mobile 的登录密码，交互输入）
```

```text
# C:\Users\ns\.ssh\config
Host iphone7
    HostName 192.168.161.245
    User mobile
    IdentityFile ~/.ssh/id_ed25519_iphone7
    IdentitiesOnly yes
```

- 私钥：`C:\Users\ns\.ssh\id_ed25519_iphone7`（仅本机保存，禁止拷入仓库）
- root 账号**没有密码**，不允许直接 `ssh root@`；一律 `mobile` 登录 + `sudo`
- 手机换了 IP：只改 `HostName`，其余不动

### 2.2 两个 passwd 的坑（key 登录失败的头号原因）

设备上有两份 passwd，sshd 只认越狱那份：

| 文件 | mobile 的 home |
|---|---|
| `/etc/passwd` | `/var/mobile` |
| `/var/jb/etc/passwd`（sshd 实际使用） | `/var/jb/var/mobile` |

`AuthorizedKeysFile .ssh/authorized_keys` 因此解析到 `/var/jb/var/mobile/.ssh/authorized_keys`。
同一把公钥在两处都放了（`/var/jb/var/mobile/.ssh/` 与 `/var/mobile/.ssh/`），
目录 700、文件 600，属主都必须是 `mobile:mobile`——否则 uid 501 读不到，
现象是「密钥登录仍要密码」或 `Permission denied (publickey)`。

排查方法（临时起一个调试用 sshd，不干扰正式实例）：

```bash
ssh -t iphone7 'sudo /var/jb/usr/sbin/sshd -d -p 2225'
# 另开终端：ssh -p 2225 mobile@192.168.161.245
# 日志里出现 "Could not open user 'mobile' authorized keys ...: Permission denied" 即属主/权限问题
```

### 2.3 端口 2222 不是异常

`com.openssh.sshd.plist` 的 LaunchDaemon 里声明了两个 socket：`ssh`(22) 与 `2222`。
用 `lsof` 看到 launchd 占着 2222 属正常，不要「清理」。

### 2.4 Git Bash 路径转换

MSYS 会把以 `/` 开头的参数改写成 Windows 路径（`/var/jb/...` 变成 `C:/Users/ns/.qoder/bin/git/var/jb/...`），
导致远端命令莫名其妙失败。两种规避：

```bash
MSYS_NO_PATHCONV=1 ssh iphone7 'ls /var/jb/Applications'
# 或把多行命令写进远端脚本文件再执行
```

pymobiledevice3 的参数同理（`afc ls /` 之类必须加 `MSYS_NO_PATHCONV=1`）。

### 2.5 密码登录现状

sshd 仍允许密码认证。建议在确认 key 登录稳定后改为仅密钥（改 `/var/jb/etc/ssh/sshd_config`
的 `PasswordAuthentication no` 后 `sudo launchctl kickstart -k system/com.openssh.sshd`，
操作前先保持一个已登录会话做兜底）。

## 3. 设备侧已修复 / 已安装（2026-11-27）

### 3.1 Sileo 安装报错已修复

**症状**：Sileo 安装任何包报「发生了一个未知错误。文件夹
`apt.thebigboss.org_repofiles_cydia_dists_stable_main_binary-iphoneos-arm64_Packages` 不存在。」

**根因**：BigBoss 源的索引长期拉取失败（旧源用 https，证书/协议问题），apt 列表里该源为空。

**已做的修改**（可直接沿用，不必重做）：

- `/var/jb/etc/apt/sources.list.d/default.sources`（deb822 格式）：BigBoss 段改用
  `http://apt.thebigboss.org/repofiles/cydia/`，并加 `Trusted: yes`
- `/var/jb/etc/apt/trusted.gpg.d/bigboss.gpg`（root:wheel 0644）：BigBoss 公钥，
  指纹 `A9C96A37 115894A2 3B894107 694D17D3 8764B4F4`，从 keyserver 取得并本地校验
- 安装 `dhinakg-keyring`（ElleKit 源用）
- 修改前备份：`/var/mobile/Media/apt_backup_20261127_124757/`

**为什么 BigBoss 要 `Trusted: yes`**：BigBoss 的 Release 签名是老的 DSA1024/SHA1，
现代 gpgv 拒收（`untrusted public key algorithm: dsa1024`）。`Trusted: yes` 只加在
BigBoss **单个** source 段上，其余源仍走正常签名校验，不要扩大范围。

验证：

```bash
ssh -t iphone7 'sudo apt-get update; echo rc=$?'   # 期望 rc=0
```

### 3.2 已安装组件

| 组件 | 包名 | bundle id（启动用） | 备注 |
|---|---|---|---|
| Filza | `com.tigisoftware.filza64bit` 5.0.1-6 | `com.tigisoftware.Filza` | 文件管理器 |
| NewTerm 3 | `ws.hbang.newterm3` 3.0~beta1 | `ws.hbang.Terminal` | 机上终端 |
| lsof | — | — | 端口/句柄排查 |
| zip | 3.0-12 | — | `apt-get download` 后解包用 |
| dhinakg-keyring | — | — | ElleKit 源签名 |
| SSL Kill Switch 3 | `moe.misty.sslkillswitch3` 1.5.1+rootless | — | 证书校验 / SSL Pinning 绕过（全局 hook，见 §3.3） |

注意 **包名 ≠ bundle id**：`dpkg -l` 看到的是 Debian 包名，DVT 启动/`pkill --bundle`
要用 Info.plist 里的真实 bundle id（可从 `Info.plist` 的 `CFBundleIdentifier` 确认）。

### 3.3 SSL Kill Switch 3（证书校验绕过，2026-11-27 安装并验证）

用途：装了 Burp CA 仍抓不到包（App 做 SSL Pinning，TLS 校验失败直接断请求）时，
在进程内 hook 掉证书校验。插件来源 `NyaMisty/ssl-kill-switch3` v1.5.1 **rootless** 包
（上游 `nabla-c0d3/ssl-kill-switch3` 仓库已 404，勿再引用；deb 留档在
设备 `/var/mobile/Media/sslk3_rootless.deb`）。

- 安装：`sudo dpkg -i /var/mobile/Media/sslk3_rootless.deb`（依赖 ElleKit 的
  mobilesubstrate 与 preferenceloader，均已满足；装完无需重启桌面）
- 注入目录：`/var/jb/Library/MobileSubstrate/DynamicLibraries/SSLKillSwitch2.dylib`
  （ElleKit 按 plist 过滤器注入；实测 Filza/NewTerm/backupd 等进程均被注入）
- **开关在偏好文件里直读，默认是关闭的**，启用需写入
  `/var/jb/var/mobile/Library/Preferences/com.nablac0d3.SSLKillSwitchSettings.plist`：

  ```xml
  <dict>
      <key>shouldDisableCertificateValidation</key><true/>
      <key>logLevel</key><integer>6</integer>   <!-- 10=Verbose 6=Info 4=Warning 1=Disabled -->
  </dict>
  ```

  注意 `logLevel` 不是 0-3 的顺序值：写成 2 等于全静音（开关仍生效，但无任何日志），
  排查时会误判「插件没加载」。偏好文件属主 `mobile:mobile`、权限 600。
  也可以重启桌面后在 设置 → SSL Kill Switch 3 面板里开关。
- 生效范围：NSURLSession/Security 框架（SecTrustEvaluate 系列）、系统 BoringSSL
  （`libboringssl.dylib` 的 `SSL_set_custom_verify` / `SSL_CTX_set_custom_verify`）、
  Network.framework 的 TLS 校验，以及 AFNetworking/TrustKit/Cordova 等常见库。
- **不覆盖** App 内自带/静态链接的 BoringSSL（典型：Flutter、部分 React Native 应用），
  这类 App 需另行处理（Frida 脚本 hook App 内的 `ssl_crypto_x509_session_verify_cert_chain`，
  或改用支持该场景的专用绕过方案）。
- 已启动的进程不会被补注入：启用/安装后需**重新启动目标 App**（从后台划掉再打开）。
- 排除个别 App（例如开了全局绕过反而异常的应用）：偏好文件加
  `<key>excludedBundleIds</key><string>com.foo.bank,com.bar.app</string>`（逗号分隔）。
- 验证（syslog 应出现 `Preference set to 1` 与 `Hook enabled`）：

  ```bash
  P="D:/dev/tmp_dev/localsend_error/.venv-ios/Scripts/pymobiledevice3.exe"
  ( timeout 14 "$P" syslog live > /tmp/syslog.txt 2>&1 & ); sleep 4
  "$P" developer dvt launch --kill-existing 'ws.hbang.Terminal'
  grep -i "ssl kill switch" /tmp/syslog.txt
  ```

- 卸载/彻底关闭：删除上述偏好文件（或把 `shouldDisableCertificateValidation` 置 false）
  后重启目标 App；卸载包用 `sudo dpkg -r moe.misty.sslkillswitch3`。

> 若目标 App 同时做了越狱检测（启动即闪退/拒绝联网），证书绕过无济于事，
> 需要越狱检测绕过（如 Hestia）并按需给该 App 关掉本插件，两者配合使用。

### 3.4 桌面绿色横条（历史问题，恢复手册）

现象：桌面/界面上出现绿色半透明横条，覆盖在图标上。
根因：无障碍审计模式被打开——`axauditd`（来自 DDI 的 `/Developer/usr/bin/axauditd`）
把 `AuditInspectionModeEnabled` 置 1 并绘制高亮层；进程存活时会反复改回偏好并重绘。

恢复顺序很重要（顺序错会被 cfprefsd 缓存刷回）：

```bash
# 1) 先停审计守护进程，否则它会把开关改回 1
ssh -t iphone7 'sudo pkill axauditd'
# 2) 先杀 cfprefsd，再改文件
ssh -t iphone7 'sudo killall cfprefsd'
# 3) 写入 /var/mobile/Library/Preferences/com.apple.Accessibility.plist：
#    AuditInspectionModeEnabled=false、ApplicationAccessibilityEnabled=false
#    属主 mobile:mobile、权限 600（在 PC 上用 plistlib 改好后经 SSH 推送）
# 4) 重启无障碍 UI 与桌面
ssh -t iphone7 'killall AccessibilityUIServer; killall SpringBoard'
```

备份在设备 `/var/mobile/Media/_acc_backup.plist`。

## 4. USB 工具链（pymobiledevice3）

### 4.1 现成环境

`D:\dev\tmp_dev\localsend_error\.venv-ios`（pymobiledevice3 11.64.0）可用，直接调用：

```bash
P="D:/dev/tmp_dev/localsend_error/.venv-ios/Scripts/pymobiledevice3.exe"
```

**不要**把 venv 建进本仓库——本仓库 `.gitignore` 只忽略 `tmp/.venv/`。若要重建，放到仓库外：

```bash
python -m venv C:/Users/ns/.venvs/ios-tools
C:/Users/ns/.venvs/ios-tools/Scripts/pip install -i https://pypi.org/simple \
  --proxy http://127.0.0.1:7890 pymobiledevice3==11.64.0
```

（境外下载均走本地代理 127.0.0.1:7890，不使用国内镜像。）

### 4.2 常用命令

iOS 15 的 DVT 服务依赖开发者磁盘映像（DDI），**先挂载再用 dvt**：

```bash
"$P" usbmux list                        # 列出 USB 设备（取 UDID，UDID 不入库）
"$P" mounter auto-mount                 # 挂 DDI（iOS<17 必须，dvt 前置）
"$P" developer dvt applist              # 已安装应用清单
"$P" developer dvt proclist             # 进程列表
"$P" developer dvt launch 'com.proxyscan.proxyConfigScan'   # 启动 App，打印 PID
"$P" developer dvt pkill axauditd       # 按进程名杀；--bundle 时传 bundle id
"$P" syslog live                        # 实时系统日志（os_log 也在这里）
"$P" apps list                          # 用户应用列表
"$P" apps install path/to/xxx.ipa       # 安装（需设备侧 AppSync 或 TrollStore 环境）
"$P" apps afc com.proxyscan.proxyConfigScan   # 进 App 容器文件 shell
"$P" afc push <本地> /var/mobile/Media/...    # 仅 Media 可写
"$P" diagnostics restart                # 重启设备服务（慎用）
```

### 4.3 能力边界（决定哪些事只能交用户）

| 想做 | 现实 |
|---|---|
| 点击/滑动屏幕 | iOS 15 无触摸注入（CoreDevice HID 需 iOS 17+），扫码、弹窗、「允许 VPN」必须用户手动 |
| AX perform_press 代点 | 需 task_for_pid-allow entitlement，对 Sileo/SpringBoard/设置页为 no-op |
| debugserver attach App | taskgated 拒绝（E96），无法 LLDB 附加 |
| AFC 读写任意路径 | 仅 `/var/mobile/Media`；App 容器用 `apps afc`；越狱路径走 SSH |
| DVT launch 任意路径 | 只接受**已安装**的 bundle id，设备路径参数会被忽略 |
| 截屏 | USB 截屏可行（DVT screenshot / QuickTime），但同样不能注入触摸 |

所以代理配置扫码、VPN 授权、CA 安装信任这些「物理动作」一律推到该步停下交给用户（AGENTS.md 硬规则）。

## 5. 调试 proxyConfigScan（iOS 端）的路径

1. **构建**：本机无 macOS，iOS 只走 GitHub Actions（`.github/workflows/ios-build.yml`），
   产物为 unsigned IPA（Actions artifact 14 天，或推 `v*` tag 进 Release Assets）。
   PacketTunnel 扩展由 `script/ios-setup-packet-tunnel.rb` 注入，坑位清单见 [build-run.md](build-run.md)。
2. **安装**（越狱机，按推荐度）：
   - TrollStore 直接拖入 IPA（无过期、无需重签，最稳）；
   - 已装 AppSync Unified 时：`"$P" apps install xxx.ipa` 或 `ideviceinstaller -u <UDID> -i xxx.ipa`；
   - 二进制必须是 ldid 2.1.5+ `-Cadhoc` 假签名且带 `networkextension` 与
     `application-groups` entitlements（Runner 与 appex 都要），否则保存 VPN 配置 `permission denied`。
   - 改 bundle 内容后必须 `uicache -p <app路径>`（或 `sudo uicache -a`）重新注册，否则插件注册失效。
3. **启动**：
   ```bash
   "$P" mounter auto-mount
   "$P" developer dvt launch 'com.proxyscan.proxyConfigScan'
   ```
4. **日志**：
   ```bash
   "$P" syslog live    # 另开终端 grep -i "proxyscan\|networkextension\|nesessionmanager"
   ```
   App 容器内自查（SSH 直接读，需 root 或 mobile 可读路径）：
   ```bash
   ssh iphone7 'grep -l "com.proxyscan.proxyConfigScan" \
     /var/mobile/Containers/Data/Application/*/.com.apple.mobile_container_manager.metadata.plist 2>/dev/null'
   ```
   VPN 是否真的拉起，可从 syslog 里 nesessionmanager 的 `Running`/`Stopped` 状态与
   隧道扩展进程是否存在交叉确认。
5. **验证抓包链路**：手机浏览器访问 `http://neverssl.com` → Burp HTTP history 出现条目；
   HTTPS 需按 [build-run.md](build-run.md) 装 Burp CA 并完全信任（iOS 上安装/信任均需用户手点）。

## 6. 故障速查

| 现象 | 原因与对策 |
|---|---|
| SSH 连接超时 / ping 不通 | 设备关机、换网、或重启后未重新越狱（先开 Dopamine 点 Jailbreak）；IP 可能被 DHCP 换了，去路由器确认后改 `~/.ssh/config` |
| `ls /var/jb` 不存在 / Sileo 打不开 | 越狱未激活；重启后须在 Dopamine 里再次点 Jailbreak |
| 密钥登录仍要密码 / `Permission denied (publickey)` | `/var/jb/var/mobile/.ssh` 属主或权限不对（须 `mobile:mobile`，700/600）；用 §2.2 的 `sshd -d -p 2225` 定位 |
| 远端命令参数里的 `/xxx` 被改写成 `C:/...` | Git Bash 路径转换，加 `MSYS_NO_PATHCONV=1` |
| Sileo「未知错误 / 文件夹不存在」 | 先 `sudo apt-get update` 看输出；确认 BigBoss 段是 http + `Trusted: yes`、`bigboss.gpg` 在位 |
| `apt-get update` 报 NO_PUBKEY | 补装 `dhinakg-keyring` 或确认 `bigboss.gpg` 已放进 `trusted.gpg.d` |
| apt 下载极慢（十几 KB/s） | 源限速（Chariz 常见）或设备网络差；耐心等或换网络重试，不必反复取消 |
| 桌面出现绿色半透明横条 | 无障碍审计模式未关，按 §3.3 顺序恢复 |
| 新装 App 不显示 / 图标点了没反应 | `sudo uicache -a` 重建图标缓存 |
| pymobiledevice3 报 DVT/DDI 不可用 | 先 `mounter auto-mount`（iOS<17 必须） |
| `apps install` 报 MissingBundleVersion | CI 产物问题（appex 缺 CFBundleVersion），见 build-run.md 的 iOS CI 坑 |
| 装了 Burp CA 仍 TLS 失败 / App 直接断网 | App 做了 SSL Pinning：确认 §3.3 已启用（syslog 出现 `Hook enabled`）并**重启目标 App**；Flutter/RN 自带 BoringSSL 不在 hook 范围，需 Frida 方案 |
| 保存 VPN 配置 permission denied | 缺 `com.apple.developer.networking.networkextension` entitlement，见 build-run.md 的 ldid 注入说明 |
| 端口 2222 被 launchd 占用 | 正常，sshd plist 声明了 22 与 2222 两个 socket |

## 7. 30 秒自检

```bash
ping -n 2 192.168.161.245
ssh -o BatchMode=yes -o ConnectTimeout=5 iphone7 'uname -a; test -d /var/jb && echo ROOTLESS_OK'
P="D:/dev/tmp_dev/localsend_error/.venv-ios/Scripts/pymobiledevice3.exe"
"$P" usbmux list
"$P" mounter auto-mount >/dev/null 2>&1 && "$P" developer dvt applist | grep -i proxyscan
```

四项全过即可开始调试；任何一项失败按 §6 对照。

## 8. 安全与凭据

- 本仓库自 2026-11-08 起为**公开仓库**：SSH 密码、设备 UDID、私钥、含账号信息的完整 syslog
  一律不得写入仓库、Issue、PR、提交历史或粘贴到外部服务。
- mobile 账号密码曾在私人会话中以明文出现过，已提醒维护者更换；如已更换，直接告知代理，
  新密码同样不落仓库。
- PC 私钥 `~/.ssh/id_ed25519_iphone7` 只在本机保存；向他人交接环境时只交接「如何申请凭据」，不交接密钥文件。
- 192.168.161.245 是 DHCP 地址，不是固定资产；换 IP 只改 `~/.ssh/config`。
- 环境变化（换机、重装系统、换网段、jailbreak 升级）时同步更新本文档，并在 README 文档索引保持链接有效。
- 本设备与本文档所述抓包链路仅限授权测试使用，见 [DISCLAIMER.md](../DISCLAIMER.md)。
