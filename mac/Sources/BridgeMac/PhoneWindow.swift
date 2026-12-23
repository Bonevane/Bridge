import AppKit
import SwiftUI

/// The phone's window: Apps, Files and Auth Codes behind one sidebar, with the
/// phone itself (and the Mirror button) at the foot of it.
///
/// Apps and Files need the tunnel and the phone's helper; Bridge brings those
/// up when one of the two is shown and lets them go when the window closes.
/// Auth Codes come over Bluetooth, so opening them alone starts nothing.
final class PhoneWindowModel: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case apps, files, codes
        var id: String { rawValue }
        var title: String { switch self { case .apps: "Apps"; case .files: "Files"; case .codes: "Auth Codes" } }
        var icon: String { switch self { case .apps: "square.grid.2x2"; case .files: "folder"; case .codes: "lock.shield" } }
        var needsPhone: Bool { self != .codes }
    }
    @Published var section: Section = .files {
        didSet { if section != oldValue { onSection?(section) } }
    }
    var onSection: ((Section) -> Void)?
}

final class PhoneWindow: NSWindow {
    let model: PhoneWindowModel
    var onClose: (() -> Void)?

    init(model: PhoneWindowModel, files: PhoneFilesModel, apps: PhoneAppsModel) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 860, height: 580),
                   styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        let host = NSHostingController(rootView: PhoneWindowView(bridge: .shared, model: model, files: files, apps: apps))
        // The size is yours alone; SwiftUI would otherwise grow the window to fit its content.
        host.sizingOptions = []
        if #available(macOS 14.0, *) { host.sceneBridgingOptions = [.title, .toolbars] }
        contentViewController = host
        title = "Bridge"
        toolbarStyle = .unified
        contentMinSize = NSSize(width: 640, height: 400)
        setContentSize(NSSize(width: 860, height: 580))
        center()
        setFrameAutosaveName("phoneWindow")
    }

    override func close() {
        super.close()
        onClose?()
    }
}

struct PhoneWindowView: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var model: PhoneWindowModel
    let files: PhoneFilesModel
    let apps: PhoneAppsModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.section }, set: { if let s = $0 { model.section = s } })) {
                ForEach(PhoneWindowModel.Section.allCases) { s in
                    Label(s.title, systemImage: s.icon).tag(s)
                }
            }
            .safeAreaInset(edge: .bottom) { phone }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            switch model.section {
            case .apps: PhoneAppsView(bridge: bridge, model: apps)
            case .files: PhoneFilesView(bridge: bridge, model: files)
            case .codes: CodesView()
            }
        }
    }

    /// The phone, at the foot of the sidebar.
    private var phone: some View {
        VStack(spacing: 3) {
            PhoneScreenView(width: 84, corner: 13)
                .padding(3).background(Color.black, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.2)))
                .opacity(bridge.isReachable ? 1 : 0.55)
                .padding(.bottom, 7)
            Text(bridge.phoneName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(bridge.statusWord + (bridge.bluetoothLinked ? bridge.phoneBattery.map { " · \($0)%" } ?? "" : ""))
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            Button {
                bridge.isConnected ? bridge.stopMirroring() : bridge.connect()
            } label: {
                Text(bridge.isConnected ? "Stop Mirroring" : "Mirror Phone")
            }
            .buttonStyle(PillButtonStyle(quiet: bridge.isConnected))
            .disabled(bridge.isBusy)
            .padding(.top, 10)
        }
        .padding(.horizontal, 12).padding(.bottom, 12)
    }
}

