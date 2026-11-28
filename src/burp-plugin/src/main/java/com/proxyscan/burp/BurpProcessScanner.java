package com.proxyscan.burp;

import burp.api.montoya.logging.Logging;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.concurrent.TimeUnit;
import java.util.stream.Stream;

/**
 * 进程反查：从系统实际监听的 TCP 端口反推出 Burp 的代理监听器。
 *
 * <p>思路（用户提出）：扫描系统监听端口 → 反查所属进程 → 得到真实绑定地址与端口。
 * 反映的是"实际在监听什么"，比读配置更可靠。
 *
 * <p>Burp pid 以插件所在 JVM 自身为准：扩展加载在 Burp 进程内，监听 socket 就属于该进程。
 * Windows JDK（17/21 实测）的 {@link ProcessHandle.Info#commandLine()} 恒为空，
 * 只按命令行特征匹配会在 Windows 上找不到 Burp；特征匹配仅用于补充其他 Burp 实例。
 *
 * <p>平台路径：Linux 走 /proc（socket inode 精确归属，无需 root，同用户即可）；
 * 其他平台回退 {@code netstat -ano} 按 pid 过滤。
 */
public class BurpProcessScanner {

    private static final String BURP_PROCESS_MARKER = "burpsuite";
    private static final long NETSTAT_TIMEOUT_SECONDS = 15;

    private final Logging logging;

    public BurpProcessScanner(Logging logging) {
        this.logging = logging;
    }

    /** 反查 Burp 进程实际监听的 TCP 端口；查不到返回空表。 */
    public List<ProxyListenerDetector.Listener> scan() {
        List<Long> burpPids = findBurpPids();
        List<ProxyListenerDetector.Listener> listeners = System.getProperty("os.name", "")
                .toLowerCase(Locale.ROOT).contains("linux")
                ? scanViaProc(burpPids)
                : scanViaNetstat(burpPids);
        if (listeners.isEmpty()) {
            logging.logToError("ProxyScan QR 进程反查未发现监听端口（pid=" + burpPids + "）");
        }
        return listeners;
    }

    /**
     * 候选 Burp pid：当前进程（插件宿主，必选）＋ 命令行或镜像路径含 burpsuite 的进程。
     * 后者覆盖安装版 BurpSuite*.exe 与同机多实例；Windows 上 commandLine 为空，靠 command 兜底。
     */
    static List<Long> findBurpPids() {
        Set<Long> pids = new LinkedHashSet<>();
        pids.add(ProcessHandle.current().pid());
        ProcessHandle.allProcesses().forEach(ph -> {
            ProcessHandle.Info info = ph.info();
            String cmdLine = info.commandLine().orElse("");
            String command = info.command().orElse("");
            if (cmdLine.toLowerCase(Locale.ROOT).contains(BURP_PROCESS_MARKER)
                    || command.toLowerCase(Locale.ROOT).contains(BURP_PROCESS_MARKER)) {
                pids.add(ph.pid());
            }
        });
        return List.copyOf(pids);
    }

    /** Linux：/proc/net/tcp{,6} 全部监听 socket 的 inode → 地址端口表。 */
    static Map<String, ProxyListenerDetector.Listener> parseProcNetTcp(String content, boolean ipv6) {
        Map<String, ProxyListenerDetector.Listener> inodes = new LinkedHashMap<>();
        String[] lines = content.split("\n");
        for (int i = 1; i < lines.length; i++) { // 首行是表头
            String[] cols = lines[i].trim().split("\\s+");
            if (cols.length < 10) continue;
            String[] local = cols[1].split(":");
            if (cols[3].equals("0A")) { // 0A = LISTEN
                inodes.put(cols[9], new ProxyListenerDetector.Listener(
                        decodeIp(local[0], ipv6), Integer.parseInt(local[1], 16)));
            }
        }
        return inodes;
    }

    /** /proc/net/tcp 的地址是十六进制小端：0100007F → 127.0.0.1。 */
    static String decodeIp(String hex, boolean ipv6) {
        if (!ipv6) {
            long v = Long.parseLong(hex, 16);
            return ((v >> 0) & 0xff) + "." + ((v >> 8) & 0xff) + "." + ((v >> 16) & 0xff) + "." + ((v >> 24) & 0xff);
        }
        // IPv6：32 个十六进制字符，4 字节一组小端；仅处理全 0 前导（::/::1/映射 v4）的常见形态
        String compact = hex.replaceFirst("^0+", "");
        if (compact.isEmpty() || hex.chars().allMatch(c -> c == '0')) return "::";
        if (hex.startsWith("00000000000000000000000001000000")) return "::1";
        // v4 映射：...FFFF:0101A8C0 形态（如 ::ffff:192.168.x.x，后 4 字节小端）
        if (hex.toUpperCase(Locale.ROOT).startsWith("0000000000000000FFFF0000")) {
            return decodeIp(hex.substring(24), false);
        }
        return ipv6 ? "::" : "0.0.0.0"; // 复杂 IPv6 形态不在二维码场景出现，保守回退
    }

