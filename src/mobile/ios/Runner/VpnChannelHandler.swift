import Flutter
import NetworkExtension
import UIKit

/// Method/EventChannel 桥（iOS 侧，与 Android VpnChannelHandler 同 API 面，
/// doc/vpn-forwarding-design.md §3）。启停经 NEVPNManager + PacketTunnel extension。
///
/// 运行态事实源是 `connection.status`（系统层）；App Group 共享区只承载扩展侧
/// 细节（stats/error/upstream）。侧载/TrollStore 签名环境下共享区写入可能静默
/// 失效（曾实测 plist 永不落盘），若拿它当状态源，UI 会恒显「未连接」且没有
/// 停止按钮——开启后无法关闭。
final class VpnChannelHandler: NSObject {
    static let methodChannel = "proxy_scan/vpn"
    static let eventChannel = "proxy_scan/vpn_events"
    /// 侧载签名会把主包 ID 重写为 team 后缀变体，扩展 ID 随之变化（实测 AltSign 产物
    /// 为 <main>.<TEAMID>.PacketTunnel）；以主包 ID 推导，Xcode 直装与侧载均一致。
    static let extensionBundleId: String = {
        if let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
            return "\(bid).PacketTunnel"
        }
        return "com.proxyscan.proxyConfigScan.PacketTunnel"
    }()

    private var eventSink: FlutterEventSink?
    private var pollTimer: Timer?
    private var lastPushedState = ""
    private var lastPushedError: String?
    private var manager: NETunnelProviderManager?
    private var tick = 0
    /// 共享区 error 落盘后无法清除（TrollStore 下跨进程写不可靠），清除只在 Runner 侧生效
    private var clearedError = false

    func register(with messenger: FlutterBinaryMessenger) {
        let methods = FlutterMethodChannel(name: Self.methodChannel, binaryMessenger: messenger)
        methods.setMethodCallHandler { [weak self] call, result in
            guard let self else { return }
            switch call.method {
            case "start": self.start(call: call, result: result)
            case "stop": self.stop(result: result)
            case "status": self.status(result: result)
            case "prepare": result(["granted": true]) // iOS 首次启动由系统弹授权，无 prepare 概念
            case "isBatteryExempted": result(["exempted": true]) // iOS 无电池优化白名单概念
            case "requestBatteryExemption": result(["ok": true]) // no-op
            case "clearError": self.clearError(result: result)
            default: result(FlutterMethodNotImplemented)
            }
        }

        let events = FlutterEventChannel(name: Self.eventChannel, binaryMessenger: messenger)
        events.setStreamHandler(self)
        refreshManager()
    }

    // MARK: - 诊断落盘（Runner 沙箱 tmp/runner-vpn.log，SSH 可直接读）

    private static let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("runner-vpn.log")

    private func runnerLog(_ msg: String) {
        let line = "[\(Date())] \(msg)\n"
        if let h = try? FileHandle(forWritingTo: Self.logURL) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8) ?? Data())
            try? h.close()
        } else {
            try? line.write(to: Self.logURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - 状态源

    private func refreshManager(_ done: (() -> Void)? = nil) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            guard let self else { return }
            self.manager = managers?.first
            self.runnerLog("loadManagers count=\(managers?.count ?? -1) err=\(error?.localizedDescription ?? "nil") status=\(self.connectionStatusName())")
            done?()
        }
    }

    private func connectionStatusName() -> String {
        switch manager?.connection.status {
        case .connected: return "connected"
        case .connecting: return "connecting"
        case .reasserting: return "reasserting"
        case .disconnecting: return "disconnecting"
        case .disconnected: return "disconnected"
        case .invalid: return "invalid"
        default: return "none"
        }
    }

    /// 生命周期 = NEVPNStatus 映射；error 仅在隧道仍连接（扩展引擎失败但没断开）时透传
    private func lifecycle(_ snap: VpnSharedState.Snapshot) -> String {
        if clearedError, snap.state == "error" { return "idle" }
        switch manager?.connection.status {
        case .connected:
            return snap.state == "error" ? "error" : "running"
        case .connecting, .reasserting:
            return "preparing"
        case .disconnecting:
            return "stopping"
        case .disconnected, .invalid, .none:
            // 共享区残留的 error/旧状态在系统已断开时不代表现状
            return "idle"
        default:
            return snap.state
        }
    }

    private func currentUpstream(_ snap: VpnSharedState.Snapshot) -> String? {
        snap.upstream ?? (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.serverAddress
    }

    /// 显式 [String: Any] 构造，避免 Optional ?? NSNull() 在字典字面量里的推断歧义
    private func statePayload(_ snap: VpnSharedState.Snapshot) -> [String: Any] {
        var m: [String: Any] = ["state": lifecycle(snap)]
        m["upstream"] = currentUpstream(snap) ?? NSNull()
        return m
    }

    // MARK: - start/stop

    private func start(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let host = args["host"] as? String, let port = args["port"] as? Int else {
            result(FlutterError(code: "INTERNAL", message: "参数缺失 host/port", details: nil))
            return
        }
        let upstream = "\(host):\(port)"
        clearedError = false
        VpnSharedState.setPendingUpstream(upstream)
        runnerLog("start 请求 upstream=\(upstream) shared=\(VpnSharedState.diag)")

        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            guard let self else { return }
            if let error {
                self.runnerLog("start 读取配置失败 \(error.localizedDescription)")
                result(FlutterError(code: "INTERNAL", message: "读取 VPN 配置失败：\(error.localizedDescription)", details: nil))
                return
            }
            let manager = managers?.first ?? NETunnelProviderManager()
            self.manager = manager
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.extensionBundleId
            proto.serverAddress = upstream
            manager.protocolConfiguration = proto
            manager.isEnabled = true
            manager.localizedDescription = "ProxyScan 代理转发"
            manager.saveToPreferences { error in
                if let error {
                    self.runnerLog("start 保存配置失败 \(error.localizedDescription)")
                    result(FlutterError(code: "INTERNAL", message: "保存 VPN 配置失败：\(error.localizedDescription)", details: nil))
                    return
                }
                do {
                    try manager.connection.startVPNTunnel(options: ["upstream": upstream as NSObject])
                    self.runnerLog("startVPNTunnel 已调用 status=\(self.connectionStatusName())")
                } catch {
                    self.runnerLog("startVPNTunnel 异常 \(error.localizedDescription)")
                    result(FlutterError(code: "INTERNAL", message: "启动隧道失败：\(error.localizedDescription)", details: nil))
                    return
                }
                self.waitSettled(start: true) { snap in
                    let state = self.lifecycle(snap)
                    self.runnerLog("start settled status=\(self.connectionStatusName()) shared=\(snap.state) → \(state)")
                    if state == "error" {
                        result(FlutterError(code: snap.errorCode ?? "INTERNAL",
                                            message: snap.errorMessage ?? "未知错误", details: nil))
                    } else {
                        result(self.statePayload(snap))
                    }
                }
            }
        }
    }

    private func stop(result: @escaping FlutterResult) {
        runnerLog("stop 请求 status=\(connectionStatusName())")
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            guard let self else { return }
            guard let manager = managers?.first else {
                self.runnerLog("stop 无配置，直接 idle")
                result(["state": "idle"] as [String: Any])
                return
            }
            self.manager = manager
            manager.connection.stopVPNTunnel()
            self.runnerLog("stopVPNTunnel 已调用")
            self.waitSettled(start: false) { snap in
                let state = self.lifecycle(snap)
                self.runnerLog("stop settled status=\(self.connectionStatusName()) → \(state)")
                result(self.statePayload(snap))
            }
        }
    }

    private func status(result: @escaping FlutterResult) {
        let snap = VpnSharedState.snapshot()
        var m = statePayload(snap)
        m["error"] = snap.errorCode ?? NSNull()
        result(m)
    }

    private func clearError(result: @escaping FlutterResult) {
        // 共享区在 TrollStore 下写不落盘，清除只在 Runner 侧生效（lifecycle 尊重该标记）
        clearedError = true
        result(nil)
    }

    /// 轮询系统连接状态直到落定（10s 上限）
    private func waitSettled(start: Bool, _ done: @escaping (VpnSharedState.Snapshot) -> Void) {
        var attempts = 0
        func poll() {
            let snap = VpnSharedState.snapshot()
            let status = manager?.connection.status
            let settled: Bool
            if start {
                settled = status == .connected || snap.state == "error" || attempts >= 40
            } else {
                settled = status == .disconnected || status == .invalid || attempts >= 40
            }
            if settled {
                done(snap)
                return
            }
            attempts += 1
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { poll() }
        }
        poll()
    }

    // MARK: - EventChannel：1s 轮询推帧（与 Android 1s 帧同形状）

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, let sink = self.eventSink else { return }
            self.tick += 1
            if self.tick % 5 == 0 { self.refreshManager() }
            let snap = VpnSharedState.snapshot()
            if self.tick % 10 == 0 {
                let age = Int(Date().timeIntervalSince1970 - snap.updatedAt)
                self.runnerLog("stats age=\(age)s tx=\(snap.txBytes) rx=\(snap.rxBytes) active=\(snap.activeConnections) dns=\(snap.dnsQueries) dropped=\(snap.udpDropped) shared=\(snap.state)")
            }
            let state = self.lifecycle(snap)

            if state != self.lastPushedState {
                self.lastPushedState = state
                var frame: [String: Any] = ["type": "state", "state": state]
                frame["upstream"] = self.currentUpstream(snap) ?? NSNull()
                sink(frame)
            }
            sink(["type": "stats",
                  "txBytes": snap.txBytes, "rxBytes": snap.rxBytes,
                  "activeConnections": snap.activeConnections,
                  "dnsQueries": snap.dnsQueries, "udpDropped": snap.udpDropped] as [String: Any])
            if state == "error", let code = snap.errorCode, code != self.lastPushedError {
                self.lastPushedError = code
                sink(["type": "error", "code": code, "message": snap.errorMessage ?? "未知错误"] as [String: Any])
            }
            if state != "error" { self.lastPushedError = nil }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}

extension VpnChannelHandler: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        startPolling()
        refreshManager()
        // 补发当前状态，对齐 Android attachSink 立即推帧
        var frame = statePayload(VpnSharedState.snapshot())
        frame["type"] = "state"
        events(frame)
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        stopPolling()
        return nil
    }
}