/// What Apps and Files show while there's no way to the phone.
struct NotConnected: View {
    @ObservedObject var bridge: BridgeController
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if case .working(let step) = bridge.phase {
                ProgressView()
                Text(step).foregroundStyle(.secondary)
            } else {
                Image(systemName: "iphone.slash").font(.system(size: 34)).foregroundStyle(.tertiary)
                if case .failed(let why) = bridge.phase {
                    Text(why).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 340)
                } else {
                    Text("Not connected to your phone").foregroundStyle(.secondary)
                }
                Button("Connect", action: retry).capsuleButton().controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A title bar's worth of controls for macOS 13, where a window made by hand
/// can't show SwiftUI's own toolbar.
struct WindowBar<Controls: View>: ViewModifier {
    let title: String, subtitle: String
    @Binding var search: String
    let prompt: String
    @ViewBuilder let controls: Controls

    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .toolbar { ToolbarItemGroup { controls } }
                .searchable(text: $search, prompt: prompt)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text(title).font(.headline)
                    Spacer()
                    controls
                    TextField(prompt, text: $search).textFieldStyle(.roundedBorder).frame(width: 180)
                }
                .padding(12)
                Divider()
                content
            }
        }
    }
}

extension View {
    func windowBar<C: View>(_ title: String, _ subtitle: String = "", search: Binding<String>, prompt: String = "Search",
                            @ViewBuilder controls: () -> C) -> some View {
        modifier(WindowBar(title: title, subtitle: subtitle, search: search, prompt: prompt, controls: controls))
    }
}

// MARK: - Files

