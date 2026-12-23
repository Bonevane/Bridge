import AppKit
import SwiftUI

// The rows of Settings that have a state of their own: this Mac's update, the
// phone app's update, and how the phone is doing.

private func megabytes(_ bytes: Int64) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }

/// Something under way or gone wrong: a line of text, a spinner or a bar, and buttons.
private struct StepRow<Buttons: View>: View {
    let text: String
    var fraction: Double?
    var spinning = false, problem = false
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let fraction = fraction { ProgressView(value: min(1, max(0, fraction))) }
            HStack(spacing: 8) {
                if problem { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
                if spinning { ProgressView().controlSize(.small) }
                Text(text).font(.system(size: 11).monospacedDigit()).foregroundStyle(problem ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                buttons
            }
        }
    }
}

struct MacUpdateRows: View {
    @ObservedObject var updater: MacUpdater

    var body: some View {
        switch updater.state {
        case .idle, .upToDate, .checking:
            LabeledContent {
                HStack {
                    if updater.state == .checking { ProgressView().controlSize(.small) }
                    else if updater.lastChecked != nil { Text("Up to date") }
                    Button("Check") { updater.check(manual: true) }.disabled(updater.state == .checking)
                }
            } label: { RowText("Bridge \(MacUpdater.currentVersion)", checked) }
        case .available(let r):
            version(r) { Button("Download") { updater.download() } }
            notes(r)
        case .downloading(let r, let done, let total, let rate):
            version(r) { EmptyView() }
            StepRow(text: "\(megabytes(done)) of \(megabytes(total))" + (rate > 0 ? " · \(megabytes(rate))/s" : ""),
                    fraction: Double(done) / Double(max(total, 1))) {
                Button("Pause") { updater.pause() }
                Button("Cancel") { updater.cancel() }
            }
        case .paused(let r, let done, let total, let reason):
            version(r) { EmptyView() }
            StepRow(text: reason ?? "Paused at \(megabytes(done)) of \(megabytes(total))",
                    fraction: Double(done) / Double(max(total, 1))) {
                Button("Resume") { updater.download() }
                Button("Cancel") { updater.cancel() }
            }
        case .verifying(let r):
            version(r) { EmptyView() }
            StepRow(text: "Checking the download…", spinning: true) { EmptyView() }
        case .ready(let r):
            version(r) { Button("Install and Relaunch") { updater.install() }.disabled(updater.installBlocker != nil) }
            if let blocker = updater.installBlocker { StepRow(text: blocker, problem: true) { EmptyView() } }
            notes(r)
        case .installing(let r):
            version(r) { EmptyView() }
            StepRow(text: "Installing. Bridge opens again by itself.", spinning: true) { EmptyView() }
        case .failed(let message, let r):
            if let r = r { version(r) { EmptyView() } }
            StepRow(text: message, problem: true) {
                if r != nil {
                    Button("Get It from GitHub") { updater.revealDownload() }
                    Button("Try Again") { updater.download() }
                } else {
                    Button("Try Again") { updater.check(manual: true) }
                }
            }
        }
    }

    private var checked: String? {
        guard let date = updater.lastChecked else { return "Not checked yet" }
        // "in 0 seconds" otherwise.
        if Date().timeIntervalSince(date) < 60 { return "Checked just now" }
        return "Checked " + RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }

    private func version<B: View>(_ r: MacUpdater.Release, @ViewBuilder button: () -> B) -> some View {
        LabeledContent { button() } label: { RowText("Bridge \(r.version)", "You have \(MacUpdater.currentVersion)") }
    }

