import AppKit
import SwiftUI

/// A sign-in code that arrived in a phone notification (a text or an email).
struct RecentCode: Identifiable, Equatable {
    let id = UUID()
    let code: String
    /// Who it's for, as the phone worked it out: "Google", "HBL", or the app.
    let from: String
    /// The app it came through: "Messages", "Gmail".
    let app: String
    let at: Date
}

/// One account in Google Authenticator, as the phone read it.
struct AuthCode: Identifiable, Equatable {
    var id: String { name }
    /// Authenticator's label, usually "Issuer: account".
    let name: String
    let code: String

    var issuer: String { name.components(separatedBy: ": ").first ?? name }
    var account: String {
        guard let r = name.range(of: ": ") else { return "" }
        return String(name[r.upperBound...])
    }
}

/// Codes from the phone, for the menu's card and the Codes window. Only fed
/// when the phone's "Share codes with computers" is on: the phone sends
/// nothing code-shaped otherwise.
@MainActor
final class PhoneCodes: ObservableObject {
    static let shared = PhoneCodes()

    /// How long a code from a text or email stays in Recent.
    static let recentLifetime: TimeInterval = 10 * 60

    @Published private(set) var recent: [RecentCode] = []
    /// The phone's "Share codes with computers", from its status.
    @Published var sharing = false
    @Published private(set) var accounts: [AuthCode] = []

    enum Load: Equatable { case idle, loading, ready, failed(String) }
    @Published private(set) var load: Load = .idle
    @Published var search = ""
    /// The code just copied, so its button can say "Copied" for a moment.
    @Published private(set) var justCopied: String?

    /// Asks the phone for Authenticator's codes; false if it can't be reached.
    /// Set by BridgeController, which knows the transports.
    var request: (() -> Bool)?

    /// The phone's clock when it read the codes, and ours when they arrived:
    /// the countdown runs on the phone's clock, so a Mac clock that's off by
    /// a few seconds can't make a code look valid when it isn't.
    private var phoneMillis: Double = 0
    private var receivedAt = Date()
    private var loadTimeout: Timer?
    private var pruner: Timer?
    private var windowOpen = false

    private init() {}

    // MARK: - Recent (texts and email)

    func addRecent(code: String, from: String, app: String) {
        recent.removeAll { $0.code == code }
        recent.insert(RecentCode(code: code, from: from.isEmpty ? app : from, app: app, at: Date()), at: 0)
        if recent.count > 8 { recent.removeLast(recent.count - 8) }
        startPruner()
    }

    /// The newest code, while it's fresh enough to be the one you're waiting for.
    var latest: RecentCode? {
        recent.first.flatMap { Date().timeIntervalSince($0.at) < Self.recentLifetime ? $0 : nil }
    }

    private func startPruner() {
        guard pruner == nil else { return }
        pruner = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                let fresh = self.recent.filter { Date().timeIntervalSince($0.at) < Self.recentLifetime }
                if fresh != self.recent { self.recent = fresh }
                if fresh.isEmpty { self.pruner?.invalidate(); self.pruner = nil }
            }
        }
    }

    // MARK: - Authenticator

    var shownAccounts: [AuthCode] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? accounts : accounts.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    /// Seconds left on the codes on screen (they all share Authenticator's 30-second step).
    func secondsLeft(at now: Date = Date()) -> Int {
        let phoneNow = phoneMillis + now.timeIntervalSince(receivedAt) * 1000
        return 30 - Int((phoneNow / 1000).truncatingRemainder(dividingBy: 30))
    }

    /// The codes on screen belong to a 30-second step that has passed.
    func isStale(at now: Date = Date()) -> Bool {
        guard phoneMillis > 0 else { return true }
        let phoneNow = phoneMillis + now.timeIntervalSince(receivedAt) * 1000
        return Int(phoneNow / 30_000) != Int(phoneMillis / 30_000)
    }

    func refresh() {
        guard load != .loading else { return }
        guard sharing else { load = .failed("off"); return }
        load = .loading
        guard request?() == true else { load = .failed("unreachable"); return }
        loadTimeout?.invalidate()
        loadTimeout = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            Task { @MainActor in
                if self?.load == .loading { self?.load = .failed("timeout") }
            }
        }
    }

    /// The phone's answer: "ok <ms>\naccount\tcode…" or "err <why>".
    func receive(_ text: String) {
        loadTimeout?.invalidate()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let first = lines.first, first.hasPrefix("ok ") else {
            let why = lines.first.map { $0.hasPrefix("err ") ? String($0.dropFirst(4)) : "failed" } ?? "failed"
            if why == "off" { sharing = false }
            load = .failed(why)
            return
        }
        phoneMillis = Double(first.dropFirst(3).trimmingCharacters(in: .whitespaces)) ?? Date().timeIntervalSince1970 * 1000
        receivedAt = Date()
        accounts = lines.dropFirst().compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            return parts.count == 2 ? AuthCode(name: parts[0], code: parts[1]) : nil
        }
        load = .ready
    }

    static func describe(_ why: String) -> String {
        switch why {
        case "off": return "Turn on “Share codes with computers” in Bridge on your phone, under Banking and security."
        case "helper": return "The phone’s helper isn’t running. Turn on Keep Ready on the phone, or mirror it once."
        case "noapp": return "Google Authenticator isn’t installed on the phone."
        case "nocodes": return "Authenticator didn’t show any codes. If it has its own screen lock, Bridge can’t read it."
        case "unreachable": return "The phone isn’t nearby. Codes come over Bluetooth, or over the tunnel while it’s on."
        case "timeout": return "The phone didn’t answer."
        default: return "Couldn’t read Authenticator on the phone."
        }
    }

    // MARK: - Copying

    /// Puts the code on the clipboard, and takes it off again after a minute
    /// if nothing else has been copied since.
    func copy(_ code: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(code, forType: .string)
        let count = pb.changeCount
        justCopied = code
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if self?.justCopied == code { self?.justCopied = nil }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        }
    }

    // MARK: - The window

    func windowOpened() {
        windowOpen = true
        if load != .loading && (load != .ready || isStale()) { refresh() }
    }

    func windowClosed() { windowOpen = false }

    /// Called every second by the open window: fetch the next set when the step rolls over.
    func tick() {
        if windowOpen, load == .ready, isStale() { refresh() }
    }
}

