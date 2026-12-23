import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

/// Files between the Mac and the phone, through the tunnel to the phone's
/// helper (Daemon.kt): PUSH drops a file into the phone's Download folder,
/// LIST and PULL browse the phone's shared storage and fetch from it. All
/// three need a session's tunnel and helper, so they're offered while mirroring.
enum PhoneFiles {
    struct Entry: Identifiable {
        let id = UUID()
        let isDir: Bool
        let size: UInt64
        let modified: Date
        var modifiedMs: Int64 = 0
        let name: String
        /// The name without the folders before it (a search result has them).
        var leaf: String { (name as NSString).lastPathComponent }
    }

    static let storageRoot = "/storage/emulated/0"

    /// When a transfer last moved data. The mirroring session holds its
    /// bitrate while this is recent (see Session.observe).
    private static let lock = NSLock()
    private static var lastTransferBytes = Date.distantPast
    static func noteTransfer() { lock.lock(); lastTransferBytes = Date(); lock.unlock() }
    static var transferActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastTransferBytes) < 5
    }
    /// Whether a transfer has moved data lately, stalls included. That proves
    /// the phone is there, even when the transfer fills a slow link so well
    /// that a "still there?" question can't get an answer in time.
    static var transferMoving: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastTransferBytes) < 20
    }

    /// How far behind the mirrored video is (seconds) and when that was
    /// measured. Transfers pause while it's lagging, so the picture keeps
    /// moving and the transfer takes a little longer instead.
    private static var backlog: Double = 0
    private static var backlogAt = Date.distantPast
    static func noteVideoBacklog(_ seconds: Double) {
        lock.lock(); backlog = seconds; backlogAt = Date(); lock.unlock()
    }
    /// Waits (up to 2 s) while the video is more than 400 ms behind. A reading
    /// older than 1.5 s is ignored: a still screen sends no frames.
    static func yieldToVideo() {
        let start = Date()
        while Date().timeIntervalSince(start) < 2 {
            lock.lock()
            let lagging = backlog > 0.4 && Date().timeIntervalSince(backlogAt) < 1.5
            lock.unlock()
            if !lagging { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// One transfer at a time, whichever window started it.
    static let queue = DispatchQueue(label: "bridge.transfers")

    /// Small enough that even a slow link finishes one often, so "is it still
    /// moving?" and the progress bar stay honest (1 MB took 50 s on a relay).
    private static let chunkSize = 128 * 1024

    /// One folder; empty path = the top. Returns the phone's resolved path too.
    static func list(port: Int, path: String) throws -> (String, [Entry]) {
        try entries(port: port, command: "LIST \(path)\n", timeout: 20)
    }

    /// Everything under `dir` (all of shared storage when empty) whose name
    /// contains every word. Names come back as paths below `dir`.
    static func find(port: Int, dir: String, words: String) throws -> (String, [Entry]) {
        let clean = words.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        return try entries(port: port, command: "FIND \(dir)\t\(clean)\n", timeout: 30)
    }

    private static func entries(port: Int, command: String, timeout: TimeInterval) throws -> (String, [Entry]) {
        let s = try TCPStream(port: port, timeout: timeout)
        defer { s.closeStream() }
        try s.write(command)
        let head = try s.readLine()
        guard head.hasPrefix("OK ") else { throw TCPStream.StreamError.failed("phone: \(head)") }
        // The rest is text up to a blank line; read it in chunks (readLine
        // goes a byte at a time, slow for a folder like DCIM/Camera).
        var body: [UInt8] = []
        while body != [10] && !(body.count >= 2 && body[body.count - 2] == 10 && body[body.count - 1] == 10) {
            let chunk = try s.readSome(64 * 1024)
            if chunk.isEmpty { break }
            body += chunk
            if body.count > 32 * 1024 * 1024 { throw TCPStream.StreamError.failed("folder listing too large") }
        }
        var entries: [Entry] = []
        for line in String(decoding: body, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty { break }
            let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4 else { continue }
            entries.append(Entry(isDir: f[0] == "d", size: UInt64(f[1]) ?? 0,
                                 modified: Date(timeIntervalSince1970: (Double(f[2]) ?? 0) / 1000),
                                 modifiedMs: Int64(f[2]) ?? 0,
                                 name: String(f[3])))
        }
        return (String(head.dropFirst(3)), entries)
    }

    /// "photo.jpg" → "photo (1).jpg" …, so nothing is ever overwritten.
    static func freeURL(in dir: URL, name: String) -> URL {
        var url = dir.appendingPathComponent(name)
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var i = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)")
            i += 1
        }
        return url
    }

    static var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    /// Copies one file off the phone into ~/Downloads, in chunks (never the
    /// whole file in memory), via a .part file renamed at the end.
    static func pull(port: Int, remote: String, progress: (UInt64, UInt64) -> Void) throws -> URL {
        let s = try TCPStream(port: port, timeout: 60)
        defer { s.closeStream() }
        try s.write("PULL \(remote)\n")
        let head = try s.readLine()
        guard head.hasPrefix("OK "), let total = UInt64(head.dropFirst(3)) else {
            throw TCPStream.StreamError.failed("phone: \(head)")
        }
        let name = remote.split(separator: "/").last.map(String.init) ?? "phone-file"
        let target = freeURL(in: downloads, name: name)
        let part = target.appendingPathExtension("part")
        FileManager.default.createFile(atPath: part.path, contents: nil)
        guard let out = FileHandle(forWritingAtPath: part.path) else {
            throw TCPStream.StreamError.failed("can't write to \(downloads.path)")
        }
        var done: UInt64 = 0
        var last = Date.distantPast
        do {
            while done < total {
                let chunk = try s.readExactly(Int(min(UInt64(chunkSize), total - done)))
                out.write(Data(chunk))
                done += UInt64(chunk.count)
                noteTransfer()
                yieldToVideo()
                if Date().timeIntervalSince(last) > 0.25 { progress(done, total); last = Date() }
            }
        } catch {
            try? out.close()
            try? FileManager.default.removeItem(at: part)
            throw error
        }
        try? out.close()
        try FileManager.default.moveItem(at: part, to: target)
        progress(total, total)
        return target
    }

    /// Sends one file to the phone's Download folder, streamed from disk.
    /// Returns the phone's reply ("saved to Download/…").
    static func push(port: Int, url: URL, progress: (UInt64, UInt64) -> Void) throws -> String {
        // One command per line: keep line breaks and other control characters out of the name.
        let name = String(url.lastPathComponent.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 })
        guard let input = FileHandle(forReadingAtPath: url.path) else {
            throw TCPStream.StreamError.failed("can't read \(name)")
        }
        defer { try? input.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        guard total > 0 else { throw TCPStream.StreamError.failed("\(name) is empty") }
        let s = try TCPStream(port: port, timeout: 120)
        defer { s.closeStream() }
        try s.write("PUSH \(total) \(name)\n")
        var done: UInt64 = 0
        var last = Date.distantPast
        while true {
            let data = input.readData(ofLength: chunkSize)
            if data.isEmpty { break }
            try s.write([UInt8](data))
            done += UInt64(data.count)
            noteTransfer()
            yieldToVideo()
            if Date().timeIntervalSince(last) > 0.25 { progress(done, total); last = Date() }
        }
        let reply = try s.readLine()
        guard reply.hasPrefix("OK ") else { throw TCPStream.StreamError.failed("phone: \(reply)") }
        return String(reply.dropFirst(3))
    }

    // MARK: Resumable transfers (phones from 0.4.0 on)

    /// An older phone app doesn't know SEND, RECV or TREE.
    struct Unsupported: Error {}
    private static func isUnsupported(_ reply: String) -> Bool { reply.contains("unknown command") }

    /// Names this exact file, so the phone finds the part it already has.
    private static func transferKey(_ url: URL, size: UInt64, dir: String, name: String) -> String {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let text = "\(url.path)\t\(size)\t\(modified)\t\(dir)\t\(name)"
        return SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func clean(_ name: String) -> String {
        String(name.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 })
    }

    /// Runs one transfer, and again after a dropped connection: each try picks
    /// up where the last one stopped. Gives up after two minutes without progress.
    static func persist<T>(_ attempt: () throws -> T) throws -> T {
        var stalledSince = Date()
        while true {
            do { return try attempt() }
            catch let error as Refused { throw error }
            catch let error as Unsupported { throw error }
            catch {
                lock.lock(); stalledSince = max(stalledSince, lastTransferBytes); lock.unlock()
                if Date().timeIntervalSince(stalledSince) > 120 { throw error }
                for _ in 0..<10 { try checkCancelled(); Thread.sleep(forTimeInterval: 0.2) }
            }
        }
    }

    /// Cancel stops everything queued so far: each job remembers the number it
    /// was queued under, and a job whose number has passed stops at its next chunk.
    private static var cancelledUpTo = 0
    private static var lastJob = 0
    private static var currentJob = 0
    static func newJob() -> Int { lock.lock(); defer { lock.unlock() }; lastJob += 1; return lastJob }
    static func cancelAll() { lock.lock(); cancelledUpTo = lastJob; lock.unlock() }
    /// On `queue`, at the start of each job.
    static func begin(_ job: Int) throws { lock.lock(); currentJob = job; lock.unlock(); try checkCancelled() }
    static func checkCancelled() throws {
        lock.lock(); defer { lock.unlock() }
        if currentJob <= cancelledUpTo { throw Refused(reply: "cancelled") }
    }

    /// "…, but not a.txt, b.txt and 3 more".
    static func leftOut(_ names: [String]) -> String {
        if names.isEmpty { return "" }
        let more = names.count > 3 ? " and \(names.count - 3) more" : ""
        return ", but not " + names.prefix(3).joined(separator: ", ") + more
    }

    /// The phone said no (out of space, not allowed…) or you cancelled: trying again won't help.
    struct Refused: LocalizedError {
        let reply: String
        var errorDescription: String? { reply == "cancelled" ? "Cancelled" : "phone: \(reply)" }
        /// Something about this one file. The others can go on, unlike when
        /// the phone is full or you pressed Cancel.
        var onlyThisFile: Bool {
            ["couldn't save", "bad name", "not a readable file", "can't read", "changed while"].contains { reply.contains($0) }
        }
    }

    /// Sends one file into `dir` on the phone (empty = Download) as `name`,
    /// which may include subfolders, continuing an earlier unfinished try.
    static func send(port: Int, url: URL, dir: String, name: String, progress: (UInt64, UInt64) -> Void) throws -> String {
        guard let input = FileHandle(forReadingAtPath: url.path) else { throw Refused(reply: "can't read \(name) on this Mac") }
        defer { try? input.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        let s = try TCPStream(port: port, timeout: 60)
        defer { s.closeStream() }
        try s.write("SEND \(total)\t\(transferKey(url, size: total, dir: dir, name: name))\t\(clean(dir))\t\(clean(name))\n")
        let head = try s.readLine()
        if isUnsupported(head) { throw Unsupported() }
        guard head.hasPrefix("OK "), var done = UInt64(head.dropFirst(3)), done <= total else { throw Refused(reply: head) }
        try input.seek(toOffset: done)
        var last = Date.distantPast
        while done < total {
            let data = input.readData(ofLength: Int(min(UInt64(chunkSize), total - done)))
            if data.isEmpty { throw Refused(reply: "\(name) changed while it was being sent") }
            try checkCancelled()
            try s.write([UInt8](data))
            done += UInt64(data.count)
            noteTransfer()
            yieldToVideo()
            if Date().timeIntervalSince(last) > 0.25 { progress(done, total); last = Date() }
        }
        let reply = try s.readLine()
        guard reply.hasPrefix("OK ") else { throw Refused(reply: reply) }
        return String(reply.dropFirst(3))
    }

    /// Copies one phone file to `target`, continuing its .part file if there is
    /// one and the file on the phone hasn't changed since.
    static func receive(port: Int, remote: String, size: UInt64, modifiedMs: Int64, to target: URL,
                        progress: (UInt64, UInt64) -> Void) throws {
        try receive(port: port, size: size, modifiedMs: modifiedMs, to: target, progress: progress) {
            "RECV \($0)\t\(size)\t\(modifiedMs)\t\(remote)\n"
        }
    }

    /// A file shared to Bridge from another app on the phone.
    struct Shared { let id: String; let size: UInt64; let name: String }

    /// What's waiting there for this Mac.
    static func shared(port: Int, computer: String) throws -> [Shared] {
        let s = try TCPStream(port: port, timeout: 20)
        defer { s.closeStream() }
        try s.write("SHAR LIST\t\(computer)\n")
        let head = try s.readLine()
        guard head == "OK" else { throw Refused(reply: head) }
        var out: [Shared] = []
        while true {
            let line = try s.readLine()
            if line.isEmpty { return out }
            let f = line.split(separator: "\t", maxSplits: 2).map(String.init)
            if f.count == 3, let size = UInt64(f[1]) { out.append(Shared(id: f[0], size: size, name: (f[2] as NSString).lastPathComponent)) }
        }
    }

    /// Collects one shared file into Downloads and tells the phone it's saved.
    static func collect(port: Int, _ file: Shared, progress: (UInt64, UInt64) -> Void) throws -> URL {
        // The name comes from another app: never a hidden file or a path.
        let name = file.name.hasPrefix(".") || file.name == "/" ? "phone-file" + file.name.replacingOccurrences(of: "/", with: "") : file.name
        let target = freeURL(in: downloads, name: name)
        try persist {
            try receive(port: port, size: file.size, modifiedMs: 0, to: target, progress: progress) { "SHAR GET\t\(file.id)\t\($0)\n" }
        }
        _ = Control.send("SHAR DONE\t\(file.id)", port: port, timeout: 15)
        return target
    }

    /// `ask` makes the command that requests the bytes from an offset on.
    private static func receive(port: Int, size: UInt64, modifiedMs: Int64, to target: URL,
                                progress: (UInt64, UInt64) -> Void, ask: (UInt64) -> String) throws {
        // The date and size are in the name: a changed file starts afresh.
        // (A hash, as the whole name plus this could be too long for the disk.)
        let hash = SHA256.hash(data: Data(target.lastPathComponent.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let part = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent.prefix(30))-\(hash).\(size)-\(modifiedMs).bridge-part")
        let fm = FileManager.default
        if !fm.fileExists(atPath: part.path) {
            guard fm.createFile(atPath: part.path, contents: nil) else { throw Refused(reply: "can't write to \(part.deletingLastPathComponent().path)") }
        }
        guard let out = FileHandle(forWritingAtPath: part.path) else { throw Refused(reply: "can't write \(part.path)") }
        defer { try? out.close() }
        let have = try out.seekToEnd()
        let s = try TCPStream(port: port, timeout: 60)
        defer { s.closeStream() }
        try s.write(ask(have))
        let head = try s.readLine()
        if isUnsupported(head) { try? fm.removeItem(at: part); throw Unsupported() }
        let f = head.dropFirst(3).split(separator: "\t")
        guard head.hasPrefix("OK "), f.count == 3, let total = UInt64(f[0]), var done = UInt64(f[2]) else {
            if have == 0 { try? fm.removeItem(at: part) }
            throw Refused(reply: head)
        }
        try out.truncate(atOffset: done)
        try out.seek(toOffset: done)
        var last = Date.distantPast
        while done < total {
            // You stopped it: don't leave a hidden half file behind. (A lost
            // connection does keep it, to carry on from.)
            do { try checkCancelled() } catch { try? fm.removeItem(at: part); throw error }
            let chunk = try s.readSome(chunkSize)
            if chunk.isEmpty { throw TCPStream.StreamError.closed }
            guard done + UInt64(chunk.count) <= total else { throw Refused(reply: "sent too much") }
            try out.write(contentsOf: Data(chunk))
            done += UInt64(chunk.count)
            noteTransfer()
            yieldToVideo()
            if Date().timeIntervalSince(last) > 0.25 { progress(done, total); last = Date() }
        }
        try out.close()
        try fm.moveItem(at: part, to: target)
        if modifiedMs > 0 { try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(modifiedMs) / 1000)], ofItemAtPath: target.path) }
        progress(total, total)
    }

    /// Sends files and whole folders into `dir` (empty = Download).
    static func sendAll(port: Int, urls: [URL], dir: String, job: Transfers.Job) throws -> String {
        var files: [(url: URL, name: String, size: UInt64)] = []
        func add(_ url: URL, _ name: String) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            files.append((url, name, UInt64(size)))
        }
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            guard isDir.boolValue else { add(url, url.lastPathComponent); continue }
            let base = url.standardizedFileURL.path
            let inside = FileManager.default.enumerator(at: url.standardizedFileURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])
            for case let file as URL in inside ?? .init() where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                add(file, url.lastPathComponent + file.standardizedFileURL.path.dropFirst(base.count))
            }
        }
        guard !files.isEmpty else { throw Refused(reply: "nothing to send") }
        job.plan(count: files.count, bytes: files.reduce(0) { $0 + $1.size })
        var reply = ""
        var failed: [String] = []
        for file in files {
            job.start(file.url.lastPathComponent, size: file.size)
            do {
                reply = try persist { try send(port: port, url: file.url, dir: dir, name: file.name, progress: job.progress) }
            } catch is Unsupported where !file.name.contains("/") {   // an older phone app: into Download
                reply = try push(port: port, url: file.url, progress: job.progress)
            } catch let error as Refused where files.count > 1 && error.onlyThisFile {
                failed.append(file.url.lastPathComponent)
            }
            job.finish(size: file.size)
        }
        return files.count == 1 ? "\(files[0].name): \(reply)" : "Sent \(files.count - failed.count) files" + leftOut(failed)
    }

    /// Every file below a phone folder, names relative to it.
    static func tree(port: Int, path: String) throws -> [Entry] {
        do { return try entries(port: port, command: "TREE \(path)\n", timeout: 60).1 }
        catch let TCPStream.StreamError.failed(why) where isUnsupported(why) { throw Unsupported() }
    }

    /// A path from the phone, made safe to create below a Mac folder.
    static func safeRelative(_ name: String) -> String? {
        let parts = name.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        return parts.joined(separator: "/")
    }

    static func humanSize(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// What the files window shows. `@Published` rather than `@State`: the
/// Command Line Tools can't expand the `@State` macro (see CLAUDE.md).
final class PhoneFilesModel: ObservableObject {
    @Published var path = ""
    @Published var entries: [PhoneFiles.Entry] = [] { didSet { revision += 1; selection = [] } }
    @Published var status = ""
    @Published var loading = false
    /// The window was closed since this folder was read.
    var stale = false
    /// The search box: narrows the open folder by name, or searches the whole phone.
    @Published var filter = "" {
        didSet { if filter.isEmpty, !oldValue.isEmpty { endSearch() } }
    }

    enum Scope: String { case folder, phone }
    @Published var scope: Scope = .folder {
        didSet { if scope != oldValue { scope == .phone ? search() : endSearch() } }
    }
    /// Whole-phone search results, nil when not searching the whole phone.
    @Published var results: [PhoneFiles.Entry]? { didSet { revision += 1; selection = [] } }
    /// Where the results' paths start from.
    private var resultsRoot = PhoneFiles.storageRoot
    @Published private(set) var searching = false
    /// Which search is the latest; an older one's answer is ignored.
    private var searchNumber = 0

    private func endSearch() {
        searchNumber += 1
        searching = false
        results = nil
        status = itemCount
    }
    private var itemCount: String { path.isEmpty ? "" : entries.isEmpty ? "Empty folder" : entries.count == 1 ? "1 item" : "\(entries.count) items" }

    /// What the foot of the window says.
    var footnote: String {
        guard !filter.isEmpty, scope == .folder, status == itemCount else { return status }
        return "\(shownEntries.count) of \(entries.count)"
    }

    enum SortKey: String, CaseIterable, Identifiable {
        case name, date, size, kind
        var id: String { rawValue }
        var title: String {
            switch self { case .name: "Name"; case .date: "Date Modified"; case .size: "Size"; case .kind: "Kind" }
        }
    }
    @Published var sortKey = SortKey(rawValue: UserDefaults.standard.string(forKey: "filesSortKey") ?? "") ?? .name {
        didSet { UserDefaults.standard.set(sortKey.rawValue, forKey: "filesSortKey") }
    }
    @Published var ascending = UserDefaults.standard.object(forKey: "filesSortAscending") as? Bool ?? true {
        didSet { UserDefaults.standard.set(ascending, forKey: "filesSortAscending") }
    }
    @Published var foldersFirst = UserDefaults.standard.object(forKey: "filesFoldersFirst") as? Bool ?? true {
        didSet { UserDefaults.standard.set(foldersFirst, forKey: "filesFoldersFirst") }
    }

    /// "A to Z", "Newest First"…: what each direction means for this order.
    func directionTitle(_ ascending: Bool) -> String {
        switch sortKey {
        case .name, .kind: ascending ? "A to Z" : "Z to A"
        case .date: ascending ? "Oldest First" : "Newest First"
        case .size: ascending ? "Smallest First" : "Largest First"
        }
    }

    /// The same order, as the table's column headers set and show it.
    var sortOrder: [KeyPathComparator<PhoneFiles.Entry>] {
        get {
            let order: SortOrder = ascending ? .forward : .reverse
            switch sortKey {
            case .name: return [KeyPathComparator(\.leaf, order: order)]
            case .date: return [KeyPathComparator(\.modified, order: order)]
            case .size: return [KeyPathComparator(\.size, order: order)]
            case .kind: return []             // no column for it, only the menu
            }
        }
        set {
            guard let first = newValue.first else { return }
            if first.keyPath == \PhoneFiles.Entry.modified { sortKey = .date }
            else if first.keyPath == \PhoneFiles.Entry.size { sortKey = .size }
            else { sortKey = .name }
            ascending = first.order == .forward
        }
    }

    /// What the list shows. Worked out when something it depends on changes,
    /// not on every redraw: sorting a 5,000-photo folder takes ~60 ms, and a
    /// transfer's progress redraws the window four times a second.
    var shownEntries: [PhoneFiles.Entry] {
        let key = "\(revision)|\(filter)|\(results != nil)|\(sortKey.rawValue)|\(ascending)|\(foldersFirst)"
        if key != shownKey {
            let base = results ?? (filter.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(filter) })
            shown = base.sorted(by: order)
            shownKey = key
        }
        return shown
    }
    private var shown: [PhoneFiles.Entry] = []
    private var shownKey = ""
    private var revision = 0

    /// Rows picked in the list (click, ⇧-click, ⌘-click, ⌘A).
    @Published var selection = Set<UUID>()
    var selected: [PhoneFiles.Entry] { shownEntries.filter { selection.contains($0.id) } }

    private func order(_ a: PhoneFiles.Entry, _ b: PhoneFiles.Entry) -> Bool {
        if foldersFirst, a.isDir != b.isDir { return a.isDir }
        let an = (a.name as NSString).lastPathComponent, bn = (b.name as NSString).lastPathComponent
        let result: ComparisonResult
        switch sortKey {
        case .name: result = an.localizedStandardCompare(bn)
        case .date: result = a.modified == b.modified ? .orderedSame : (a.modified < b.modified ? .orderedAscending : .orderedDescending)
        case .size: result = a.size == b.size ? .orderedSame : (a.size < b.size ? .orderedAscending : .orderedDescending)
        case .kind:
            let ak = (an as NSString).pathExtension.lowercased(), bk = (bn as NSString).pathExtension.lowercased()
            result = ak == bk ? an.localizedStandardCompare(bn) : ak.localizedStandardCompare(bk)
        }
        if result == .orderedSame { return an.localizedStandardCompare(bn) == .orderedAscending }
        return ascending ? result == .orderedAscending : result == .orderedDescending
    }

    /// Searches the whole phone for the words in the search box (on Return, or when switching scope).
    func search() {
        let words = filter.trimmingCharacters(in: .whitespaces)
        guard scope == .phone, !words.isEmpty else { return }
        searchNumber += 1
        let number = searchNumber
        searching = true
        results = nil
        status = "Searching the phone…"
        let port = self.port
        DispatchQueue.global().async {
            let result = Result { try PhoneFiles.find(port: port, dir: "", words: words) }
            DispatchQueue.main.async {
                guard number == self.searchNumber else { return }
                self.searching = false
                switch result {
                case .success(let (root, found)):
                    self.resultsRoot = root
                    self.results = found
                    self.status = found.isEmpty ? "Nothing on the phone matches" :
                        "\(found.count)\(found.count >= 500 ? "+" : "") found on the phone"
                case .failure(let error):
                    self.status = "Couldn't search: \(error.localizedDescription)"
                }
            }
        }
    }

    /// For a search result: the folder it's in, "DCIM › Camera".
    func location(of entry: PhoneFiles.Entry) -> String? {
        guard results != nil else { return nil }
        let dir = (entry.name as NSString).deletingLastPathComponent
        return dir.isEmpty ? "Phone storage" : dir.replacingOccurrences(of: "/", with: " › ")
    }

    /// The path as steps, "Phone storage", "DCIM", "Camera", each with its folder.
    var crumbs: [(String, String)] {
        guard path.hasPrefix(PhoneFiles.storageRoot) else { return path.isEmpty ? [] : [(path, path)] }
        var out = [("Phone storage", PhoneFiles.storageRoot)]
        var acc = PhoneFiles.storageRoot
        for part in path.dropFirst(PhoneFiles.storageRoot.count).split(separator: "/") {
            acc += "/" + part
            out.append((String(part), acc))
        }
        return out
    }
    let port: Int
    private var transfers: DispatchQueue { PhoneFiles.queue }

    let previews: Previews
    init(port: Int) { self.port = port; previews = Previews(port: port) }

    var atTop: Bool { path == PhoneFiles.storageRoot }

    /// The open folder's own name, for the window's title.
    var folderName: String { crumbs.last?.0 ?? "Files" }

    /// `after`: leave this message up instead of the item count.
    func list(_ target: String, after message: String? = nil) {
        loading = true
        status = "Loading…"
        let port = self.port
        DispatchQueue.global().async {
            let result = Result { try PhoneFiles.list(port: port, path: target) }
            DispatchQueue.main.async {
                self.loading = false
                switch result {
                case .success(let (resolved, entries)):
                    self.path = resolved
                    self.stale = false
                    self.filter = ""
                    self.scope = .folder
                    self.entries = entries.filter { $0.name != ".bridge-partial" }      // Bridge's own half-sent files
                    self.status = message ?? self.itemCount
                case .failure(let error):
                    self.status = "Couldn't list: \(error.localizedDescription)"
                }
            }
        }
    }

    func refresh() { list(path) }

    func up() {
        guard !atTop, let cut = path.range(of: "/", options: .backwards) else { return }
        list(String(path[..<cut.lowerBound]))
    }

    /// Where an entry is on the phone. A search result's name is its path below
    /// where the search started.
    func fullPath(_ entry: PhoneFiles.Entry) -> String { (results != nil ? resultsRoot : path) + "/" + entry.name }

    func open(_ entry: PhoneFiles.Entry) {
        if entry.isDir { list(fullPath(entry)) } else { download([entry]) }
    }

    /// One file to fetch: where it is on the phone and where it goes here.
    private struct Wanted { let path: String, name: String, size: UInt64, modifiedMs: Int64, target: URL?; let folder: Bool }

    /// Files and whole folders into ~/Downloads, one after another. A dropped
    /// connection is waited out, and the file carries on where it stopped.
    func download(_ picked: [PhoneFiles.Entry]) {
        let port = self.port
        let items = picked.map { (entry: $0, path: fullPath($0)) }
        guard !items.isEmpty else { return }
        run("Downloading", count: items.count, bytes: items.reduce(0) { $0 + $1.entry.size }) { job in
            // First see what there is, so the progress covers all of it. What a
            // folder here already has in the same size is skipped, so asking
            // again finishes the job.
            var files: [Wanted] = []
            for item in items {
                let leaf = (item.entry.name as NSString).lastPathComponent
                guard item.entry.isDir else {
                    files.append(Wanted(path: item.path, name: leaf, size: item.entry.size, modifiedMs: item.entry.modifiedMs, target: nil, folder: false))
                    continue
                }
                let folder = PhoneFiles.downloads.appendingPathComponent(leaf)
                let inside = try PhoneFiles.persist { try PhoneFiles.tree(port: port, path: item.path) }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for file in inside {
                    guard let relative = PhoneFiles.safeRelative(file.name) else { continue }
                    var target = folder.appendingPathComponent(relative)
                    if let size = try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? UInt64 {
                        if size == file.size { continue }
                        target = PhoneFiles.freeURL(in: target.deletingLastPathComponent(), name: target.lastPathComponent)
                    }
                    files.append(Wanted(path: item.path + "/" + file.name, name: target.lastPathComponent, size: file.size,
                                        modifiedMs: file.modifiedMs, target: target, folder: true))
                }
            }
            job.plan(count: files.count, bytes: files.reduce(0) { $0 + $1.size })
            var saved: [String] = [], failed: [String] = []
            for file in files {
                job.start(file.name, size: file.size)
                // Named only now: two of the same name mustn't get the same place.
                let target = file.target ?? PhoneFiles.freeURL(in: PhoneFiles.downloads, name: file.name)
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try PhoneFiles.persist {
                        try PhoneFiles.receive(port: port, remote: file.path, size: file.size, modifiedMs: file.modifiedMs, to: target, progress: job.progress)
                    }
                    saved.append(target.lastPathComponent)
                } catch is PhoneFiles.Unsupported where !file.folder {   // an older phone app: the plain way
                    saved.append(try PhoneFiles.pull(port: port, remote: file.path, progress: job.progress).lastPathComponent)
                } catch let error as PhoneFiles.Refused where files.count > 1 && error.onlyThisFile {
                    failed.append(file.name)      // deleted there meanwhile, say
                }
                job.finish(size: file.size)
            }
            // Folders by their own name; loose files one by one.
            let folders = items.filter { $0.entry.isDir }.map { ($0.entry.name as NSString).lastPathComponent }
            let what: String
            if items.count == 1, let folder = folders.first { what = folder } else if saved.count == 1 { what = saved[0] } else { what = "\(saved.count) files" }
            NotificationBridge.post(app: "Bridge", title: "Downloaded from your phone", body: what + PhoneFiles.leftOut(failed))
            return "Saved to Downloads: \(what)" + PhoneFiles.leftOut(failed)
        }
    }

    /// Files and folders into the folder that's open.
    func send(_ urls: [URL]) {
        let port = self.port, dir = path
        run("Sending", count: urls.count) { job in
            try PhoneFiles.sendAll(port: port, urls: urls, dir: dir, job: job)
        }
    }

    /// Dragging a file out: it's fetched when it's dropped. (Folders: use Download.)
    /// Bridge is closing. macOS then asks for every file that was ever dragged
    /// out, once more, and waits for it: fetching it needs the main thread, which
    /// is the one waiting, so the app would never quit.
    static var quitting = false

    func dragItem(_ entry: PhoneFiles.Entry) -> NSItemProvider {
        let provider = NSItemProvider()
        guard !entry.isDir else { return provider }
        let leaf = (entry.name as NSString).lastPathComponent
        let port = self.port, remote = fullPath(entry)
        let type = UTType(filenameExtension: (leaf as NSString).pathExtension) ?? .data
        provider.suggestedName = (leaf as NSString).deletingPathExtension
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { finish in
            if Self.quitting { finish(nil, false, CocoaError(.userCancelled)); return nil }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bridge-drag-\(UUID().uuidString)")
            DispatchQueue.main.async {
                self.run("Copying", bytes: entry.size) { job in
                    do {
                        job.start(leaf, size: entry.size)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let target = folder.appendingPathComponent(leaf)
                        try PhoneFiles.persist {
                            try PhoneFiles.receive(port: port, remote: remote, size: entry.size, modifiedMs: entry.modifiedMs, to: target, progress: job.progress)
                        }
                        finish(target, false, nil)      // the receiver takes its own copy before this returns
                        try? FileManager.default.removeItem(at: folder)
                        return "Copied \(leaf)"
                    } catch { finish(nil, false, error); throw error }
                }
            }
            return nil
        }
        return provider
    }

    /// Queues a transfer behind any other; [Transfers] shows how it goes.
    private func run(_ verb: String, count: Int = 1, bytes: UInt64 = 0, _ work: @escaping (Transfers.Job) throws -> String) {
        let number = PhoneFiles.newJob()
        let job = Transfers.shared.add(verb, count: count, bytes: bytes)
        transfers.async {
            let message: String
            do {
                try PhoneFiles.begin(number)
                message = try work(job)
            } catch is PhoneFiles.Unsupported {
                message = "Update Bridge on the phone to move whole folders."
            } catch { message = "\(verb) stopped: \(error.localizedDescription)" }
            Transfers.shared.remove(job)
            DispatchQueue.main.async {
                if verb == "Sending", !self.path.isEmpty, self.results == nil, self.filter.isEmpty {
                    self.list(self.path, after: message)
                } else { self.status = message }
                if !Transfers.shared.busy { self.onIdle?() }
            }
        }
    }
    /// The last transfer is over (the window may have closed meanwhile).
    var onIdle: (() -> Void)?
}

