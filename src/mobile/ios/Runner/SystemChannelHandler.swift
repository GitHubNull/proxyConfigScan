import Flutter
import Network
import Security
import UIKit

/// MethodChannel `proxy_scan/system`（与 Android SystemChannelHandler 同 API 面）。
/// iOS 不允许 App 安装/枚举用户信任证书：installCa 起一次性 127.0.0.1 HTTP 服务，
/// 拉起 Safari 下载 .cer 触发系统描述文件流程，安装与完全信任由用户在设置中完成。
final class SystemChannelHandler: NSObject {
    static let methodChannel = "proxy_scan/system"
    private static let fileName = "BurpSuite-CA.cer"
    private static let minCertBytes = 64
    private static let maxCertBytes = 64 * 1024

    private var channel: FlutterMethodChannel?
    private var certServer: CertDownloadServer?

    func register(with messenger: FlutterBinaryMessenger) {
        let methods = FlutterMethodChannel(name: Self.methodChannel, binaryMessenger: messenger)
        methods.setMethodCallHandler { [weak self] call, result in
            guard let self else { return }
            switch call.method {
            case "caStatus":
                // iOS 无法枚举用户信任库，installed 恒为 null（UI 降级为“无法自动检测”）
                result(["supported": true,
                        "installed": NSNull(),
                        "subject": NSNull(),
                        "fingerprintSha256": NSNull()] as [String: Any])
            case "installCa": self.installCa(call: call, result: result)
            case "openAppSettings":
                self.openSettings(urlString: UIApplication.openSettingsURLString, result: result)
            case "openSecuritySettings": result(["ok": false])
            default: result(FlutterMethodNotImplemented)
            }
        }
        channel = methods
    }

    private func installCa(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let typed = args["bytes"] as? FlutterStandardTypedData else {
            result(FlutterError(code: "CA_INVALID_CERT", message: "证书内容为空或体积异常", details: nil))
            return
        }
        let data = typed.data
        guard data.count >= Self.minCertBytes, data.count <= Self.maxCertBytes,
              SecCertificateCreateWithData(nil, data as CFData) != nil else {
            result(FlutterError(code: "CA_INVALID_CERT", message: "证书解析失败", details: nil))
            return
        }
        certServer?.cancel()
        let server = CertDownloadServer(data: data)
        certServer = server
        server.start { url in
            guard let url else {
                result(FlutterError(code: "CA_INTERNAL", message: "无法启动本地证书服务", details: nil))
                return
            }
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { ok in
                    if ok {
                        result(["state": "launched"])
                    } else {
                        server.cancel()
                        result(FlutterError(code: "CA_INTERNAL", message: "无法打开浏览器下载证书", details: nil))
                    }
                }
            }
        }
    }

    private func openSettings(urlString: String, result: @escaping FlutterResult) {
        guard let url = URL(string: urlString), UIApplication.shared.canOpenURL(url) else {
            result(["ok": false])
            return
        }
        UIApplication.shared.open(url, options: [:]) { ok in result(["ok": ok]) }
    }
}

/// 一次性 loopback HTTP 服务：把 CA 证书以 x509 MIME 喂给 Safari 后即关闭。
/// 打开 Safari 后 App 退到后台，靠 background task 换取完成本次响应的时间。
private final class CertDownloadServer {
    private static let serveTimeout: TimeInterval = 60

    private let data: Data
    private var listener: NWListener?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var timeoutWork: DispatchWorkItem?

    init(data: Data) {
        self.data = data
    }

    func start(onReady: @escaping (URL?) -> Void) {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let listener = try? NWListener(using: params, on: .any) else {
            onReady(nil)
            return
        }
        self.listener = listener
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ca-cert-download") { [weak self] in
            self?.finish()
        }
        var readySignalled = false
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, !readySignalled else { return }
            switch state {
            case .ready:
                guard let port = listener?.port else {
                    readySignalled = true
                    onReady(nil)
                    return
                }
                readySignalled = true
                let url = URL(string: "http://127.0.0.1:\(port.rawValue)/\(SystemChannelHandler.fileName)")
                onReady(url)
            case .failed:
                readySignalled = true
                self.finish()
                onReady(nil)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.respond(on: connection)
        }
        listener.start(queue: .main)
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.serveTimeout, execute: work)
    }

    func cancel() {
        finish()
    }

    private func respond(on connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, _, _ in
            guard let self else { return }
            var response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/x-x509-ca-cert\r\nContent-Length: \(self.data.count)\r\nConnection: close\r\n\r\n".utf8)
            response.append(self.data)
            connection.send(content: response, completion: .contentProcessed { [weak self] _ in
                self?.finish()
            })
        }
    }

    private func finish() {
        timeoutWork?.cancel()
        timeoutWork = nil
        listener?.cancel()
        listener = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
}