/// "482913" → "482 913", the way Authenticator shows it.
func spacedCode(_ code: String) -> String {
    guard code.count >= 6 else { return code }
    let mid = code.index(code.startIndex, offsetBy: code.count / 2)
    return code[..<mid] + " " + code[mid...]
}

// MARK: - Codes window

/// Drives the countdown: one tick a second while the window is open.
private final class Clock: ObservableObject {
    @Published var now = Date()
    private var timer: Timer?
    func start(_ onTick: @escaping () -> Void) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.now = Date()
            onTick()
        }
    }
    func stop() { timer?.invalidate(); timer = nil }
}

struct CodesView: View {
    @ObservedObject var codes = PhoneCodes.shared
    @StateObject private var clock = Clock()

    var body: some View {
        Form {
            Section {
                if codes.recent.isEmpty {
                    Text(codes.sharing ? "Codes from texts and email show up here for 10 minutes."
                                       : "Turn on “Share codes with computers” on your phone to see codes from texts and email here.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(codes.recent) { c in
                        CodeRow(title: c.from, detail: "\(c.app) · \(ago(c.at))", code: c.code,
                                symbol: c.app.localizedCaseInsensitiveContains("mail") ? "envelope" : "message",
                                secondsLeft: nil)
                    }
                }
            } header: { Text("Recent") }

            Section {
                TextField("Search", text: $codes.search)
                    .textFieldStyle(.roundedBorder)
                switch codes.load {
                case .loading where codes.accounts.isEmpty, .idle:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading Authenticator on the phone…").foregroundStyle(.secondary)
                    }
                case .failed(let why) where codes.accounts.isEmpty || why == "off":
                    VStack(alignment: .leading, spacing: 8) {
                        Text(PhoneCodes.describe(why)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if why != "off" { Button("Try Again") { codes.refresh() } }
                    }
                default:
                    let left = codes.secondsLeft(at: clock.now)
                    let stale = codes.isStale(at: clock.now)
                    ForEach(codes.shownAccounts) { a in
                        CodeRow(title: a.issuer, detail: a.account, code: a.code, symbol: nil,
                                secondsLeft: stale ? 0 : left)
                            .opacity(stale ? 0.45 : 1)
                    }
                    if codes.shownAccounts.isEmpty {
                        Text("No account matches “\(codes.search)”").foregroundStyle(.secondary)
                    }
                }
            } header: {
                HStack {
                    Text("Authenticator")
                    Spacer()
                    if codes.load == .loading && !codes.accounts.isEmpty {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("read from your phone").font(.caption).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 360, minHeight: 420)
        .onAppear {
            codes.windowOpened()
            clock.start { Task { @MainActor in PhoneCodes.shared.tick() } }
        }
        .onDisappear { clock.stop(); codes.windowClosed() }
    }

    private func ago(_ date: Date) -> String {
        let s = Int(clock.now.timeIntervalSince(date))
        return s < 60 ? "now" : "\(s / 60) min ago"
    }
}

/// A code with its Copy button and, for Authenticator, the seconds it has left.
struct CodeRow: View {
    @ObservedObject var codes = PhoneCodes.shared
    let title: String
    let detail: String
    let code: String
    let symbol: String?
    let secondsLeft: Int?

    var body: some View {
        HStack(spacing: 10) {
            if let symbol = symbol {
                Image(systemName: symbol).foregroundStyle(Color.accentColor).frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(spacedCode(code))
                .font(.system(size: 15, weight: .medium).monospacedDigit())
                .textSelection(.enabled)
            if let left = secondsLeft { Countdown(seconds: left) }
            Button(codes.justCopied == code ? "Copied" : "Copy") { codes.copy(code) }
                .controlSize(.small)
                .disabled(secondsLeft == 0)
        }
    }
}

/// The ring Authenticator uses: how much of the 30 seconds is left.
struct Countdown: View {
    let seconds: Int
    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.15), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: CGFloat(seconds) / 30)
                .stroke(seconds <= 5 ? Color.red : Color.accentColor,
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 1), value: seconds)
        }
        .frame(width: 16, height: 16)
        .help("\(seconds) seconds left")
    }
}

final class CodesWindow: NSWindow {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 560),
                   styleMask: [.titled, .closable, .resizable, .miniaturizable],
                   backing: .buffered, defer: false)
        title = "Codes"
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: CodesView())
        center()
    }

    func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        PhoneCodes.shared.windowOpened()
    }

    override func close() {
        PhoneCodes.shared.windowClosed()
        super.close()
    }
}