    /// The release notes, as GitHub's Markdown, folded away by default.
    @ViewBuilder private func notes(_ r: MacUpdater.Release) -> some View {
        if !r.notes.isEmpty {
            DisclosureGroup("What's new") {
                ScrollView {
                    Text((try? AttributedString(markdown: r.notes,
                            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(r.notes))
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 170)
            }
        }
    }
}

struct PhoneUpdateRows: View {
    @ObservedObject var bridge: BridgeController

    var body: some View {
        if let info = bridge.phoneUpdateInfo {
            LabeledContent {
                if info.stage == "avail" { Button("Update") { bridge.phoneUpdateCommand("install") }.disabled(!bridge.bluetoothLinked) }
            } label: { RowText("Phone app \(info.version)", bridge.phoneVersion.isEmpty ? nil : "It has \(bridge.phoneVersion)") }
            let percent = info.percent ?? 0
            switch info.stage {
            case "avail": EmptyView()
            case "dl":
                StepRow(text: "Downloading on the phone · \(percent)%", fraction: Double(percent) / 100) {
                    Button("Pause") { bridge.phoneUpdateCommand("pause") }
                    Button("Cancel") { bridge.phoneUpdateCommand("cancel") }
                }
            case "paused":
                StepRow(text: "Paused on the phone at \(percent)%", fraction: Double(percent) / 100) {
                    Button("Resume") { bridge.phoneUpdateCommand("install") }
                    Button("Cancel") { bridge.phoneUpdateCommand("cancel") }
                }
            case "verify": StepRow(text: "The phone is checking the download…", spinning: true) { EmptyView() }
            case "perm": StepRow(text: "Open Bridge on the phone and allow it to install apps.", problem: true) { EmptyView() }
            case "confirm": StepRow(text: "Confirm the install on the phone.") { EmptyView() }
            case "installing": StepRow(text: "Installing on the phone. It reconnects in a moment.", spinning: true) { EmptyView() }
            default:   // failed
                StepRow(text: "It didn't install. Open Bridge on the phone to see why.", problem: true) {
                    Button("Try Again") { bridge.phoneUpdateCommand("install") }.disabled(!bridge.bluetoothLinked)
                }
            }
        } else {
            LabeledContent {
                HStack {
                    if bridge.bluetoothLinked, !bridge.phoneVersion.isEmpty { Text("Up to date") }
                    Button("Check") { bridge.phoneUpdateCommand("check") }.disabled(!bridge.bluetoothLinked)
                }
            } label: {
                RowText(bridge.phoneVersion.isEmpty ? "Phone app" : "Phone app \(bridge.phoneVersion)",
                        bridge.bluetoothLinked ? nil : "Checked while the phone is nearby")
            }
        }
    }
}

/// Settings › Phone: the phone and everything it reports as wrong, each with
/// its fix, and how Bridge's debugging permission on it is doing.
struct PhoneHealthSection: View {
    @ObservedObject var bridge: BridgeController

    var body: some View {
        Section {
            LabeledContent {
                if bridge.bluetoothLinked, bridge.phoneProblems.isEmpty { Text("Everything works").foregroundStyle(.green) }
            } label: { RowText(bridge.phoneName, bridge.statusWord) }
            if bridge.bluetoothLinked {
                ForEach(bridge.phoneProblems) { row($0) }
                LabeledContent {
                    Button("Renew Now") { bridge.renewPhoneKey() }
                        .disabled(bridge.phoneKeyRenew == "busy")
                        .help("Android forgets permissions that go unused. The phone renews this one by itself on Wi-Fi it knows.")
                } label: { RowText("Bridge's permission", keyStatus) }
            }
        }
    }

    private func row(_ p: PhoneIssue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(p.isError ? .red : .yellow)
            RowText(p.title, p.action == .renew ? bridge.keyRenewNote ?? p.detail : p.detail)
            Spacer(minLength: 8)
            switch p.action {
            case .setUpOverUSB:
                Button("Set Up Over USB…") { bridge.openSetup() }.disabled(bridge.isBusy || bridge.isConnected)
            case .renew, .onPhone: EmptyView()          // Renew Now is on the row below
            }
        }
    }

    private var keyStatus: String {
        if let note = bridge.keyRenewNote, bridge.phoneKeyRenew != "ok" { return note }
        if bridge.phoneIssues.contains("keylost") { return "Lost" }
        let expires = bridge.phoneKeyExpiresAt
        if expires <= 0 { return "Doesn't expire" }
        let days = Int((expires - Date().timeIntervalSince1970) / 86_400)
        if days < 0 { return "May have expired" }
        let left = days < 1 ? "Ends today" : "\(days) day\(days == 1 ? "" : "s") left, renews itself on Wi-Fi"
        return bridge.phoneKeyRenew == "ok" ? "Renewed just now. \(left)" : left
    }
}
