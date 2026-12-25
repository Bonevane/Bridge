import Foundation
import SwiftUI

/// "Report a problem": what you typed goes to Bridge's maker (reports/ in the
/// repository), with the versions and, if you leave that on, the end of the
/// log. Only when you click Send.
///
/// And, once per install, that there is one: "mac", Bridge's version and
/// macOS's. No name, no id.
@MainActor
final class Report: ObservableObject {
    static let shared = Report()
    nonisolated private static let server = "https://bridge-reports.fly.dev/report"
    /// Where reports go now, so it can move without an update. [server] is the one we know.
    nonisolated private static let addresses = URL(string: "https://raw.githubusercontent.com/Bonevane/Bridge/main/reports/address.txt")!

    enum State: Equatable { case writing, sending, sent, kept, failed }
    private enum Outcome { case sent, kept, refused }

    @Published var isOpen = false
    @Published var message = ""
    @Published var contact = ""
    @Published var withLog = true
    @Published private(set) var state = State.writing

    /// What goes along by itself; the form shows it.
    var facts: String {
        let bridge = BridgeController.shared, mac = ProcessInfo.processInfo.operatingSystemVersion
        var all = "macOS \(mac.majorVersion).\(mac.minorVersion).\(mac.patchVersion), Bridge \(Bundle.main.shortVersion)"
        if !bridge.phoneModel.isEmpty {
            all += "\n\(bridge.phoneModel)"
            if bridge.phoneSDK > 0 { all += ", Android API \(bridge.phoneSDK)" }
            if !bridge.phoneVersion.isEmpty { all += ", Bridge \(bridge.phoneVersion)" }
        }
        return all
    }

    var isDone: Bool { state == .sent || state == .kept }

    func open() {
        if state != .writing { state = .writing }
        isOpen = true
    }

    func close() {
        if isDone { message = "" }
        isOpen = false
    }

    func send() {
        guard state != .sending else { return }
        state = .sending
        let log = withLog ? (try? String(contentsOf: LogFile.url, encoding: .utf8)) ?? "" : ""
        let body = ["message": String(message.prefix(5000)), "contact": String(contact.prefix(200)),
                    "facts": facts, "log": String(Self.tidy(String(log.suffix(40_000))).suffix(20_000))]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { state = .failed; return }
        Task {
            switch await Self.deliver(data) {
            case .sent: state = .sent
            case .kept: Self.keep(data); state = .kept
            case .refused: state = .failed
            }
        }
    }

    /// Counts the install and sends what couldn't be sent before: now, and then every hour.
    func startRetrying() {
        Task {
            while true {
                await countInstall()
                for file in Self.kept() {
                    let age = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate?.timeIntervalSinceNow ?? 0
                    if age < -30 * 86_400 { try? FileManager.default.removeItem(at: file); continue }
                    guard let data = try? Data(contentsOf: file) else { continue }
                    if await Self.deliver(data) == .kept { break }       // still no way through
                    try? FileManager.default.removeItem(at: file)
                    BridgeController.shared.appendLog("Sent a problem report that was waiting.")
                }
                try? await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
        }
    }

    private func countInstall() async {
        guard !UserDefaults.standard.bool(forKey: "installCounted") else { return }
        let mac = ProcessInfo.processInfo.operatingSystemVersion
        let body = ["app": "mac", "bridge": Bundle.main.shortVersion, "system": "macOS \(mac.majorVersion).\(mac.minorVersion)"]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        if await Self.deliver(data, as: "installed") != .kept { UserDefaults.standard.set(true, forKey: "installCounted") }
    }

    nonisolated private static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Bridge/Reports", isDirectory: true)

    nonisolated private static func kept() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    nonisolated private static func keep(_ data: Data) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for old in kept().dropLast(4) { try? FileManager.default.removeItem(at: old) }
        try? data.write(to: folder.appendingPathComponent("\(Int(Date().timeIntervalSince1970)).json"))
    }

    nonisolated private static func deliver(_ data: Data, as what: String = "report") async -> Outcome {
        var list: [String] = []
        if let (text, _) = try? await URLSession.shared.data(for: URLRequest(url: addresses, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)) {
            list = readAddresses(String(decoding: text, as: UTF8.self))
        }
        if !list.contains(server) { list.append(server) }
        for address in list {
            guard let url = URL(string: address.hasSuffix("/report") ? address.dropLast(6) + what : address) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 30)      // it may have to wake up first
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            guard let (_, response) = try? await URLSession.shared.data(for: request) else { continue }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: return .sent
            case 400, 413: return .refused       // it won't get better by waiting
            default: continue
            }
        }
        return .kept
    }

    nonisolated static func readAddresses(_ text: String) -> [String] {
        Array(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("https://") && !$0.contains(" ") }.prefix(3))
    }

    /// The log without what's nobody's business: keys, tickets, serial numbers,
    /// email addresses and your account's name.
    nonisolated static func tidy(_ log: String) -> String {
        [("endpoint[a-z0-9]{20,}", "endpoint…"), ("\\b[0-9a-fA-F]{32,}\\b", "…"),
         ("(Setting up .*) \\([^)]+\\)", "$1"), ("[\\w.+-]+@[\\w-]+\\.[\\w.]+", "(email)"), ("/Users/[^/\\s]+", "~")]
            .reduce(log) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .regularExpression) }
    }
}

struct ReportView: View {
    @ObservedObject var report: Report

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Report a Problem").font(.system(size: 17, weight: .bold))
            if report.isDone {
                Label(report.state == .sent ? "Sent, thank you." : "Saved. Bridge sends it when it can.", systemImage: "checkmark.circle.fill").symbolRenderingMode(.multicolor)
                if !report.contact.isEmpty { Text("You may get a reply.").foregroundStyle(.secondary) }
            } else {
                form.disabled(report.state == .sending)
            }
            HStack {
                if report.state == .failed { Text("Couldn't send it. Try a shorter text.").font(.system(size: 12)).foregroundStyle(.red) }
                Spacer()
                if report.isDone {
                    Button("Done") { report.close() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { report.close() }.keyboardShortcut(.cancelAction)
                    Button(report.state == .sending ? "Sending…" : "Send") { report.send() }.keyboardShortcut(.defaultAction)
                        .disabled(report.state == .sending || report.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What went wrong?")
            TextEditor(text: $report.message)
                .font(.system(size: 13)).scrollContentBackground(.hidden).padding(6).frame(height: 120)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
        }
        TextField("Email or username, for a reply (optional)", text: $report.contact).textFieldStyle(.roundedBorder)
        Toggle(isOn: $report.withLog) { RowText("Include the activity log", "May contain names of apps, files and devices") }
        VStack(alignment: .leading, spacing: 1) {
            Text("Also sent").font(.system(size: 11, weight: .semibold))
            Text(report.facts).font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
    }
}
