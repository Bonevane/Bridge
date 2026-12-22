import AppKit
import SwiftUI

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
        let name: String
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

    static func humanSize(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// What the files window shows. `@Published` rather than `@State`: the
/// Command Line Tools can't expand the `@State` macro (see CLAUDE.md).
final class PhoneFilesModel: ObservableObject {
    @Published var path = ""
    @Published var entries: [PhoneFiles.Entry] = []
    @Published var status = ""
    @Published var loading = false
    /// Transfer progress 0…1, nil when nothing is moving.
    @Published var progress: Double?
    /// The search box: narrows the open folder by name, or searches the whole phone.
    @Published var filter = "" {
        didSet { if filter.isEmpty { results = nil } }
    }

    enum Scope: String { case folder, phone }
    @Published var scope: Scope = .folder {
        didSet { results = nil; if scope == .phone { search() } }
    }
    /// Whole-phone search results, nil when not searching the whole phone.
    @Published var results: [PhoneFiles.Entry]?
    /// Where the results' paths start from.
    private var resultsRoot = PhoneFiles.storageRoot
    @Published var searching = false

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

    /// "A to Z", "Newest First"…: what the direction button does right now.
    var directionTitle: String {
        switch sortKey {
        case .name, .kind: ascending ? "A to Z" : "Z to A"
        case .date: ascending ? "Oldest First" : "Newest First"
        case .size: ascending ? "Smallest First" : "Largest First"
        }
    }

    var shownEntries: [PhoneFiles.Entry] {
        let base: [PhoneFiles.Entry]
        if let results = results { base = results }
        else if filter.isEmpty { base = entries }
        else { base = entries.filter { $0.name.localizedCaseInsensitiveContains(filter) } }
        return base.sorted(by: order)
    }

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
        guard scope == .phone, !words.isEmpty else { results = nil; return }
        searching = true
        status = "Searching the phone…"
        let port = self.port
        DispatchQueue.global().async {
            let result = Result { try PhoneFiles.find(port: port, dir: "", words: words) }
            DispatchQueue.main.async {
                self.searching = false
                guard self.scope == .phone, self.filter.trimmingCharacters(in: .whitespaces) == words else { return }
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

    init(port: Int) { self.port = port }

    var atTop: Bool { path == PhoneFiles.storageRoot }

    var shownPath: String {
        guard path.hasPrefix(PhoneFiles.storageRoot) else { return path }
        let rest = path.dropFirst(PhoneFiles.storageRoot.count)
        return ("Phone storage" + rest).replacingOccurrences(of: "/", with: " › ")
    }

    func list(_ target: String) {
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
                    self.filter = ""
                    self.scope = .folder
                    self.entries = entries.sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
                    self.status = entries.isEmpty ? "Empty folder" : "\(entries.count) items"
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

    func open(_ entry: PhoneFiles.Entry) {
        // A search result's name is its path below where the search started.
        let full = (results != nil ? resultsRoot : path) + "/" + entry.name
        if entry.isDir { list(full); return }
        status = "Downloading \(entry.name)…"
        let port = self.port
        transfers.async {
            do {
                let url = try PhoneFiles.pull(port: port, remote: full) { done, total in
                    DispatchQueue.main.async {
                        self.progress = total > 0 ? Double(done) / Double(total) : 1
                        self.status = "Downloading \(entry.name) · \(PhoneFiles.humanSize(done)) of \(PhoneFiles.humanSize(total))"
                    }
                }
                DispatchQueue.main.async {
                    self.progress = nil
                    self.status = "Saved \(url.lastPathComponent) to Downloads"
                    NotificationBridge.post(app: "Bridge", title: "File downloaded", body: url.lastPathComponent)
                }
            } catch {
                DispatchQueue.main.async { self.progress = nil; self.status = "Download failed: \(error.localizedDescription)" }
            }
        }
    }

    func send(_ urls: [URL]) {
        let port = self.port
        for url in urls {
            transfers.async {
                let name = url.lastPathComponent
                do {
                    let reply = try PhoneFiles.push(port: port, url: url) { done, total in
                        DispatchQueue.main.async {
                            self.progress = total > 0 ? Double(done) / Double(total) : 1
                            self.status = "Sending \(name) · \(PhoneFiles.humanSize(done)) of \(PhoneFiles.humanSize(total))"
                        }
                    }
                    DispatchQueue.main.async {
                        self.progress = nil
                        self.status = "\(name): \(reply)"
                        if self.path.hasSuffix("/Download") { self.refresh() }
                    }
                } catch {
                    DispatchQueue.main.async { self.progress = nil; self.status = "\(name): \(error.localizedDescription)" }
                }
            }
        }
    }
}

struct PhoneFilesView: View {
    @ObservedObject var model: PhoneFilesModel

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { model.up() } label: { Label("Up", systemImage: "arrow.up") }
                    .disabled(model.atTop || model.loading)
                // Each step of the path jumps straight to that folder.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(model.crumbs.enumerated()), id: \.offset) { i, crumb in
                            if i > 0 { Text("›").foregroundStyle(.tertiary) }
                            if i == model.crumbs.count - 1 {
                                Text(crumb.0).fontWeight(.medium)
                            } else {
                                Button(crumb.0) { model.list(crumb.1) }
                                    .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                                    .disabled(model.loading)
                            }
                        }
                    }
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(model.loading)
            }
            HStack(spacing: 8) {
                TextField(model.scope == .phone ? "Search the whole phone" : "Search this folder", text: $model.filter)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.search() }
                Picker("", selection: $model.scope) {
                    Text("This Folder").tag(PhoneFilesModel.Scope.folder)
                    Text("Whole Phone").tag(PhoneFilesModel.Scope.phone)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Whole Phone searches all of the phone's storage when you press Return")
            }
            HStack(spacing: 8) {
                Picker("Sort by", selection: $model.sortKey) {
                    ForEach(PhoneFilesModel.SortKey.allCases) { Text($0.title).tag($0) }
                }
                .fixedSize()
                Button {
                    model.ascending.toggle()
                } label: {
                    Label(model.directionTitle, systemImage: model.ascending ? "arrow.up" : "arrow.down")
                }
                Toggle("Folders First", isOn: $model.foldersFirst)
                Spacer()
                if model.searching { ProgressView().controlSize(.small) }
            }
            .controlSize(.small)
            List(model.shownEntries) { entry in
                Button { model.open(entry) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: entry.isDir ? "folder.fill" : "doc")
                            .foregroundStyle(entry.isDir ? Color.accentColor : .secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text((entry.name as NSString).lastPathComponent).lineLimit(1)
                            Text(detail(entry)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: entry.isDir ? "chevron.right" : "arrow.down.circle")
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.loading)
            }
            if let p = model.progress { ProgressView(value: p) }
            HStack {
                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button("Open Downloads") { NSWorkspace.shared.open(PhoneFiles.downloads) }
            }
        }
        .padding(12)
        .frame(minWidth: 380, minHeight: 320)
    }

    private func detail(_ e: PhoneFiles.Entry) -> String {
        let date = e.modified.formatted(date: .abbreviated, time: .shortened)
        let base = e.isDir ? date : "\(PhoneFiles.humanSize(e.size)) · \(date)"
        return model.location(of: e).map { "\(base) · in \($0)" } ?? base
    }
}

/// The window. Files dropped on it go to the phone's Download folder.
final class PhoneFilesWindow: NSWindow {
    let model: PhoneFilesModel
    /// Called when the window closes, so a files-only session can end with it.
    var onClose: (() -> Void)?

    override func close() {
        let handler = onClose
        super.close()
        handler?()
    }

    init(port: Int) {
        model = PhoneFilesModel(port: port)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                   styleMask: [.titled, .closable, .resizable, .miniaturizable],
                   backing: .buffered, defer: false)
        title = "Phone Files"
        isReleasedWhenClosed = false
        let host = DropHostingView(rootView: PhoneFilesView(model: model))
        host.onDrop = { [weak self] urls in self?.model.send(urls) }
        contentView = host
        center()
    }
}

/// NSHostingView that accepts files dragged from Finder.
final class DropHostingView<Content: View>: NSHostingView<Content> {
    var onDrop: (([URL]) -> Void)?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        registerForDraggedTypes([.fileURL])
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("not used") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                        options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let files = urls.filter { !$0.hasDirectoryPath }
        guard !files.isEmpty else { return false }
        onDrop?(files)
        return true
    }
}