struct PhoneFilesView: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var model: PhoneFilesModel
    @ObservedObject var transfers = Transfers.shared

    var body: some View {
        VStack(spacing: 0) {
            if bridge.isConnected || bridge.filesSession {
                if !model.filter.isEmpty { searchScope }
                table
            } else {
                NotConnected(bridge: bridge) { bridge.openPhoneFiles() }
            }
            if let now = transfers.now {
                Divider()
                TransferView(now: now).padding(.horizontal, 16).padding(.vertical, 10)
            }
            Divider()
            foot
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty, bridge.isConnected || bridge.filesSession else { return false }
            model.send(files)
            return true
        }
        .windowBar(model.folderName, model.atTop ? "" : model.crumbs.first?.0 ?? "", search: $model.filter, prompt: model.scope == .phone ? "Search the Phone" : "Search") {
            Button { model.up() } label: { Label("Enclosing Folder", systemImage: "chevron.backward") }
                .disabled(model.atTop || model.loading || model.path.isEmpty)
                .help("Enclosing folder")
            sortMenu
            Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(model.loading || model.path.isEmpty)
                .help("Refresh")
            Button { model.download(model.selected) } label: { Label("Download", systemImage: "arrow.down.circle") }
                .disabled(model.selection.isEmpty)
                .help(model.selection.count > 1 ? "Download \(model.selection.count) items" : "Download")
        }
        .onSubmit(of: .search) { model.search() }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort By", selection: $model.sortKey) {
                ForEach(PhoneFilesModel.SortKey.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Order", selection: $model.ascending) {
                Text(model.directionTitle(true)).tag(true)
                Text(model.directionTitle(false)).tag(false)
            }
            .pickerStyle(.inline)
            Toggle("Folders First", isOn: $model.foldersFirst)
        } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
        .help("Sort")
    }

    private var searchScope: some View {
        HStack(spacing: 10) {
            Picker("", selection: $model.scope) {
                Text("This Folder").tag(PhoneFilesModel.Scope.folder)
                Text("Whole Phone").tag(PhoneFilesModel.Scope.phone)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if model.searching { ProgressView().controlSize(.small) }
            else if model.scope == .phone, model.results == nil { Text("Press Return to search").font(.callout).foregroundStyle(.secondary) }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    /// Double-click opens a folder or downloads a file; drag files out to
    /// Finder or another app; right-click for the rest.
    private var table: some View {
        Table(of: PhoneFiles.Entry.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.leaf) { e in
                HStack(spacing: 9) {
                    FileIcon(entry: e, path: model.fullPath(e), previews: model.previews)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(e.leaf).lineLimit(1).truncationMode(.middle)
                        if let place = model.location(of: e) { Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
            }
            .width(min: 180, ideal: 380)
            TableColumn("Date", value: \.modified) { e in
                Text(Self.date(e.modified)).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 110)
            TableColumn("Size", value: \.size) { e in
                Text(e.isDir ? "–" : PhoneFiles.humanSize(e.size)).foregroundStyle(.secondary).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80)
        } rows: {
            ForEach(model.shownEntries) { e in
                TableRow(e).itemProvider { e.isDir ? nil : model.dragItem(e) }
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            let picked = model.shownEntries.filter { ids.contains($0.id) }
            if picked.count == 1, picked[0].isDir { Button("Open") { model.open(picked[0]) } }
            if !picked.isEmpty {
                Button(picked.count > 1 ? "Download \(picked.count) Items" : "Download") { model.download(picked) }
            }
        } primaryAction: { ids in
            guard !model.loading, let e = model.shownEntries.first(where: { ids.contains($0.id) }) else { return }
            if ids.count > 1 { model.download(model.shownEntries.filter { ids.contains($0.id) }) } else { model.open(e) }
        }
        .overlay {
            if model.shownEntries.isEmpty, !model.loading, !model.searching, !model.path.isEmpty,
               model.filter.isEmpty || model.scope == .folder || model.results != nil {
                Text(model.filter.isEmpty ? "Empty folder. Drop files here to send them." : "Nothing matches")
                    .foregroundStyle(.secondary)
            } else if model.loading, model.entries.isEmpty { ProgressView() }
        }
    }

    /// The path, each step a way back to that folder, and what just happened.
    private var foot: some View {
        HStack(spacing: 4) {
            ForEach(Array(model.crumbs.enumerated()), id: \.offset) { i, crumb in
                if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                Button(crumb.0) { model.list(crumb.1) }.buttonStyle(.plain)
                    .foregroundStyle(i == model.crumbs.count - 1 ? .primary : .secondary)
                    .disabled(model.loading)
            }
            Spacer(minLength: 12)
            Text(model.footnote).foregroundStyle(.secondary).truncationMode(.middle)
            Button { NSWorkspace.shared.open(PhoneFiles.downloads) } label: { Image(systemName: "arrow.down.to.line.circle") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Open Downloads on this Mac")
        }
        .font(.system(size: 11)).lineLimit(1)
        .padding(.horizontal, 16).frame(height: 28)
    }

    /// "Today", "Dec 20", "Dec 20, 2024".
    private static func date(_ d: Date) -> String {
        if Calendar.current.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday" }
        let thisYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
        return thisYear ? d.formatted(.dateTime.month(.abbreviated).day()) : d.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - Apps

struct PhoneAppsView: View {
    @ObservedObject var bridge: BridgeController
    @ObservedObject var model: PhoneAppsModel

    var body: some View {
        VStack(spacing: 0) {
            if let problem = model.problem {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(problem).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { model.problem = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 14) {
                    ForEach(model.shown) { app in icon(app) }
                }
                .padding(20)
            }
            if let status = model.status {
                Divider()
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(status).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 9)
            }
        }
        .windowBar("Apps", bridge.openAppPackages.isEmpty ? "" : "\(bridge.openAppPackages.count) open", search: $model.search) { EmptyView() }
        .onSubmit(of: .search) { if let first = model.shown.first { open(first) } }
    }

    private func icon(_ app: PhoneAppsModel.App) -> some View {
        let isOpen = bridge.openAppPackages.contains(app.package)
        return Button { open(app) } label: {
            VStack(spacing: 6) {
                Group {
                    if let icon = model.icon(app) { Image(nsImage: icon).resizable().interpolation(.high) }
                    else { Image(systemName: "app.dashed").resizable().foregroundStyle(.tertiary) }
                }
                .frame(width: 58, height: 58)
                Text(app.name).font(.system(size: 12)).lineLimit(1)
                Circle().fill(isOpen ? Color.primary : .clear).frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOpen ? "Show \(app.name)" : "Open \(app.name) in its own window")
    }

    private func open(_ app: PhoneAppsModel.App) { bridge.openApp(package: app.package, name: app.name) }
}
