import Foundation
import Security

/// The two secrets that reach the phone, kept in the login keychain rather
/// than UserDefaults: a plist is readable by any process running as you,
/// while the keychain hands an item only to the app that stored it (and asks
/// you first if another one tries).
///
///  - `ticket`: the phone's iroh address. Anyone with it can knock on the
///    phone's tunnel; with the pairing secret as well they can walk in.
///  - `pairSecret`: proves this Mac is yours. Sent as the first line of every
///    tunnel stream and used in the Bluetooth handshake.
///
/// Both live in **one** keychain item (a small JSON blob), because macOS asks
/// for permission per item: two items meant two "Bridge wants to use your
/// keychain" dialogs after every rebuild.
///
/// The entry belongs to `bridge-keychain`, a small program in the bundle that
/// is the same file in every version, so updates don't make macOS ask again
/// (mac/keeper/keeper.c says why). Builds signed with another certificate, or
/// none, can't use it and keep an entry of their own, as before 0.4.0.
enum Keychain {
    private static let service = "com.bonevane.bridge.mac"
    private static let account = "credentials"

    /// Read once per launch; writes go straight back to the keychain.
    private static var cache: [String: String] = load()

    static func get(_ key: String) -> String? {
        let value = cache[key] ?? ""
        return value.isEmpty ? nil : value
    }

    static func set(_ key: String, _ value: String) {
        if (cache[key] ?? "") == value { return }
        cache[key] = value
        store(cache)
    }

    // MARK: - Storage

    private static let keeper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/bridge-keychain")
    /// Whether the keeper answers to this build. Decided by the first call.
    private static var keeperWorks = true

    /// The keeper's exit code (see keeper.c) and what it printed.
    private static func askKeeper(_ command: String, input: Data? = nil) -> (code: Int32, data: Data) {
        guard keeperWorks, FileManager.default.isExecutableFile(atPath: keeper.path) else { return (2, Data()) }
        let p = Process(), output = Pipe(), stdin = Pipe()
        p.executableURL = keeper
        p.arguments = [command]
        p.standardOutput = output
        p.standardInput = stdin
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (2, Data()) }
        if let input = input { try? stdin.fileHandleForWriting.write(contentsOf: input) }
        try? stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationReason != .exit { return (3, Data()) }
        if p.terminationStatus == 2 { keeperWorks = false }
        return (p.terminationStatus, data)
    }

    private static func load() -> [String: String] {
        let kept = askKeeper("get")
        if kept.code == 0, let dict = try? JSONSerialization.jsonObject(with: kept.data) as? [String: String] { return dict }
        let old = loadOwn()
        // The first start of 0.4.0: hand it to the keeper. That was the last
        // time macOS had to ask. The old entry stays until something changes,
        // for the case that this update is undone.
        if kept.code == 1, !old.isEmpty, let data = try? JSONSerialization.data(withJSONObject: old) {
            _ = askKeeper("set", input: data)
        }
        return old
    }

    private static func loadOwn() -> [String: String] {
        if let data = read(account: account),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            return dict
        }
        // Earlier builds kept one item per key; fold them in and remove them.
        var migrated: [String: String] = [:]
        for key in ["ticket", "pairSecret"] {
            if let data = read(account: key), !data.isEmpty {
                migrated[key] = String(decoding: data, as: UTF8.self)
                SecItemDelete(query(account: key) as CFDictionary)
            }
        }
        if !migrated.isEmpty { store(migrated) }
        return migrated
    }

    private static func store(_ dict: [String: String]) {
        let base = query(account: account)
        let live = dict.filter { !$0.value.isEmpty }
        let kept = live.isEmpty ? askKeeper("delete").code
            : askKeeper("set", input: (try? JSONSerialization.data(withJSONObject: live)) ?? Data()).code
        if kept == 0 || (live.isEmpty && kept == 1) {
            SecItemDelete(base as CFDictionary)          // the one from before 0.4.0
            return
        }
        if live.isEmpty {
            SecItemDelete(base as CFDictionary)
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: live) else { return }
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            // Available once the Mac has been unlocked since boot, which is the
            // earliest a launch-at-login menu-bar app can want it.
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    private static func read(account: String) -> Data? {
        var q = query(account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
