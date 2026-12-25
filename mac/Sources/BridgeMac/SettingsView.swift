import AppKit
import SwiftUI

/// Bridge's settings: four tabs, each a grouped `Form`. A row says what it is
/// and, under that, the one thing worth knowing before you change it.
struct SettingsView: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var codes = PhoneCodes.shared

    var body: some View {
        TabView(selection: $bridge.settingsTab) {
            GeneralTab(bridge: bridge).tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            phoneTab.tabItem { Label("Phone", systemImage: "iphone") }.tag("phone")
            mirroringTab.tabItem { Label("Mirroring", systemImage: "display") }.tag("mirroring")
            syncTab.tabItem { Label("Sync", systemImage: "arrow.clockwise") }.tag("sync")
        }
        .frame(width: 480)
    }

    // MARK: - Phone

    private var phoneTab: some View {
        Form {
            PhoneHealthSection(bridge: bridge)
            Section {
                Toggle(isOn: $bridge.keepReady) {
                    RowText("Keep ready between sessions", bridge.keepReady ? "Connect any time, even on mobile data"
                                                                          : "USB debugging goes off after each session")
                }
                Toggle(isOn: $bridge.useBluetooth) { RowText("Use Bluetooth when nearby", "Costs the phone almost nothing") }
            }
            Section {
                if bridge.isPaired {
                    LabeledContent {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("\(bridge.ticket) \(bridge.pairSecret)", forType: .string)
                        }
                    } label: { RowText("Ticket", "Works like a password, so keep it private") }
                }
                LabeledContent {
                    HStack {
                        Button("Paste Ticket") { bridge.pasteTicket() }
                        Button("Set Up Over USB…") { bridge.openSetup() }
                    }
                    .disabled(bridge.isBusy || bridge.isConnected)
                } label: { RowText(bridge.isPaired ? "Pair again" : "Pair", bridge.ticketProblem) }
            }
        }
        .settingsPage()
    }

    // MARK: - Mirroring

    private var mirroringTab: some View {
        Form {
            Section {
                Picker(selection: $bridge.maxSize) {
                    Text("720 px").tag(720)
                    Text("1024 px").tag(1024)
                    Text("1280 px").tag(1280)
                    Text("1600 px").tag(1600)
                    Text("Full size").tag(0)
                } label: { Text("Resolution") }
                Picker(selection: $bridge.bitrateMbps) {
                    ForEach(bitrates, id: \.self) { Text("\($0.formatted()) Mbps").tag($0) }
                } label: { RowText("Bitrate", "Drops by itself on a slow connection") }
            }
            Section {
                Toggle("Turn the phone's screen off", isOn: $bridge.turnScreenOff)
                Toggle(isOn: $bridge.mutePhone) { RowText(bridge.phoneHas13 ? "Mute the phone" : "Mute the phone (Android 13+)", "Alarms and calls still ring on it") }
            } footer: {
                if !bridge.phoneHas13 {
                    Text("On Android 11 and 12, sound always plays on this Mac only.").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .settingsPage()
    }

    /// Including a value set by an older version that isn't on the list.
    private var bitrates: [Double] {
        Array(Set(BridgeController.bitrates + [bridge.bitrateMbps])).sorted()
    }

    // MARK: - Sync

    private var syncTab: some View {
        Form {
            Section {
                Toggle(isOn: $bridge.mirrorNotifications) { RowText("Notifications", "Over Bluetooth while the phone is nearby") }
                Toggle(isOn: $bridge.notificationsAnywhere) { RowText("Also when it's away", "Stays online, so it uses battery and data") }
                    .disabled(!bridge.mirrorNotifications)
                Toggle("Clear on both sides", isOn: $bridge.syncDismissals).disabled(!bridge.mirrorNotifications)
            }
            Section {
                Toggle(isOn: $bridge.syncClipboard) { RowText("Clipboard", "Over Bluetooth, or while mirroring") }
                Toggle(isOn: $bridge.backgroundClipboard) { RowText("Also when it's away", "Stays online, and keeps the phone ready") }
                    .disabled(!bridge.syncClipboard)
            }
            Section {
                LabeledContent { Text(onOff(codes.sharing)) } label: { RowText("Auth codes", "From texts, email and Authenticator") }
                LabeledContent { Text(onOff(bridge.phoneAppsWhileLocked)) } label: { RowText(bridge.phoneHas13 ? "Open apps while locked" : "Open apps while locked (Android 13+)", "Without the PIN") }
            } footer: {
                Text("These two are switched on from the phone.").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .settingsPage()
    }

    private func onOff(_ on: Bool?) -> String { on.map { $0 ? "On" : "Off" } ?? "–" }
}

/// A row's name with a short line under it.
struct RowText: View {
    let title: String, detail: String?
    init(_ title: String, _ detail: String? = nil) { self.title = title; self.detail = detail }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            if let detail = detail, !detail.isEmpty {
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        // A form lines the switch or button up with the first line of text,
        // which looks too high beside two. This gives it the middle instead.
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
    }
}

private extension View {
    /// As tall as what's in it, like System Settings' own small panes.
    func settingsPage() -> some View {
        formStyle(.grouped).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - General

struct GeneralTab: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var updater = MacUpdater.shared
    @ObservedObject var report = Report.shared

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $bridge.launchAtLogin) { RowText("Open at login", "Bridge lives in the menu bar") }
            }
            Section {
                MacUpdateRows(updater: updater)
                PhoneUpdateRows(bridge: bridge)
                Toggle(isOn: Binding(get: { updater.automaticChecks }, set: { updater.automaticChecks = $0 })) {
                    RowText("Check for updates daily", "Nothing installs until you click Update")
                }
            }
            Section {
                LabeledContent("Activity log") { Button("Open") { NSWorkspace.shared.open(LogFile.url) } }
                LabeledContent { Button("Report…") { report.open() } } label: {
                    RowText("Report a problem")
                }
            } footer: {
                HStack(spacing: 4) {
                    Text("Made by").foregroundStyle(.secondary)
                    Link("Bonevane", destination: URL(string: "https://github.com/Bonevane")!)
                    Text("·").foregroundStyle(.secondary)
                    Link("bonevane.dev", destination: URL(string: "https://bonevane.dev")!)
                }
                .font(.caption)
                .frame(maxWidth: .infinity)
            }
        }
        .settingsPage()
        .sheet(isPresented: $report.isOpen) { ReportView(report: report) }
    }
}
