import AppKit
import SwiftUI

/// The panel that drops from the menu-bar icon: separate pieces of glass, the
/// way Control Center does it. The phone on top (what it looks like, how it's
/// reachable, what's working, and the one button), then whatever is going on
/// right now, the three windows, and a few switches. The rest is in Settings.
struct MenuView: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var updater = MacUpdater.shared
    @ObservedObject var codes = PhoneCodes.shared
    @ObservedObject var transfers = Transfers.shared

    var body: some View {
        VStack(spacing: 8) {
            PhoneModule(bridge: bridge).module()
            if let now = transfers.now { TransferView(now: now, narrow: true).padding(14).module(20) }
            if let notice = bridge.notice, transfers.now == nil { noticeCard(notice).module(20) }
            if let code = codes.latest { codeCard(code).module(20) }
            if !bridge.media.isEmpty { NowPlayingCard(bridge: bridge) }
            if bridge.isPaired { windows }
            rows.module()
        }
        .frame(width: 300)
        .onAppear { bridge.refreshPhoneStatus() }
    }

    /// Something Bridge did or couldn't do, until you've seen it.
    private func noticeCard(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { bridge.notice = nil } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    /// A sign-in code that just arrived on the phone, one click from the clipboard.
    private func codeCard(_ c: RecentCode) -> some View {
        HStack(spacing: 11) {
            Image(systemName: c.app.localizedCaseInsensitiveContains("mail") ? "envelope.fill" : "message.fill")
                .font(.system(size: 17)).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 0) {
                Text("\(c.from) code").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Text(spacedCode(c.code)).font(.system(size: 17, weight: .semibold).monospacedDigit())
            }
            Spacer(minLength: 0)
            Button(codes.justCopied == c.code ? "Copied" : "Copy") { codes.copy(c.code) }.capsuleButton()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .help("From \(c.app)")
    }

    private var windows: some View {
        HStack(spacing: 8) {
            QuickButton(icon: "folder", name: "Files", help: "Browse the phone, download files, or drop some to send") { bridge.openPhoneFiles() }
            QuickButton(icon: "square.grid.2x2", name: "Apps", help: "Open one of the phone's apps in its own window") { bridge.openApps() }
            QuickButton(icon: "lock.shield", name: "Auth Codes", help: "Sign-in codes from texts, email and Authenticator") { bridge.openCodes() }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            // An update shows here only while there is one.
            if let r = updater.release {
                MenuRow(updateRowTitle(r), icon: "arrow.down.circle") { bridge.openSettings(tab: "general") }
            }
            if let phone = bridge.phoneUpdateInfo, phone.stage != "failed" {
                MenuRow(phone.stage == "avail" ? "Update Phone App to \(phone.version)…" : "Phone App Updating…",
                        icon: "iphone.and.arrow.forward") { bridge.openSettings(tab: "general") }
            }
            if bridge.isPaired {
                HStack(spacing: 10) {
                    Image(systemName: "globe").font(.system(size: 13)).frame(width: 18)
                    Text("Anywhere mode").font(.system(size: 13))
                    Spacer()
                    Toggle("Anywhere mode", isOn: Binding(get: { bridge.anywhereMode }, set: { bridge.setAnywhereMode($0) }))
                        .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                }
                .frame(height: 28).padding(.horizontal, 14)
                .opacity(bridge.bluetoothLinked ? 1 : 0.4)
                .disabled(!bridge.bluetoothLinked)
                .help("Keeps the phone reachable over the internet, not only nearby. Uses a little battery and data.")
                MenuRow(bridge.phonePausedForBanking ? "Resume Phone" : "Pause for Banking",
                        icon: bridge.phonePausedForBanking ? "play.circle" : "pause.circle",
                        help: "Turns the phone's USB debugging off for 15 minutes") { bridge.togglePause() }
                    .disabled(bridge.isBusy)
            }
            MenuRow("Settings…", icon: "gearshape", shortcut: "⌘,") { bridge.openSettings(tab: nil) }
            MenuRow("Quit Bridge", icon: "power", shortcut: "⌘Q") {
                bridge.stopProcessesNow()
                NSApp.terminate(nil)
            }
        }
        .padding(.vertical, 7)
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
}

private extension View {
    /// One piece of glass in the menu.
    func module(_ radius: CGFloat = 22) -> some View { glassPanel(cornerRadius: radius) }
}

// MARK: - The phone

/// What the phone looks like, how it's reachable, what's working, and the one
/// thing you'd want to do about it.
private struct PhoneModule: View {
    @ObservedObject var bridge: BridgeController

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            PhoneScreenView(width: 64).opacity(bridge.isReachable ? 1 : 0.55)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Text(bridge.phoneName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    if bridge.isPaired { refresh }
                }
                .frame(height: 20)
                status.padding(.top, 1)
                middle.padding(.top, 12)
                Spacer(minLength: 8)
                button
            }
        }
        .frame(minHeight: 144)
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
    }

    private var refresh: some View {
        Button(action: bridge.refreshBluetooth) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                .rotationEffect(.degrees(bridge.refreshing ? 360 : 0))
                .animation(bridge.refreshing ? .linear(duration: 0.6).repeatForever(autoreverses: false) : .default, value: bridge.refreshing)
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHint("Reconnect", left: true)
        .accessibilityLabel("Reconnect to the phone")
    }

    /// "Nearby · Wi-Fi · 80%".
    private var status: some View {
        HStack(spacing: 5) {
            Text(bridge.statusWord).lineLimit(1)
            if bridge.bluetoothLinked {
                if let net = network { Text("·"); Image(systemName: net.symbol).font(.system(size: 10)).hoverHint(net.name) }
                if let battery = bridge.phoneBattery {
                    Text("·")
                    Image(systemName: bridge.phoneCharging ? "battery.100percent.bolt" : batterySymbol(battery))
                        .font(.system(size: 11))
                        .foregroundStyle(bridge.phoneCharging ? AnyShapeStyle(.green) : battery < 20 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    Text("\(battery)%")
                }
            }
        }
        .font(.system(size: 11.5)).foregroundStyle(.secondary)
    }

    @ViewBuilder private var middle: some View {
        if case .working(let step) = bridge.phase {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(step).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
        } else if case .failed(let message) = bridge.phase {
            warning(message)
        } else if !bridge.isPaired {
            Text("See your phone, its notifications and files here.").font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if bridge.bluetoothLinked, let problem = bridge.phoneProblems.first(where: { $0.worthNotifying }) {
            VStack(alignment: .leading, spacing: 5) {
                warning(problem.action == .renew ? bridge.keyRenewNote ?? problem.short : problem.short)
                HStack(spacing: 10) {
                    if problem.action == .renew, bridge.phoneKeyRenew != "busy" { Button("Renew") { bridge.renewPhoneKey() } }
                    let others = bridge.phoneProblems.count - 1
                    if others > 0 { Button("\(others) more") { bridge.openSettings(tab: "phone") } }
                }
                .buttonStyle(.link).font(.system(size: 11.5)).padding(.leading, 21)
            }
        } else if let hint = bridge.reachHint {
            Text(hint).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                working("bell.fill", "Notifications", bridge.notificationCapability)
                working(clipboardIcon, clipboardText, bridge.clipboardCapability)
            }
        }
    }

    /// One thing Bridge does, green when it works, yellow when it half does.
    private func working(_ icon: String, _ name: String, _ state: BridgeController.Capability) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(state.color).frame(width: 14)
            Text(name).foregroundStyle(.secondary)
        }
        .font(.system(size: 11))
        .help(state.detail)
    }

    private var clipboardIcon: String {
        switch bridge.clipboardCapability {
        case .working: return "arrow.left.arrow.right"
        case .limited: return "arrow.right"
        case .off: return "doc.on.clipboard"
        }
    }
    private var clipboardText: String {
        switch bridge.clipboardCapability {
        case .working: return "Clipboard both ways"
        case .limited: return "Clipboard to phone only"
        case .off: return "Clipboard off"
        }
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
    }

    private var button: some View {
        let needsCable = bridge.bluetoothLinked && !bridge.isConnected && !bridge.isBusy
            && bridge.phoneProblems.contains { $0.action == .setUpOverUSB }
        return Button {
            if bridge.isConnected { bridge.stopMirroring() }
            else if bridge.isBusy { bridge.disconnect() }
            else if !bridge.isPaired || needsCable { bridge.openSetup() }
            else { bridge.connect() }
        } label: {
            Text(bridge.isConnected ? "Stop Mirroring" : bridge.isBusy ? "Cancel"
                 : !bridge.isPaired ? "Set Up Your Phone…" : needsCable ? "Set Up Over USB…" : "Mirror Phone")
        }
        .buttonStyle(PillButtonStyle(quiet: bridge.isConnected || bridge.isBusy))
        .keyboardShortcut(.return, modifiers: [])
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

    private var network: (name: String, symbol: String)? {
        switch bridge.phoneNetwork {
        case "wifi": return ("Wi-Fi", "wifi")
        case "cell": return ("Mobile data", "antenna.radiowaves.left.and.right")
        case "none": return ("Offline", "wifi.slash")
        default: return nil
        }
    }
}

