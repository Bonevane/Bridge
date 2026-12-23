import AppKit
import SwiftUI

/// The phone's apps, to open one in a window of its own. The list is kept, so
/// it's there at once the next time, before the phone has answered.
final class PhoneAppsModel: ObservableObject {
    struct App: Identifiable, Codable, Equatable {
        let package: String, name: String
        var id: String { package }
    }

    @Published var apps: [App] = []
    @Published var search = ""
    /// What's going on: getting the list, connecting, opening.
    @Published var status: String?
    /// Why the last app didn't open. Stays until you try again.
    @Published var problem: String?
    private static let gettingList = "Getting the list from your phone…"
    @Published private var iconsArrived = 0
    private let port: Int
    private var loading = false
    private static let key = "phoneApps"

    init(port: Int) {
        self.port = port
        if let d = UserDefaults.standard.data(forKey: Self.key), let a = try? JSONDecoder().decode([App].self, from: d) { apps = a }
    }

    var shown: [App] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? apps : apps.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    func opened() { problem = nil; if apps.isEmpty { status = Self.gettingList } }

    func icon(_ app: App) -> NSImage? {
        guard NotificationBridge.hasIcon(for: app.package) else { return nil }
        return NSImage(contentsOf: NotificationBridge.iconURL(for: app.package))
    }

    /// Asks the phone, once it can be reached.
    func refresh() {
        guard !loading else { return }
        loading = true
        let port = self.port
        Thread { [weak self] in
            var problem: String?
            do {
                let s = try TCPStream(port: port)
                try s.write("APPS LIST\n")
                guard try s.readLine() == "OK" else { throw TCPStream.StreamError.failed("update Bridge on the phone first") }
                var list: [App] = []
                while case let line = try s.readLine(), !line.isEmpty {
                    let f = line.split(separator: "\t", maxSplits: 1).map(String.init)
                    if f.count == 2 { list.append(App(package: f[0], name: f[1])) }
                }
                s.closeStream()
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if self.apps != list { self.apps = list }
                    if self.status == Self.gettingList { self.status = nil }     // not somebody else's message
                    UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: Self.key)
                }
                let missing = list.map(\.package).filter { !NotificationBridge.hasIcon(for: $0) }
                if !missing.isEmpty {
                    let i = try TCPStream(port: port)
                    try i.write("APPS ICONS\t" + missing.joined(separator: "\t") + "\n")
                    guard try i.readLine() == "OK" else { return }
                    while case let line = try i.readLine(max: 300_000), !line.isEmpty {
                        let f = line.split(separator: "\t", maxSplits: 1).map(String.init)
                        guard f.count == 2, missing.contains(f[0]), let png = Data(base64Encoded: f[1]) else { continue }
                        DispatchQueue.main.async { NotificationBridge.cacheIcon(png, for: f[0]); self?.iconsArrived += 1 }
                    }
                    i.closeStream()
                }
            } catch { problem = error.localizedDescription }
            DispatchQueue.main.async {
                self?.loading = false
                if let p = problem, self?.apps.isEmpty == true { self?.status = nil; self?.problem = "Couldn't get the list: \(p)" }
            }
        }.start()
    }
}
