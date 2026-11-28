import Foundation

/// 探针落盘：os_log 在越狱 fakesign 环境偶发丢失，关键事件双保险写 tmp 文件（可 SSH 直读）。
/// 常开句柄：包级日志频率高，open/seek/close 每行会拖慢泵线程并自造背压。
enum ProbeLog {
    static var filePath: String { NSTemporaryDirectory() + "proxyscan-probe.log" }
    private static let lock = NSLock()
    private static let handle: FileHandle? = {
        let path = ProbeLog.filePath
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let h = FileHandle(forWritingAtPath: path)
        h?.seekToEndOfFile()
        return h
    }()

    static func log(_ msg: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "[\(Date())] \(msg)\n"
        if let h = handle {
            h.write(Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: URL(fileURLWithPath: filePath))
        }
    }
}