    private List<ProxyListenerDetector.Listener> scanViaProc(List<Long> burpPids) {
        try {
            Map<String, ProxyListenerDetector.Listener> all = new LinkedHashMap<>();
            all.putAll(parseProcNetTcp(Files.readString(Path.of("/proc/net/tcp")), false));
            all.putAll(parseProcNetTcp(Files.readString(Path.of("/proc/net/tcp6")), true));

            Map<ProxyListenerDetector.Listener, Boolean> found = new LinkedHashMap<>();
            for (long pid : burpPids) {
                Path fdDir = Path.of("/proc", String.valueOf(pid), "fd");
                try (Stream<Path> fds = Files.list(fdDir)) {
                    for (Path fd : fds.toList()) {
                        Optional<String> target = Optional.ofNullable(Files.readSymbolicLink(fd)).map(Path::toString);
                        if (target.isPresent() && target.get().startsWith("socket:[")) {
                            String inode = target.get().substring("socket:[".length(), target.get().length() - 1);
                            ProxyListenerDetector.Listener l = all.get(inode);
                            if (l != null) found.put(l, true);
                        }
                    }
                } catch (IOException e) {
                    logging.logToError("ProxyScan QR 读取 /proc/" + pid + "/fd 失败：" + e.getMessage());
                }
            }
            return List.copyOf(found.keySet());
        } catch (IOException e) {
            logging.logToError("ProxyScan QR 读取 /proc/net/tcp 失败：" + e.getMessage());
            return List.of();
        }
    }

    /** 非 Linux：netstat -ano 输出按 Burp pid 过滤。供单测直调的逐行解析见 [parseNetstatLine]。 */
    private List<ProxyListenerDetector.Listener> scanViaNetstat(List<Long> burpPids) {
        try {
            Process p = new ProcessBuilder(netstatCommand(), "-ano").redirectErrorStream(true).start();
            String out;
            try (InputStream in = p.getInputStream()) {
                // 先排空管道再 waitFor：Windows netstat 输出远超管道缓冲，反过来会互相等死
                out = new String(in.readAllBytes(), StandardCharsets.ISO_8859_1);
            }
            if (!p.waitFor(NETSTAT_TIMEOUT_SECONDS, TimeUnit.SECONDS)) {
                p.destroyForcibly();
                logging.logToError("ProxyScan QR netstat 执行超时（" + NETSTAT_TIMEOUT_SECONDS + "s）");
                return List.of();
            }
            List<ProxyListenerDetector.Listener> result = new ArrayList<>();
            for (String line : out.split("\n")) {
                ProxyListenerDetector.Listener l = parseNetstatLine(line, burpPids);
                if (l != null && !result.contains(l)) result.add(l);
            }
            return result;
        } catch (IOException e) {
            logging.logToError("ProxyScan QR netstat 反查失败：" + e.getMessage());
            return List.of();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            logging.logToError("ProxyScan QR netstat 反查被中断：" + e.getMessage());
            return List.of();
        }
    }

    /** Windows 用 System32 绝对路径（PATH 缺 System32 时仍可执行），其余平台直接 netstat。 */
    private static String netstatCommand() {
        if (System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("win")) {
            String sysRoot = System.getenv("SystemRoot");
            if (sysRoot != null && !sysRoot.isBlank()) {
                Path exe = Path.of(sysRoot, "System32", "netstat.exe");
                if (Files.isRegularFile(exe)) return exe.toString();
            }
        }
        return "netstat";
    }

    /**
     * 解析 {@code netstat -ano} 一行：TCP 监听行且 pid 属于 Burp 才返回。
     * 形如 {@code TCP    0.0.0.0:8080    0.0.0.0:0    LISTENING    7680}
     * 或 {@code TCP    [::]:8080       [::]:0       LISTENING    7680}。
     */
    static ProxyListenerDetector.Listener parseNetstatLine(String line, List<Long> burpPids) {
        String[] cols = line.trim().split("\\s+");
        if (cols.length < 5 || !cols[0].equalsIgnoreCase("TCP")) return null;
        if (!cols[3].equalsIgnoreCase("LISTENING") && !cols[3].equalsIgnoreCase("LISTEN")) return null;
        long pid;
        try {
            pid = Long.parseLong(cols[cols.length - 1]);
        } catch (NumberFormatException e) {
            return null;
        }
        if (!burpPids.contains(pid)) return null;
        String local = cols[1];
        int idx = local.lastIndexOf(':');
        if (idx <= 0) return null;
        int port;
        try {
            port = Integer.parseInt(local.substring(idx + 1));
        } catch (NumberFormatException e) {
            return null;
        }
        return new ProxyListenerDetector.Listener(stripBrackets(local.substring(0, idx)), port);
    }

    /** Windows netstat 的 IPv6 本地地址带方括号（[::]、[::1]），归一化后再做接口/回环判定。 */
    static String stripBrackets(String address) {
        if (address.length() > 1 && address.charAt(0) == '[' && address.charAt(address.length() - 1) == ']') {
            return address.substring(1, address.length() - 1);
        }
        return address;
    }
}
