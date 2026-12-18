import Foundation

enum DebugLog {
    static let url = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Logs/Sunset/detail-debug.log")
    private static let lock = NSLock()

    static func write(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        lock.lock()
        defer { lock.unlock() }
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try line.data(using: .utf8)?.write(to: url)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                try handle.seekToEnd()
                if let data = line.data(using: .utf8) { try handle.write(contentsOf: data) }
                try handle.close()
            }
        } catch {
            // ignore
        }
    }
}
