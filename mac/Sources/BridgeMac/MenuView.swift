import AppKit
import SwiftUI

/// The panel that drops from the menu-bar icon.
///
/// It answers three questions in order, because that's the order you ask them:
/// is my phone reachable, what works right now, and what can I do about it.
/// Everything else is in Settings.
struct MenuView: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var updater = MacUpdater.shared
    @ObservedObject var codes = PhoneCodes.shared
    // `openSettings` needs macOS 14; the selector works everywhere Bridge runs.

    var body: some View {
        GlassGroup(spacing: 14) {
            VStack(spacing: 10) {
                header.zIndex(1)   // its hover labels hang over the card below
                connection
                // Only what breaks something (or is about to); the rest is in Settings › Phone.
                if bridge.bluetoothLinked, let problem = bridge.phoneProblems.first(where: { $0.worthNotifying }) { attention(problem) }
                if let code = codes.latest { codeCard(code) }
                primaryButton
                if !bridge.media.isEmpty { NowPlayingCard(bridge: bridge) }
                capabilities
                actions
                logSection
            }
            .padding(12)
        }
        .frame(width: 300)
        // The panel's own backdrop. SwiftUI's menu-bar window is square, so the
        // shape is drawn here and the window left transparent behind it. This is
        // the one glass layer: `.regularMaterial` read as a plain blur and looked
        // nothing like the system's own menu-bar panels.
        .glassPanel(cornerRadius: 13)
        .onAppear { bridge.refreshPhoneStatus() }
    }

    // MARK: - Header

    /// "Bridge" on the left; on the right, while the phone is linked, its
    /// name, the mode chosen on it, its network and its battery.
    private var header: some View {
        ZStack {
            HStack(spacing: 7) {
                Text("Bridge")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                if bridge.bluetoothLinked, bridge.phoneBattery != nil { phoneLine }
                Button(action: bridge.refreshBluetooth) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(bridge.refreshing ? 360 : 0))
                        .animation(bridge.refreshing ? .linear(duration: 0.6).repeatForever(autoreverses: false) : .default,
                                   value: bridge.refreshing)
                }
                .buttonStyle(.plain)
                .hoverHint("Reconnect to the phone")
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// How the phone is reachable at the moment: the one line worth reading first.
    private var connection: some View {
        HStack(spacing: 11) {
            ZStack {
                Circle()
                    .fill(reach.tint.opacity(0.18))
                    .frame(width: 34, height: 34)
                Image(systemName: reach.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(reach.tint)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(reach.title)
                    .font(.system(size: 13, weight: .semibold))
                Text(reach.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if case .working = bridge.phase {
                ProgressView().controlSize(.small)
            } else if bridge.bluetoothState == .searching && !bridge.isConnected {
                // Hunting for the phone: say so, rather than looking idle.
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .innerCard(tint: reach.tint == .secondary ? nil : reach.tint)
    }

    /// The phone at a glance: name, mode (icon, name on hover), network, battery.
    private var phoneLine: some View {
        HStack(spacing: 6) {
            if !bridge.phoneModel.isEmpty {
                Text(bridge.phoneModel).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            modeIcon
            if let net = networkLabel {
                Image(systemName: net.1).font(.system(size: 11)).foregroundStyle(.secondary).hoverHint(net.0)
            }
            if let battery = bridge.phoneBattery {
                HStack(spacing: 2) {
                    Image(systemName: bridge.phoneCharging ? "battery.100percent.bolt" : batterySymbol(battery))
                    Text("\(battery)%")
                }
                .font(.system(size: 11))
                .foregroundStyle(battery < 20 && !bridge.phoneCharging ? Color.orange : bridge.phoneCharging ? Color.green : Color.secondary)
                .hoverHint(bridge.phoneCharging ? "Charging" : "Battery")
            }
        }
    }

    /// Nearby (Bluetooth) or Anywhere (globe). Hover for the name.
    @ViewBuilder private var modeIcon: some View {
        switch bridge.phoneMode {
        case "anywhere":
            Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(Color.accentColor).hoverHint("Anywhere mode")
        case "nearby":
            BluetoothGlyph().stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                .frame(width: 7, height: 11).hoverHint("Nearby mode")
        default:
            EmptyView()
        }
    }

    private func batterySymbol(_ level: Int) -> String {
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private var networkLabel: (String, String)? {
        switch bridge.phoneNetwork {
        case "wifi": return ("Wi-Fi", "wifi")
        case "cell": return ("Mobile", "antenna.radiowaves.left.and.right")
        case "none": return ("Offline", "wifi.slash")
        default: return nil
        }
    }

    /// The phone's worst problem, with the one thing that fixes it. Sits
    /// under the connection card in the same style, tinted by how bad it is.
    private func attention(_ problem: PhoneIssue) -> some View {
        let tint: Color = problem.isError ? .red : .orange
        let others = bridge.phoneProblems.count - 1   // every other problem, minor ones included
        return HStack(alignment: .top, spacing: 11) {
            ZStack {
                Circle().fill(tint.opacity(0.18)).frame(width: 34, height: 34)
                Image(systemName: problem.isError ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(problem.title)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(problem.action == .renew ? bridge.keyRenewNote ?? problem.detail : problem.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    switch problem.action {
                    case .setUpOverUSB:
                        Button("Set Up Over USB…") { bridge.setUpOverUSB() }
                            .glassButton().controlSize(.small)
                            .disabled(bridge.isBusy || bridge.isConnected)
                    case .renew:
                        Button("Renew Now") { bridge.renewPhoneKey() }
                            .glassButton().controlSize(.small)
                            .disabled(bridge.phoneKeyRenew == "busy")
                    case .onPhone:
                        EmptyView()
                    }
                    if others > 0 {
                        Button(others == 1 ? "1 more…" : "\(others) more…") { openSettings(tab: "phone") }
                            .buttonStyle(.link).font(.system(size: 11))
                    }
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .innerCard(tint: tint)
    }

    /// A sign-in code that just arrived on the phone, one click from the clipboard.
    private func codeCard(_ c: RecentCode) -> some View {
        HStack(spacing: 11) {
            ZStack {
                Circle().fill(Color.accentColor.opacity(0.18)).frame(width: 34, height: 34)
                Image(systemName: c.app.localizedCaseInsensitiveContains("mail") ? "envelope.fill" : "message.fill")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("\(c.from) code").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Text(spacedCode(c.code)).font(.system(size: 18, weight: .semibold).monospacedDigit())
            }
            Spacer(minLength: 0)
            Button(codes.justCopied == c.code ? "Copied" : "Copy") { codes.copy(c.code) }
                .glassButton().controlSize(.small)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .innerCard(tint: .accentColor)
        .help("From \(c.app)")
    }

    private func openSettings(tab: String) {
        bridge.settingsTab = tab
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        openSettingsWindow()
    }

    private var primaryButton: some View {
        Button {
            if bridge.isConnected || bridge.isBusy {
                bridge.disconnect()
            } else if !bridge.isPaired {
                bridge.setUpOverUSB()
            } else {
                bridge.connect()
            }
        } label: {
            Text(bridge.isConnected || bridge.isBusy ? "Disconnect"
                 : bridge.isPaired ? "Mirror Phone" : "Set Up Over USB…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
        }
        .glassProminentButton()
        .controlSize(.large)
        .keyboardShortcut(.return, modifiers: [])
    }

    // MARK: - What works

    private var capabilities: some View {
        VStack(spacing: 0) {
            CapabilityRow(icon: "iphone.badge.play", name: "Screen", state: bridge.screenCapability)
            Divider().padding(.leading, 34)
            CapabilityRow(icon: "bell.badge", name: "Notifications", state: bridge.notificationCapability)
            Divider().padding(.leading, 34)
            CapabilityRow(icon: "doc.on.clipboard", name: "Clipboard", state: bridge.clipboardCapability)
        }
        .padding(.vertical, 3)
        .innerCard()
    }

    private var actions: some View {
        VStack(spacing: 1) {
            MenuRow("Pause Phone for Banking", systemImage: "pause.circle",
                    help: "Turns the phone's USB debugging off for 15 minutes") {
                bridge.sendCommand("PAUSE 15", label: "Pausing the phone…")
            }
            .disabled(bridge.isBusy)

            if bridge.bluetoothLinked {
                MenuRow(bridge.phoneTunnelOn ? "Turn Phone Tunnel Off" : "Turn Phone Tunnel On",
                        systemImage: bridge.phoneTunnelOn ? "globe.badge.chevron.backward" : "globe",
                        help: "Switches the phone's internet tunnel over Bluetooth") {
                    bridge.togglePhoneTunnel()
                }
            }

            if bridge.isPaired {
                MenuRow("Phone Files…", systemImage: "folder",
                        help: "Browse the phone's storage and download files; drop files on the window to send them. Works without mirroring.") {
                    bridge.openPhoneFiles()
                }
                .disabled(bridge.isBusy)
            }

            if bridge.isPaired {
                MenuRow("Codes…", systemImage: "lock.shield",
                        help: "Sign-in codes from the phone's texts and email, and its Authenticator codes") {
                    bridge.openCodes()
                }
            }

            MenuRow("Set Up Over USB…", systemImage: "cable.connector",
                    help: "Pair a phone that's plugged in") {
                bridge.setUpOverUSB()
            }
            .disabled(bridge.isBusy || bridge.isConnected)

            // Updates, for this Mac and for the phone app, open the Updates
            // tab where the progress and the details are.
            if let r = updater.release {
                MenuRow(updateRowTitle(r), systemImage: "arrow.down.circle",
                        help: "Opens Settings › Updates") {
                    openSettings(tab: "updates")
                }
            }
            if let phone = bridge.phoneUpdateInfo, phone.stage != "failed" {
                MenuRow(phone.stage == "avail" ? "Update Phone App to \(phone.version)…" : "Phone App Updating…",
                        systemImage: "iphone.and.arrow.forward",
                        help: "Opens Settings › Updates") {
                    openSettings(tab: "updates")
                }
            }

            MenuRow("Settings…", systemImage: "gearshape", shortcut: "⌘,") {
                openSettings(tab: bridge.settingsTab)
            }

            Divider().padding(.horizontal, 9).padding(.vertical, 2)

            MenuRow("Quit Bridge", systemImage: "power", shortcut: "⌘Q") {
                bridge.stopProcessesNow()
                NSApp.terminate(nil)
            }
        }
        .padding(.vertical, 4)
        .innerCard()
    }

    private var logSection: some View {
        DisclosureGroup(isExpanded: $bridge.showLog) {
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    Text(bridge.log.suffix(150).joined(separator: "\n"))
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 140)
                HStack {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(bridge.log.joined(separator: "\n"), forType: .string)
                    }
                    .glassButton()
                    .controlSize(.small)
                    // The panel is too small to read a long log in; hand the
                    // whole thing to TextEdit instead.
                    Button("Open Full Log") {
                        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Bridge.log")
                        try? bridge.log.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
                        NSWorkspace.shared.open(url)
                    }
                    .glassButton()
                    .controlSize(.small)
                }
            }
            .padding(.top, 6)
        } label: {
            Label("Activity Log", systemImage: "text.alignleft")
                .font(.system(size: 12))
        }
        .padding(.horizontal, 4)
    }

    private func updateRowTitle(_ r: MacUpdater.Release) -> String {
        switch updater.state {
        case .downloading(_, let done, let total, _):
            return "Downloading Bridge \(r.version) · \(total > 0 ? Int(done * 100 / total) : 0)%"
        case .ready: return "Install Bridge \(r.version)…"
        case .failed: return "Bridge \(r.version): Update Didn't Finish…"
        default: return "Update Bridge to \(r.version)…"
        }
    }

    // MARK: - How the phone is reachable

    private struct Reach {
        let title: String
        let detail: String
        let symbol: String
        let tint: Color
    }

    private var reach: Reach {
        if !bridge.isPaired, bridge.phase == .idle {
            return Reach(title: "Pair your phone first",
                         detail: "Install Bridge on the phone, turn on USB debugging, plug it in, then click Set Up Over USB below.",
                         symbol: "cable.connector", tint: .blue)
        }
        if case .failed(let message) = bridge.phase {
            return Reach(title: "Couldn't connect", detail: message,
                         symbol: "exclamationmark.triangle.fill", tint: .red)
        }
        if case .working(let step) = bridge.phase {
            return Reach(title: "Connecting", detail: step,
                         symbol: "iphone.radiowaves.left.and.right", tint: .orange)
        }
        if bridge.isConnected {
            return Reach(title: "Mirroring", detail: "Screen, audio and clipboard are live",
                         symbol: "checkmark.circle.fill", tint: .green)
        }
        if bridge.filesSession {
            return Reach(title: "Connected for files",
                         detail: "The tunnel and the phone's helper are up for Phone Files. Closing that window ends it.",
                         symbol: "folder.fill", tint: .green)
        }
        if bridge.phonePausedForBanking {
            return Reach(title: "Phone paused", detail: "USB debugging off for banking apps",
                         symbol: "pause.circle.fill", tint: .orange)
        }
        if bridge.bluetoothLinked {
            return Reach(title: "Phone nearby",
                         detail: bridge.phoneTunnelOn
                            ? "Bluetooth linked, and reachable from anywhere"
                            : "Bluetooth linked · Mirror wakes the tunnel",
                         symbol: "dot.radiowaves.left.and.right", tint: .green)
        }
        switch bridge.bluetoothState {
        case .searching:
            return Reach(title: "Looking for your phone",
                         detail: "Searching over Bluetooth. Mirroring still works if its tunnel is on.",
                         symbol: "dot.radiowaves.forward", tint: .secondary)
        case .unauthorized:
            return Reach(title: "Bluetooth not allowed",
                         detail: "Allow Bridge to use Bluetooth in System Settings › Privacy & Security.",
                         symbol: "exclamationmark.triangle.fill", tint: .orange)
        case .off:
            return bridge.useBluetooth
                ? Reach(title: "Bluetooth is off",
                        detail: "Turn Bluetooth on in Control Center for notifications and clipboard. Mirroring still works if the phone's tunnel is on.",
                        symbol: "exclamationmark.triangle.fill", tint: .orange)
                : Reach(title: "Phone not nearby",
                        detail: "Bluetooth is switched off in Bridge's settings.",
                        symbol: "iphone.slash", tint: .secondary)
        case .linked:
            break   // handled above
        }
        return Reach(title: "Phone not nearby",
                     detail: "Out of Bluetooth range. Mirroring still works if its tunnel is on.",
                     symbol: "iphone.slash", tint: .secondary)
    }
}

private extension View {
    /// A card sitting *on* the panel's glass. Deliberately not glass itself:
    /// stacking glass on glass turns both to mud.
    func innerCard(tint: Color? = nil) -> some View {
        background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tint?.opacity(0.16) ?? Color.primary.opacity(0.06))
        )
    }
}

/// One line of "what works right now", with the reason underneath.
private struct CapabilityRow: View {
    let icon: String
    let name: String
    let state: BridgeController.Capability

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 17)
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(.system(size: 12, weight: .medium))
                Text(state.detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Image(systemName: state.symbol)
                .font(.system(size: 12))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var tint: Color {
        switch state {
        case .working: return .green
        case .limited: return .orange
        case .off: return .secondary.opacity(0.6)
        }
    }
}

/// One action in the panel, highlighted under the pointer like a system menu.
private struct MenuRow: View {
    let title: String
    let systemImage: String
    var shortcut: String?
    var help: String?
    let action: () -> Void

    // `@State` is a compiler macro the Command Line Tools can't expand (no Xcode),
    // so hover tracking uses a small observable object instead.
    @StateObject private var hover = HoverState()
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, systemImage: String, shortcut: String? = nil,
         help: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.shortcut = shortcut
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 12))
                    .frame(width: 17)
                Text(title).font(.system(size: 12))
                Spacer(minLength: 6)
                if let shortcut = shortcut {
                    Text(shortcut).foregroundStyle(.tertiary).font(.system(size: 11))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(hover.inside && isEnabled ? 0.85 : 0))
                .padding(.horizontal, 5)
        )
        .foregroundStyle(hover.inside && isEnabled ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .onHover { hover.inside = $0 }
        .help(help ?? "")
    }
}

private final class HoverState: ObservableObject {
    @Published var inside = false
}

/// Opens the Settings scene. The SwiftUI environment action for this is macOS 14
/// and later, so this goes through the app's own menu action, which AppKit has
/// always had (and whose selector was renamed in macOS 13).
private func openSettingsWindow() {
    let selectors = ["showSettingsWindow:", "showPreferencesWindow:"]
    for name in selectors {
        let selector = Selector((name))
        if NSApp.sendAction(selector, to: nil, from: nil) { return }
    }
}


// MARK: - Now Playing

/// Drag state for the seek bar. `@StateObject`, not `@State`: the Command
/// Line Tools can't expand the `@State` macro (see CLAUDE.md).
private final class ScrubState: ObservableObject {
    @Published var fraction: Double?
}

/// What the phone is playing: the cover, title, artist and app, a seek bar
/// you can drag, and previous / play-pause / next.
struct NowPlayingCard: View {
    @ObservedObject var bridge: BridgeController
    @StateObject private var scrub = ScrubState()

    private var m: [String: String] { bridge.media }
    private var playing: Bool { m["state"] == "playing" }
    private var duration: Double { Double(m["dur"] ?? "") ?? 0 }

    /// The phone sends the position only when something changes; between
    /// updates the clock runs here, from when the update arrived.
    private func position(at now: Date) -> Double {
        let pos = Double(m["pos"] ?? "") ?? 0
        let moved = playing ? now.timeIntervalSince(bridge.mediaReceivedAt) * 1000 : 0
        return duration > 0 ? min(pos + moved, duration) : pos + moved
    }

    var body: some View {
        HStack(spacing: 10) {
            cover
            VStack(alignment: .leading, spacing: 2) {
                Text(m["title"] ?? "").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text([m["artist"], m["app"]].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                if duration > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        seekBar(position: position(at: context.date))
                    }
                    .padding(.top, 3)
                }
            }
            Spacer(minLength: 0)
            controls
        }
        .padding(10)
        .innerCard()
    }

    private var cover: some View {
        Group {
            if let art = bridge.mediaArt {
                Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note").font(.system(size: 18)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.15))
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func seekBar(position: Double) -> some View {
        let shown = scrub.fraction ?? (duration > 0 ? position / duration : 0)
        return VStack(spacing: 2) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    Capsule().fill(Color.accentColor).frame(width: max(3, geo.size.width * shown))
                }
                .frame(height: scrub.fraction == nil ? 3 : 5)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in scrub.fraction = min(max(v.location.x / geo.size.width, 0), 1) }
                    .onEnded { v in
                        let f = min(max(v.location.x / geo.size.width, 0), 1)
                        bridge.mediaCommand("seek \(Int(f * duration))")
                        scrub.fraction = nil
                    })
            }
            .frame(height: 10)
            HStack {
                Text(clock(shown * duration))
                Spacer()
                Text(clock(duration))
            }
            .font(.system(size: 9).monospacedDigit()).foregroundStyle(.tertiary)
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button { bridge.mediaCommand("prev") } label: { Image(systemName: "backward.fill") }
            Button { bridge.mediaCommand("toggle") } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 16))
            }
            Button { bridge.mediaCommand("next") } label: { Image(systemName: "forward.fill") }
        }
        .font(.system(size: 12))
        .buttonStyle(.plain)
    }

    private func clock(_ ms: Double) -> String {
        let s = Int(ms / 1000)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The Bluetooth rune, which SF Symbols doesn't have.
struct BluetoothGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let x0 = r.minX, x1 = r.maxX, mx = r.midX
        p.move(to: CGPoint(x: x0, y: r.minY + r.height * 0.27))
        p.addLine(to: CGPoint(x: x1, y: r.minY + r.height * 0.73))
        p.addLine(to: CGPoint(x: mx, y: r.maxY))
        p.addLine(to: CGPoint(x: mx, y: r.minY))
        p.addLine(to: CGPoint(x: x1, y: r.minY + r.height * 0.27))
        p.addLine(to: CGPoint(x: x0, y: r.minY + r.height * 0.73))
        return p
    }
}

// MARK: - Hover labels

/// macOS shows `.help` tooltips only in the active app's key window, and
/// this panel deliberately never takes focus, so they never appeared. This
/// draws its own small label under the view while the pointer is over it.
private final class HintState: ObservableObject {
    @Published var showing = false
}

private struct HoverHint: ViewModifier {
    let text: String
    @StateObject private var state = HintState()

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { inside in
                withAnimation(.easeOut(duration: 0.12)) { state.showing = inside }
            }
            .overlay(alignment: .top) {
                if state.showing {
                    Text(text)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.primary)
                        .fixedSize()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(.regularMaterial))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
                        .offset(y: 18)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func hoverHint(_ text: String) -> some View { modifier(HoverHint(text: text)) }
}