// MARK: - Buttons and rows

private struct QuickButton: View {
    let icon: String, name: String, help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 19)).frame(height: 22)
                Text(name).font(.system(size: 11))
            }
            .frame(maxWidth: .infinity).frame(height: 68).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassPanel(cornerRadius: 20)
        .help(help)
    }
}

/// One action in the panel, highlighted under the pointer like a system menu.
private struct MenuRow: View {
    let title: String
    let icon: String
    var shortcut: String = ""
    var help: String?
    let action: () -> Void

    // `@State` is a compiler macro the Command Line Tools can't expand (no Xcode),
    // so hover tracking uses a small observable object instead.
    @StateObject private var hover = HoverState()
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, icon: String, shortcut: String = "", help: String? = nil, action: @escaping () -> Void) {
        self.title = title; self.icon = icon; self.shortcut = shortcut; self.help = help; self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 13)).frame(width: 18)
                Text(title).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 6)
                Text(shortcut).font(.system(size: 12)).foregroundStyle(.tertiary)
            }
            .frame(height: 28).padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(hover.inside && isEnabled ? 0.12 : 0))
                .padding(.horizontal, 6)
        )
        .onHover { hover.inside = $0 }
        .help(help ?? "")
    }
}

private final class HoverState: ObservableObject {
    @Published var inside = false
}

