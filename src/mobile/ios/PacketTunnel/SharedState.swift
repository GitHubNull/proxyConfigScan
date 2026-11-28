import Foundation

/// extension 与 container（Runner）经 App Group 共享 VPN 状态/统计。
/// 帧格式与 Android EventChannel 1s 帧对齐（doc/vpn-forwarding-design.md §3/§10）。
///
/// TrollStore/侧载签名下 UserDefaults(suiteName:) 跨进程写不落盘（cfprefsd 拒服务：
/// 实测 group plist mtime 冻结而 appex 持续写，Runner 永远读旧值）。共享区改为
/// 直读直写 App Group 容器内的二进制 plist 文件，绕开 cfprefsd。
enum VpnSharedState {
    /// 侧载签名（AltStore/AltServer）会把 App Group 重写成 team 后缀变体；硬编码原名
    /// 会拿到 nil defaults 双端静默失联。embedded.mobileprovision 的 Entitlements
    /// 与签名 entitlements 一致，是进程实际被授权组的 ground truth。
    static let suiteName: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else {
            return "group.com.proxyscan.proxyconfigscan"
        }
        let xml = String(text[start.lowerBound...end.upperBound])
        guard let plistData = xml.data(using: .isoLatin1),
              let raw = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let plist = raw as? [String: Any],
              let groups = (plist["Entitlements"] as? [String: Any])?["com.apple.security.application-groups"] as? [String],
              let first = groups.first else {
            return "group.com.proxyscan.proxyconfigscan"
        }
        return first
    }()

    static let containerURL: URL? =
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suiteName)

    /// appex → Runner：状态/统计。appex 独占写，Runner 只读。
    private static var stateFileURL: URL? { containerURL?.appendingPathComponent("vpn-state.plist") }
    /// Runner → appex：单向下发指令（pendingUpstream）。Runner 独占写，appex 只读。
    private static var cmdFileURL: URL? { containerURL?.appendingPathComponent("vpn-cmd.plist") }

    /// 诊断串（两端落盘日志用）
    static var diag: String {
        "container=\(containerURL?.path ?? "nil") suite=\(suiteName)"
    }

    private static let ioLock = NSLock()

    private static func loadDict(_ url: URL?) -> [String: Any] {
        guard let url, let data = try? Data(contentsOf: url),
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = raw as? [String: Any] else { return [:] }
        return dict
    }

    @discardableResult
    private static func saveDict(_ dict: [String: Any], to url: URL?) -> Bool {
        guard let url,
              let data = try? PropertyListSerialization.data(
                  fromPropertyList: dict, format: .binary, options: 0) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Runner → appex

    static func setPendingUpstream(_ upstream: String) {
        ioLock.lock(); defer { ioLock.unlock() }
        var d = loadDict(cmdFileURL)
        d["pendingUpstream"] = upstream
        saveDict(d, to: cmdFileURL)
    }

    static func pendingUpstream() -> String? {
        ioLock.lock(); defer { ioLock.unlock() }
        return loadDict(cmdFileURL)["pendingUpstream"] as? String
    }

    // MARK: - 状态写入（extension 侧；读-改-写合并两类键）

    static func writeState(_ state: String, upstream: String?, errorCode: String? = nil, errorMessage: String? = nil) {
        ioLock.lock(); defer { ioLock.unlock() }
        var d = loadDict(stateFileURL)
        d["state"] = state
        d["upstream"] = upstream
        d["errorCode"] = errorCode
        d["errorMessage"] = errorMessage
        d["updatedAt"] = Date().timeIntervalSince1970
        saveDict(d, to: stateFileURL)
    }

    static func writeStats(tx: Int64, rx: Int64, active: Int, dns: Int64, udpDropped: Int64) {
        ioLock.lock(); defer { ioLock.unlock() }
        var d = loadDict(stateFileURL)
        d["txBytes"] = tx
        d["rxBytes"] = rx
        d["activeConnections"] = active
        d["dnsQueries"] = dns
        d["udpDropped"] = udpDropped
        d["updatedAt"] = Date().timeIntervalSince1970
        saveDict(d, to: stateFileURL)
    }

    // MARK: - 读取（Runner 侧轮询）

    struct Snapshot {
        var state: String
        var upstream: String?
        var errorCode: String?
        var errorMessage: String?
        var txBytes: Int64
        var rxBytes: Int64
        var activeConnections: Int
        var dnsQueries: Int64
        var udpDropped: Int64
        var updatedAt: TimeInterval
    }

    static func snapshot() -> Snapshot {
        ioLock.lock(); defer { ioLock.unlock() }
        let d = loadDict(stateFileURL)
        return Snapshot(
            state: d["state"] as? String ?? "idle",
            upstream: d["upstream"] as? String,
            errorCode: d["errorCode"] as? String,
            errorMessage: d["errorMessage"] as? String,
            txBytes: (d["txBytes"] as? NSNumber)?.int64Value ?? 0,
            rxBytes: (d["rxBytes"] as? NSNumber)?.int64Value ?? 0,
            activeConnections: (d["activeConnections"] as? NSNumber)?.intValue ?? 0,
            dnsQueries: (d["dnsQueries"] as? NSNumber)?.int64Value ?? 0,
            udpDropped: (d["udpDropped"] as? NSNumber)?.int64Value ?? 0,
            updatedAt: (d["updatedAt"] as? NSNumber)?.doubleValue ?? 0
        )
    }

    /// 共享区落盘自检：写→读回→返回诊断串。本文件被 Runner/PacketTunnel 双 target
    /// 编译，返回值由调用方记录。
    static func selfTest() -> String {
        ioLock.lock(); defer { ioLock.unlock() }
        guard stateFileURL != nil else { return "stateURL=nil \(diag)" }
        var d = loadDict(stateFileURL)
        d["selftest"] = "ping"
        let ok = saveDict(d, to: stateFileURL)
        let back = loadDict(stateFileURL)["selftest"] as? String ?? "nil"
        return "write=\(ok) readback=\(back) \(diag)"
    }
}
