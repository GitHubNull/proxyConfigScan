import Foundation

/// 探针落盘：os_log 在越狱 fakesign 环境偶发丢失，关键事件双保险写 tmp 文件（可 SSH 直读）
enum ProbeLog {
    static var filePath: String { NSTemporaryDirectory() + "proxyscan-probe.log" }
    private static let lock = NSLock()

    static func log(_ msg: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "[\(Date())] \(msg)\n"
        let path = filePath
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            h.closeFile()
        } else {
            try? Data(line.utf8).write(to: URL(fileURLWithPath: path))
        }
    }
}
