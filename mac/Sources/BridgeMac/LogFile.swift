import Foundation

/// The log, also kept on disk at ~/Library/Logs/Bridge/Bridge.log, so it
/// survives quitting Bridge (the in-app log is in memory only). It rolls over
/// to Bridge.old.log at 2 MB, so at most about 4 MB is ever kept. It holds the
/// same lines as the in-app log: no ticket, pairing secret or iroh key.
enum LogFile {
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Bridge", isDirectory: true)
    static let url = folder.appendingPathComponent("Bridge.log")
    private static let old = folder.appendingPathComponent("Bridge.old.log")
    private static let limit = 2 * 1024 * 1024
    private static let queue = DispatchQueue(label: "bridge.logfile", qos: .utility)
    private static let day: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// Adds lines that already carry the in-app log's time stamp; the date is
    /// added here, since the file spans days.
    static func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let date = day.string(from: Date())
        let text = lines.map { "\(date) \($0)\n" }.joined()
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit {
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        }
    }
}
