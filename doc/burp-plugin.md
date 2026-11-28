# Burp 插件模块说明

## 功能现状

Burp 加载后在标签栏新增 **ProxyScan QR** 页签，**零配置**出码：

1. 打开页签即**进程反查** Burp 实际监听的 TCP 端口（主路径，见下节），填入下拉框；
2. 选中监听器立即出码：绑定 `0.0.0.0`/空（全部接口）自动替换为本机探测的局域网 IPv4；
3. **回环绑定（`127.` 全段 / `::1` / `localhost`，判定见 `ProxyListenerDetector.isLoopbackAddress`）
   不出码**：二维码区切换为操作指引面板——说明该监听器仅本机可达、手机扫码后无法抓包，
   给出 Burp 改绑步骤（Settings → Proxy → Proxy settings → 编辑 listener →
   Bind to address 选 Specific address → 填本机局域网 IP），并只读展示探测到的
   局域网 IP 与「复制 IP」按钮；保存后点「重新读取」即出码。
   手填路径不拦截出码，但手填回环地址同样置警告结论句；
4. 「重新读取」可刷新；手填地址/端口兜底。

- `ProxyQrExtension`：扩展入口，注册标签页。
- `BurpProcessScanner`：进程反查（主路径）。
- `ProxyListenerDetector`：官方配置导出 API 读取（兜底路径）。
- `ProxyQrTab`：Swing UI（监听器下拉 + 二维码/回环指引双卡 CardLayout + 手填兜底）。
- `Ui`：质感组件集（圆角卡片/按钮/输入框 + 极简纵向布局），配色跟随 Burp（FlatLaf）主题，
  品牌橙 `#FF6633` 主按钮；`Preview`（test 源）为 FlatLaf 暗色独立预览窗/离屏截图走查工具，
  用法：`Preview show` 留窗交互，`Preview qr|guide` 出图到 `tmp/ui-preview-*.png`。
- `qr/QrCodeGenerator`：zxing core 编码（纠错 M、白边 2 module），PNG 用 JDK ImageIO 输出。

## 监听器获取：进程反查为主，配置导出兜底

历史结论（全部实测/全包核实）：

1. montoya-api 2026.7 无监听器枚举接口（`api.proxy()` 仅 history/handler）；
2. `exportUserOptionsAsJson` 在本机 Burp（Community 2026）实测拿不到监听器——
   Burp 2023.9+ 代理监听器移到 project options，且磁盘 `~/.BurpSuite/UserConfig*.json`
   不含监听器段（运行期不落盘）；
3. **主路径（用户提出）**：扫系统实际监听端口 → 反查所属进程 → 得到真实绑定地址端口。
   pid 来源分两层：插件所在 JVM 自身 pid（`ProcessHandle.current()`，主——扩展加载在 Burp
   进程内，监听 socket 必属该进程），再加命令行或镜像路径含 `burpsuite` 的进程（辅，覆盖
   安装版 `BurpSuite*.exe` 与同机多实例）。
   **Windows 必需当前 pid 方案**：JDK 17/21 在 Windows 上 `ProcessHandle.Info.commandLine()`
   恒为空，且 `java -jar burpsuite_*.jar` 启动时 `command()` 只是 `java.exe` 路径，
   仅按命令行特征匹配会找不到 Burp（v0.2.0 实测缺陷）。
   Linux 走 `/proc/net/tcp{,6}`（LISTEN 态）+ `/proc/<pid>/fd` socket inode 精确归属
   （同用户无需 root）；其他平台回退 `netstat -ano` 按 pid 过滤，解析兼容 Windows 的
   IPv6 方括号形态（`[::]` → 全部接口、`[::1]` → 回环）。
4. 兜底路径仍是配置导出 API（project→user、按路径→全量四组合，两种 JSON 形态容错）。

## 依赖与构建

| 依赖 | 版本 | scope | 说明 |
|---|---|---|---|
| `net.portswigger.burp.extensions:montoya-api` | 2026.7 | provided | Burp 官方扩展 API，Burp 运行时自带 |
| `com.google.zxing:core` | 3.5.3 | compile | 二维码编码，shade 随包打进 jar |
| `com.google.code.gson:gson` | 2.11.0 | compile | 解析 Burp 配置导出 JSON，shade 打进 jar |
| `org.junit.jupiter:junit-jupiter` | 5.10.2 | test | 单测 |

- 编译级别 Java 17（Montoya 要求）。构建统一走 `script/burp-plugin-build.sh`（无参默认 `package`，显式 `JAVA_HOME=21`）。
- maven-shade-plugin 绑定 package 产出 fat-jar（Burp 单 jar 加载）；surefire 3.2.5 跑 JUnit5。
- 产物：`target/burp-proxy-qr-plugin-<version>.jar`（含 zxing + gson，约 900KB）。
- aliyun 镜像已由 `~/.m2/settings.xml` 全局接管，pom 不写 mirror 段。

## 测试

`QrCodeGeneratorTest` 4 项：PNG 魔数/结构、生成→zxing 解码回读 roundtrip、空 URI 拒绝、尺寸越界拒绝。
`BurpProcessScannerTest` 8 项：/proc 十六进制解码与 inode 归属、netstat 行过滤、IPv6 方括号归一化、
候选 pid 必含宿主进程、开真实 `ServerSocket` 的端到端反查（Windows netstat / Linux proc 双路径）。
`ProxyListenerDetectorTest` 6 项：导出 JSON 两种形态解析与回环判定。

## Burp 侧加载

Burp Suite → Extensions → Install → 选择 `burp-proxy-qr-plugin-<version>.jar`。
加载成功输出区显示「ProxyScan QR 插件已加载」。

## 迭代规划

1. montoya-api 若后续版本开放监听器枚举，改为自动填充全部 listener 下拉选择（含 `0.0.0.0` 替换为局域网 IP）。
2. 二维码下方加一键复制 URI；支持同时展示多个 listener 的二维码。