// MARK: - Now Playing

/// Drag state for the seek bar. `@StateObject`, not `@State`: the Command
/// Line Tools can't expand the `@State` macro (see CLAUDE.md).
private final class ScrubState: ObservableObject {
    @Published var fraction: Double?
}

/// What the phone is playing, coloured by its cover: title, artist and app,
/// previous / play-pause / next, and a seek bar you can drag.
struct NowPlayingCard: View {
    @ObservedObject var bridge: BridgeController
    @StateObject private var scrub = ScrubState()

    private var m: [String: String] { bridge.media }
    private var playing: Bool { m["state"] == "playing" }
    private var duration: Double { Double(m["dur"] ?? "") ?? 0 }
    private let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)

    /// The phone sends the position only when something changes; between
    /// updates the clock runs here, from when the update arrived.
    private func position(at now: Date) -> Double {
        let pos = Double(m["pos"] ?? "") ?? 0
        let moved = playing ? now.timeIntervalSince(bridge.mediaReceivedAt) * 1000 : 0
        return duration > 0 ? min(pos + moved, duration) : pos + moved
    }

    var body: some View {
        VStack(spacing: 11) {
            HStack(spacing: 12) {
                cover
                VStack(alignment: .leading, spacing: 1) {
                    Text(m["title"] ?? "").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    // The app's name only where there's room for all of it.
                    ViewThatFits(in: .horizontal) {
                        Text([m["artist"], m["app"]].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                        Text(m["artist"]?.isEmpty == false ? m["artist"]! : m["app"] ?? "")
                    }
                    .font(.system(size: 11.5)).opacity(0.7).lineLimit(1)
                }
                Spacer(minLength: 4)
                controls
            }
            if duration > 0 {
                TimelineView(.periodic(from: .now, by: 1)) { context in seekBar(position: position(at: context.date)) }
            }
            if let steps = Int(m["volmax"] ?? ""), steps > 0, let step = Int(m["vol"] ?? "") {
                VolumeSlider(step: step, steps: steps, color: bridge.mediaColor, set: bridge.setMediaVolume)
            }
        }
        .padding(13)
        .foregroundStyle(.white)
        .background {
            // The cover is far bigger than the card. Cutting it to shape only hides
            // the rest: it would still take the clicks there, such as Mirror Phone's.
            Group {
                if let art = bridge.mediaArt {
                    Image(nsImage: art).resizable().scaledToFill().scaleEffect(1.5).blur(radius: 34, opaque: true)
                        .overlay(Color.black.opacity(0.32))
                } else {
                    LinearGradient(colors: [Color(red: 0.27, green: 0.30, blue: 0.42), Color(red: 0.17, green: 0.19, blue: 0.28)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
            .allowsHitTesting(false)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
    }

    private var cover: some View {
        Group {
            if let art = bridge.mediaArt {
                Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note").font(.system(size: 20)).opacity(0.7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.white.opacity(0.12))
            }
        }
        .frame(width: 54, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .allowsHitTesting(false)
    }

    private func seekBar(position: Double) -> some View {
        let shown = scrub.fraction ?? (duration > 0 ? position / duration : 0)
        return HStack(spacing: 8) {
            Text(clock(shown * duration))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white.opacity(0.9)).frame(width: max(4, geo.size.width * shown))
                }
                .frame(height: scrub.fraction == nil ? 5 : 8)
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
            .frame(height: 14)
            Text(clock(duration))
        }
        .font(.system(size: 10).monospacedDigit()).foregroundStyle(.white.opacity(0.75))
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button { bridge.mediaCommand("prev") } label: { Image(systemName: "backward.fill") }.accessibilityLabel("Previous")
            Button { bridge.mediaCommand("toggle") } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 20)).frame(width: 20)
            }
            .accessibilityLabel(playing ? "Pause" : "Play")
            Button { bridge.mediaCommand("next") } label: { Image(systemName: "forward.fill") }.accessibilityLabel("Next")
        }
        .font(.system(size: 14))
        .buttonStyle(.plain)
    }

    private func clock(_ ms: Double) -> String {
        let s = Int(ms / 1000)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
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
    /// Beside the view instead of under it.
    var left = false
    @StateObject private var state = HintState()

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { inside in
                withAnimation(.easeOut(duration: 0.12)) { state.showing = inside }
            }
            .overlay(alignment: left ? .trailing : .top) {
                if state.showing {
                    Text(text)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.primary)
                        .fixedSize()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(.regularMaterial))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
                        .offset(x: left ? -24 : 0, y: left ? 0 : 18)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func hoverHint(_ text: String, left: Bool = false) -> some View { modifier(HoverHint(text: text, left: left)) }
}