/// Small pictures of photos and videos for the list. They arrive over one
/// stream, the rows you're looking at first, and wait while a file is moving:
/// on a slow connection they'd only get in its way.
final class Previews: ObservableObject {
    @Published private(set) var images: [String: NSImage] = [:]
    private var wanted: [(key: String, path: String)] = []
    private var asked = Set<String>()
    private var working = false
    private let lock = NSLock()
    private let port: Int
    private static let kinds: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "avif", "bmp", "dng",
                                             "mp4", "mkv", "webm", "mov", "3gp", "avi"]

    init(port: Int) { self.port = port }

    static func key(_ e: PhoneFiles.Entry, _ path: String) -> String { "\(path)|\(e.size)|\(e.modifiedMs)" }
    static func has(_ name: String) -> Bool { kinds.contains((name as NSString).pathExtension.lowercased()) }

    func want(_ entry: PhoneFiles.Entry, _ path: String) {
        let key = Self.key(entry, path)
        lock.lock(); defer { lock.unlock() }
        guard asked.insert(key).inserted else { return }
        wanted.append((key, path))
        if wanted.count > 60 { asked.remove(wanted.removeFirst().key) }   // scrolled past long ago
        guard !working else { return }
        working = true
        Thread { [weak self] in self?.work() }.start()
    }

    private func next() -> (key: String, path: String)? {
        lock.lock(); defer { lock.unlock() }
        if wanted.isEmpty { working = false; return nil }
        return wanted.removeLast()             // the newest: that's what's on screen
    }

    private func work() {
        var stream: TCPStream?
        defer { stream?.closeStream() }
        while let item = next() {
            while PhoneFiles.transferActive { Thread.sleep(forTimeInterval: 1) }
            do {
                if stream == nil {
                    let s = try TCPStream(port: port, timeout: 20)
                    try s.write("THUM\n")
                    guard try s.readLine() == "OK" else { s.closeStream(); giveUp(forgetting: false); return }   // older phone app
                    stream = s
                }
                guard let s = stream else { return }
                try s.write(item.path + "\n")
                let n = try s.readExactly(4).reduce(0) { $0 << 8 | Int($1) }
                guard n <= 1 << 20 else { return }
                guard n > 0, let image = NSImage(data: Data(try s.readExactly(n))) else { continue }
                DispatchQueue.main.async {
                    if self.images.count > 1500 { self.images.removeAll() }
                    self.images[item.key] = image
                }
            } catch { giveUp(forgetting: true); return }   // rows ask again when they next appear
        }
    }

    private func giveUp(forgetting: Bool) {
        lock.lock(); defer { lock.unlock() }
        if forgetting { asked.removeAll() }
        wanted.removeAll(); working = false
    }
}

struct FileIcon: View {
    let entry: PhoneFiles.Entry
    let path: String
    @ObservedObject var previews: Previews

    var body: some View {
        Group {
            if let image = previews.images[Previews.key(entry, path)] {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 22, height: 22).clipShape(RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())      // or a tall photo takes the clicks of the rows around it
            } else {
                Image(systemName: entry.isDir ? "folder.fill" : Previews.has(entry.name) ? "photo" : "doc")
                    .foregroundStyle(entry.isDir ? Color.accentColor : .secondary)
                    .frame(width: 22, height: 22)
            }
        }
        .onAppear { if !entry.isDir, Previews.has(entry.name) { previews.want(entry, path) } }
    }
}
