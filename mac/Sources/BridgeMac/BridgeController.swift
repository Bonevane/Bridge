import AppKit
import Foundation
import ServiceManagement

/// Everything the menu does: pairing over USB, and Connect / Disconnect.
///
/// Connect: dumbpipe connect-tcp --addr 127.0.0.1:7555 <ticket>, then "START"
/// over that port (phone brings up its daemon), then the VIDEO/CTRL streams.
/// adb is only used by "Set up over USB".
@MainActor
final class BridgeController: ObservableObject {
    static let shared = BridgeController()

    enum Phase: Equatable {
        case idle
        case working(String)
        case connected
        case failed(String)
    }

    // Must match the Android app.
    static let phonePackage = "com.bonevane.bridge"
    static let ticketURI = "content://com.bonevane.bridge.ticket/ticket"

    @Published var phase: Phase = .idle
    @Published var notice: String?
    @Published var log: [String] = []
    // Which disclosure groups are open in the menu. These live here instead of
    // `@State` in the view because `@State` is a compiler macro on recent SDKs
    // and the Command Line Tools (no Xcode) can't expand SwiftUI macros.
    @Published var showOptions = false
    @Published var showLog = false

    /// The phone's address. A pasted "endpoint… <secret>" pair is split here,
    /// so the Paste button and the USB flow end up in the same place.
    @Published var ticket: String {
        didSet {
            let words = ticket.split(separator: " ").map(String.init)
            if words.count == 2, words[0].hasPrefix("endpoint"), words[1].count == 64 {
                pairSecret = words[1]
                ticket = words[0]
                return
            }
            Keychain.set("ticket", ticket)
            // Setup stores the secret first and the ticket second; Bluetooth
            // waits for both, so it has to be re-checked here as well.
            updateBluetooth()
        }
    }
    /// Proves this Mac to the phone. See Keychain.swift.
    @Published var pairSecret: String {
        didSet {
            Keychain.set("pairSecret", pairSecret)
            // Pairing is what makes the Bluetooth link meaningful: without the
            // secret, no phone can pass the challenge, so there's no point scanning.
            updateBluetooth()
        }
    }

    /// Set Up Over USB (or a pasted ticket) has happened.
    var isPaired: Bool { !ticket.isEmpty && !pairSecret.isEmpty }
    @Published var bitrateMbps: Int {
        didSet { UserDefaults.standard.set(bitrateMbps, forKey: "bitrateMbps") }
    }
    @Published var maxSize: Int {
        didSet { UserDefaults.standard.set(maxSize, forKey: "maxSize") }
    }
    @Published var turnScreenOff: Bool {
        didSet { UserDefaults.standard.set(turnScreenOff, forKey: "turnScreenOff") }
    }
    /// Take the phone's audio instead of copying it (phone goes silent while mirroring).
    @Published var mutePhone: Bool {
        didSet { UserDefaults.standard.set(mutePhone, forKey: "mutePhone") }
    }
    /// Sync the clipboard both ways while a session is open.
    @Published var syncClipboard: Bool {
        didSet { UserDefaults.standard.set(syncClipboard, forKey: "syncClipboard")
                 syncClipboard ? startClipboardWatch() : stopClipboardWatch() }
    }
    /// Keep the clipboard synced even with no mirroring window.
    /// This only works while the phone's daemon is alive, so it implies "keep ready".
    @Published var backgroundClipboard: Bool {
        didSet {
            UserDefaults.standard.set(backgroundClipboard, forKey: "backgroundClipboard")
            if backgroundClipboard {
                if !syncClipboard { syncClipboard = true }
                if !keepReady {
                    keepReady = true   // pushes MODE keep; the daemon must stay up
                    notice = "Keeping the phone ready too: background clipboard needs it."
                }
            }
            updateBackgroundClipboard()
        }
    }
    /// Prefer Bluetooth for notifications and clipboard when the phone is nearby.
    @Published var useBluetooth: Bool {
        didSet {
            UserDefaults.standard.set(useBluetooth, forKey: "useBluetooth")
            updateBluetooth()
        }
    }
    /// True while the phone is linked over Bluetooth.
    @Published var bluetoothLinked = false
    /// What the Bluetooth link is doing, for the menu's spinner and wording.
    @Published var bluetoothState: BluetoothLink.LinkState = .off
    /// Reported by the phone over Bluetooth, so the Mac can say what works.
    @Published var phoneDaemonAlive = false
    @Published var phoneTunnelOn = false

    /// Keep mirroring notifications when the phone is out of Bluetooth range, by
    /// holding a tunnel open. Costs battery and data, so it's off by default.
    @Published var notificationsAnywhere: Bool {
        didSet {
            UserDefaults.standard.set(notificationsAnywhere, forKey: "notificationsAnywhere")
            updateNotificationBridge()
        }
    }

    /// Show the phone's notifications on the Mac (works with USB debugging off).
    /// Clearing a notification on one side clears it on the other.
    @Published var syncDismissals: Bool = UserDefaults.standard.object(forKey: "syncDismissals") as? Bool ?? true {
        didSet { UserDefaults.standard.set(syncDismissals, forKey: "syncDismissals") }
    }

    @Published var mirrorNotifications: Bool {
        didSet {
            UserDefaults.standard.set(mirrorNotifications, forKey: "mirrorNotifications")
            updateNotificationBridge()
        }
    }

    /// Start Bridge when you log in, so the menu-bar icon is always there.
    /// Backed by the system's login-items service, not a copied file.
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                appendLog("Couldn't change the login item: \(error.localizedDescription)")
                launchAtLogin = oldValue
            }
        }
    }

    /// "Keep ready after disconnect". Both devices can change it, so each keeps
    /// the time of its own last change and the newer one wins; neither can
    /// silently overwrite the other.
    @Published var keepReady: Bool {
        didSet {
            guard keepReady != oldValue else { return }
            UserDefaults.standard.set(keepReady, forKey: "keepReady")
            if !keepReady && backgroundClipboard {
                backgroundClipboard = false   // can't run without a live daemon
            }
            if !adoptingFromPhone {
                keepReadyChangedAt = Date().timeIntervalSince1970 * 1000
            }
            pushMode()
        }
    }

    /// Milliseconds since 1970, matching what the phone sends.
    var keepReadyChangedAt: Double {
        get { UserDefaults.standard.double(forKey: "keepReadyChangedAt") }
        set { UserDefaults.standard.set(newValue, forKey: "keepReadyChangedAt") }
    }

    let localPort = 7555
    var serial: String { "127.0.0.1:\(localPort)" }

    private var tunnel: Process?
    private var mirror: Process?
    private var session: Session?
    private var sessionWindow: SessionWindow?
    private var userStopped = false

    private init() {
        let defaults = UserDefaults.standard
        // Older builds kept the ticket in UserDefaults; move it once, then forget it there.
        if let old = defaults.string(forKey: "ticket"), !old.isEmpty, Keychain.get("ticket") == nil {
            Keychain.set("ticket", old)
            defaults.removeObject(forKey: "ticket")
        }
        ticket = Keychain.get("ticket") ?? ""
        pairSecret = Keychain.get("pairSecret") ?? ""
        bitrateMbps = defaults.object(forKey: "bitrateMbps") as? Int ?? 4
        maxSize = defaults.object(forKey: "maxSize") as? Int ?? 1280
        turnScreenOff = defaults.bool(forKey: "turnScreenOff")
        keepReady = defaults.object(forKey: "keepReady") as? Bool ?? true
        syncClipboard = defaults.object(forKey: "syncClipboard") as? Bool ?? true
        backgroundClipboard = defaults.bool(forKey: "backgroundClipboard")
        mutePhone = defaults.bool(forKey: "mutePhone")
        launchAtLogin = SMAppService.mainApp.status == .enabled
        // On by default: over Bluetooth this costs nothing. The paid option
        // ("also over the internet") stays off.
        mirrorNotifications = defaults.object(forKey: "mirrorNotifications") as? Bool ?? true
        useBluetooth = defaults.object(forKey: "useBluetooth") as? Bool ?? true
        notificationsAnywhere = defaults.bool(forKey: "notificationsAnywhere")
        watchSleep()
    }

    // MARK: - Sleep

    /// True from "the Mac is going to sleep" until it fully wakes again.
    private var sleeping = false
    private var sleepObservers: [NSObjectProtocol] = []

    /// Lets go of the phone while the Mac sleeps.
    ///
    /// A sleeping Mac still wakes for a few seconds now and then (dark wakes),
    /// and with the link up, every message from the phone woke it: measured at
    /// about 800 Bluetooth wakes in two days with the lid closed, one every
    /// ~30 s, which is the phone's heartbeat. It also kept the phone busy: the
    /// Mac's watchdog, running only in those short wakes, would "miss" the
    /// phone's answer, drop the link, and redial it later. Nothing the phone
    /// sends is any use to a Mac that's asleep, so close the link cleanly
    /// before sleeping and dial again on a real wake. (Dark wakes don't post
    /// didWake, so they stay quiet.)
    private func watchSleep() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.sleeping = true
                if self.bluetoothLinked || self.useBluetooth {
                    self.appendLog("Mac going to sleep: letting go of the phone until it wakes", source: "bluetooth")
                }
                self.bluetoothLink.stop()
                self.bluetoothLinked = false
            }
        })
        sleepObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.sleeping = false
                self.appendLog("Mac awake: looking for the phone again", source: "bluetooth")
                self.updateBluetooth()
            }
        })
    }

    // MARK: - State helpers

    var isBusy: Bool {
        if case .working = phase { return true }
        return false
    }

    var isConnected: Bool { phase == .connected }

    var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private static let logClock: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    func appendLog(_ text: String, source: String? = nil) {
        var added: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) where !raw.isEmpty {
            // dumbpipe prints this Mac's own iroh key on start; the log is
            // copyable and goes to a file, so keep the key out of it.
            let line = raw.hasPrefix("using secret key") ? Substring("using secret key (redacted)") : raw
            let stamp = Self.logClock.string(from: Date())
            added.append(stamp + " " + (source.map { "[\($0)] \(line)" } ?? String(line)))
        }
        log.append(contentsOf: added)
        LogFile.append(added)
        if log.count > 400 {
            log.removeFirst(log.count - 400)
        }
    }

    private func fail(_ message: String) {
        appendLog("Error: \(message)")          // the raw text, for the log
        phase = .failed(Self.friendly(message))
    }

    /// Known errors in plain words, with what to do; anything else as it came.
    static func friendly(_ raw: String) -> String {
        let rules: [(String, String)] = [
        ("wireless debugging port not found", "Your phone needs Wi-Fi to restart its helper. Connect it to Wi-Fi, or plug it in and use Set up over USB."),
        ("daemon did not answer", "Your phone's helper didn't start. Plug the phone in and use Set up over USB."),
        ("WRITE_SECURE_SETTINGS", "This phone hasn't been set up yet. Plug it in and use Set up over USB."),
        ("unauthorized", "The pairing doesn't match this phone any more. Pair again with Set up over USB."),
        ("scrcpy jar not found", "Your phone couldn't start screen sharing. Update the Bridge app on your phone, then try again."),
        ("scrcpy-server did not start", "Your phone couldn't start screen sharing. Update the Bridge app on your phone, then try again."),
        ("restart failed", "Mirroring stopped because the connection dropped. Click Mirror phone to start again."),
        ("tunnel dropped", "Lost the connection to your phone."),
        ("Lost the connection", "Lost the connection to your phone."),
        ("didn't start its tunnel", "Your phone didn't respond over Bluetooth. Open Bridge on the phone, or switch it to Anywhere."),
        ("tunnel not listening", "Bridge's connection to your phone didn't start. Try again; if it repeats, restart Bridge."),
        ("didn't answer", "Your phone didn't answer. Make sure it's on and has internet, or bring it near this computer so Bluetooth can wake it."),
        ("adb.exe isn't available", "Bridge is missing a file it needs. Download Bridge again and keep all its files together."),
        ("not a folder in shared storage", "That folder can't be opened. Android keeps some folders private to their apps."),
        ("can't read", "That folder can't be opened. Android keeps some folders private to their apps."),
        ("stopped sending at", "The download was interrupted. Try again."),
        ]
        return rules.first { raw.contains($0.0) }?.1 ?? raw
    }

    /// Runs blocking work (like waiting for adb) off the main thread.
    nonisolated private func background<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    private func adbPath() -> String? {
        guard let adb = Shell.find("adb") else {
            fail("adb not found. Install it with \"brew install --cask android-platform-tools\", or set ANDROID_HOME to your SDK.")
            return nil
        }
        return adb
    }

    static func extractTicket(from text: String) -> String? {
        guard let range = text.range(of: "endpoint[a-z0-9]+", options: .regularExpression) else {
            return nil
        }
        return String(text[range])
    }

    // MARK: - Set up over USB

    /// Plug in the phone, click once: starts the phone app, reads its ticket,
    /// and switches adb to network mode (`adb tcpip 5555`).
    func setUpOverUSB() {
        guard !isBusy, !isConnected, let adb = adbPath() else { return }
        notice = nil
        phase = .working("Looking for your phone on USB...")
        let activity = "\(Self.phonePackage)/.MainActivity"
        let startAction = "\(Self.phonePackage).START"
        let ticketURI = Self.ticketURI

        Task {
            // The phone may be sitting in Bluetooth-only mode with its tunnel off.
            // Ask it to start one rather than failing with "couldn't reach phone".
            if bluetoothLinked && !phoneTunnelOn {
                phase = .working("Waking the phone's tunnel…")
                if await !wakePhoneTunnel() {
                    fail("The phone didn't start its tunnel. Turn it on from the phone's screen.")
                    return
                }
                // We turned it on, so we turn it off again at Disconnect: the
                // phone goes back to the free Nearby mode it was in.
                tunnelWokenForSession = true
                try? await Task.sleep(nanoseconds: 2_000_000_000)   // let it reach a relay
            }
            _ = await background { Shell.run(adb, ["start-server"]) }

            // Which phone? `adb -d` refuses to guess when two are plugged in,
            // so list them and ask, and give a straight answer for the
            // "unauthorized" state (the prompt hasn't been accepted yet).
            let listing = await background { Shell.run(adb, ["devices", "-l"], timeout: 10).output }
            let phones = Self.usbDevices(in: listing)
            guard !phones.isEmpty else {
                fail("No phone found on USB. Plug it in, unlock it, and turn on USB debugging.")
                return
            }
            guard let chosen = phones.count == 1 ? phones[0] : await pickPhone(from: phones) else {
                phase = .idle
                return
            }
            guard chosen.state == "device" else {
                fail(chosen.state == "unauthorized"
                     ? "The phone is waiting for you: accept \"Allow USB debugging?\" on it (tick Always allow), then click again."
                     : "The phone is \(chosen.state); unlock it and check USB debugging is on.")
                return
            }
            let usbSerial = chosen.serial
            appendLog("Setting up \(chosen.name) (\(usbSerial)).")

            phase = .working("Starting Bridge on your phone...")
            let launch = await background {
                // The phone only obeys START (and later NEARBY, AUTHORIZE) once
                // the shell has armed it through its shell-only provider.
                _ = Shell.run(adb, ["-s", usbSerial, "shell", "content", "call", "--uri",
                                    "content://com.bonevane.bridge.ticket", "--method", "arm"], timeout: 10)
                return Shell.run(adb, ["-s", usbSerial, "shell", "am", "start", "-n", activity, "-a", startAction], timeout: 10)
            }
            appendLog(launch.output, source: "adb")
            if launch.output.contains("does not exist") {
                fail("The Bridge app isn't installed on the phone yet.")
                return
            }

            phase = .working("Waiting for the phone's ticket...")
            var found: String?
            for _ in 0..<25 {
                let query = await background {
                    Shell.run(adb, ["-s", usbSerial, "shell", "content", "query", "--uri", ticketURI], timeout: 10)
                }
                if query.output.contains("ready=1"), let t = Self.extractTicket(from: query.output) {
                    found = t
                    if let range = query.output.range(of: "secret=[0-9a-f]{64}", options: .regularExpression) {
                        pairSecret = String(query.output[range].dropFirst(7))
                    }
                    break
                }
                if query.output.contains("Unknown authority") || query.output.contains("Could not find provider") {
                    fail("The Bridge app isn't installed on the phone yet.")
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard let newTicket = found else {
                fail("The phone didn't report a ticket. Open Bridge on the phone and check its log.")
                return
            }
            ticket = newTicket
            appendLog(pairSecret.isEmpty ? "Got ticket from phone (no pairing secret: old phone app?)."
                                         : "Got ticket and pairing secret from phone.")

            // Lets the phone app switch USB debugging on/off by itself (see AdbToggle.kt).
            let package = BridgeController.phonePackage
            let grant = await background {
                Shell.run(adb, ["-s", usbSerial, "shell", "pm", "grant", package,
                                "android.permission.WRITE_SECURE_SETTINGS"], timeout: 15)
            }
            if !grant.ok { appendLog(grant.output, source: "adb") }
            // Xiaomi (MIUI/HyperOS) refuses this unless a second switch is on;
            // without it the phone can't restart its helper, so mirroring
            // would fail later with nothing to say why. Stop and say so now.
            if grant.output.contains("GRANT_RUNTIME_PERMISSIONS") {
                fail("This phone blocks the last setup step. In Developer options, turn on \"USB debugging (Security settings)\" (Xiaomi asks for a SIM and a Mi account), then Set up over USB again.")
                return
            }

            // Get adbd to trust the phone app's own ADB key. Every later
            // helper restart goes through wireless debugging with that key,
            // and adbd rejects unknown keys (CERTIFICATE_UNKNOWN) without
            // ever asking. So, once: put adbd on TCP for a moment (cable only,
            // never on the network afterwards), have the app connect to itself
            // so the "Allow USB debugging?" dialog appears for its key, then
            // straight back to USB-only.
            let keyKnown = await background {
                Shell.run(adb, ["-s", usbSerial, "shell", "content", "query", "--uri", ticketURI], timeout: 10).output.contains("keyOk=1")
            }
            if !keyKnown {
                phase = .working("On the phone: tap \"Always allow\" for USB debugging…")
                _ = await background { Shell.run(adb, ["-s", usbSerial, "tcpip", "5555"], timeout: 15) }
                try? await Task.sleep(nanoseconds: 2_500_000_000)     // adbd restarts
                _ = await background {
                    Shell.run(adb, ["-s", usbSerial, "shell", "am", "start", "-n", activity, "-a", "com.bonevane.bridge.AUTHORIZE"], timeout: 10)
                }
                var accepted = false
                for _ in 0..<60 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    let q = await background {
                        Shell.run(adb, ["-s", usbSerial, "shell", "content", "query", "--uri", ticketURI], timeout: 10).output
                    }
                    if q.contains("keyOk=1") { accepted = true; break }
                }
                _ = await background { Shell.run(adb, ["-s", usbSerial, "usb"], timeout: 15) }     // back to USB-only
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if accepted {
                    appendLog("The phone trusts its own key now; later restarts of the helper will work.")
                } else {
                    fail("The phone didn't accept the key. Run Set Up Over USB again and tap \"Always allow\" when the phone asks.")
                    return
                }
            }

            // Start the helper over the cable so the first Mirror works right
            // away. It's the one way to start it without Wi-Fi. With "keep
            // ready" off the phone locks down again after the session, as
            // the setting promises.
            phase = .working("Starting the phone's helper over USB…")
            let secret = pairSecret
            // A helper left over from an older install or pairing holds the
            // port with the wrong secret; the new one couldn't bind beside it.
            _ = await background {
                Shell.run(adb, ["-s", usbSerial, "shell", "pkill -f 'bridge[.]Daemon'; sleep 0.5"], timeout: 10)
            }
            let spawn = await background {
                Shell.run(adb, ["-s", usbSerial, "shell",
                    "apk=$(pm path \(package) | head -1 | cut -d: -f2); " +
                    "(BRIDGE_SECRET=\(secret) CLASSPATH=$apk exec setsid app_process / com.bonevane.bridge.Daemon " +
                    "</dev/null >/data/local/tmp/bridge-daemon.out 2>&1) & sleep 1"], timeout: 15)
            }
            if !spawn.ok { appendLog(spawn.output, source: "adb") }
            var helperUp = false
            for _ in 0..<12 {
                let q = await background {
                    Shell.run(adb, ["-s", usbSerial, "shell", "content", "query", "--uri", ticketURI], timeout: 10).output
                }
                if q.contains("daemon=1") { helperUp = true; break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if helperUp {
                appendLog("The helper is running.")
            } else {
                let tail = await background {
                    Shell.run(adb, ["-s", usbSerial, "shell", "tail -n 3 /data/local/tmp/bridge-daemon.out"], timeout: 10).output
                }
                appendLog("The helper didn't come up; its log ends with: \(tail.trimmingCharacters(in: .whitespacesAndNewlines))", source: "adb")
            }
            // Setup switched the phone's tunnel on to mint the ticket; hand it
            // back to whatever mode the user chose (Nearby by default).
            _ = await background {
                Shell.run(adb, ["-s", usbSerial, "shell", "am", "start", "-n", activity, "-a", "com.bonevane.bridge.NEARBY"], timeout: 10)
            }
            phase = .idle
            notice = (keepReady
                ? "Set up, and the helper is running. Unplug and click Mirror Phone."
                : "Set up. Unplug and click Mirror Phone. After each session the phone locks down again; turn on \"Keep ready\" to skip that.")
                + " The phone will now ask to pair over Bluetooth: accept it, that's the link for notifications and clipboard."
        }
    }

    struct USBPhone { let serial: String; let state: String; let name: String }

    /// Parses `adb devices -l`, keeping only phones on USB (not TCP endpoints).
    nonisolated static func usbDevices(in listing: String) -> [USBPhone] {
        var out: [USBPhone] = []
        for line in listing.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // Skip the header and TCP endpoints like 127.0.0.1:7555.
            guard parts.count >= 2, !parts[0].contains(":"), parts[0] != "List" else { continue }
            var name = parts[0]
            if let model = parts.first(where: { $0.hasPrefix("model:") }) {
                name = String(model.dropFirst(6)).replacingOccurrences(of: "_", with: " ")
            }
            out.append(USBPhone(serial: parts[0], state: parts[1], name: name))
        }
        return out
    }

    /// Two or more phones plugged in: ask which one.
    private func pickPhone(from phones: [USBPhone]) async -> USBPhone? {
        let alert = NSAlert()
        alert.messageText = "Which phone?"
        alert.informativeText = "More than one phone is plugged in."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        for phone in phones { popup.addItem(withTitle: "\(phone.name)  (\(phone.serial))") }
        alert.accessoryView = popup
        alert.addButton(withTitle: "Set Up")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn ? phones[popup.indexOfSelectedItem] : nil
    }

    // MARK: - Connect

    /// A `dumbpipe connect-tcp` process for the current ticket. Before making
    /// one, any dumbpipe left holding the local port is killed: if Bridge is
    /// force-quit its children outlive it, and the next tunnel then fails with
    /// "Address already in use" until someone finds the orphan by hand.
    private func makeTunnelProcess(dumbpipe: String) -> Process {
        for pid in Self.reapStaleTunnel(port: localPort) {
            appendLog("Stopped a leftover tunnel (pid \(pid)) that was holding port \(localPort).", source: "tunnel")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: dumbpipe)
        p.arguments = ["connect-tcp", "--addr", serial, ticket.trimmingCharacters(in: .whitespacesAndNewlines)]
        p.environment = Shell.environment
        TunnelWatch.watch(p, port: localPort) { line in
            Task { @MainActor in BridgeController.shared.appendLog(line, source: "tunnel") }
        }
        return p
    }

    /// Kills any dumbpipe listening on `port` (and running for at least
    /// `olderThan` seconds) and returns their pids.
    nonisolated static func reapStaleTunnel(port: Int, olderThan: TimeInterval = 0) -> [Int32] {
        let listeners = Shell.run("/usr/sbin/lsof", ["-tiTCP:\(port)", "-sTCP:LISTEN"], timeout: 5).output
        var killed: [Int32] = []
        for pid in listeners.split(whereSeparator: \.isNewline).compactMap({ Int32($0.trimmingCharacters(in: .whitespaces)) }) {
            let command = Shell.run("/bin/ps", ["-o", "comm=", "-p", "\(pid)"], timeout: 5).output
            guard command.contains("dumbpipe") else { continue }   // never kill someone else's server
            if olderThan > 0 {
                let age = Shell.run("/bin/ps", ["-o", "etime=", "-p", "\(pid)"], timeout: 5).output
                guard let seconds = secondsRunning(age), seconds >= olderThan else { continue }
            }
            kill(pid, SIGTERM)
            killed.append(pid)
        }
        return killed
    }

    /// ps's elapsed time, "[[days-]hours:]minutes:seconds", in seconds.
    nonisolated static func secondsRunning(_ etime: String) -> TimeInterval? {
        let parts = etime.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard let clock = parts.last, parts.count <= 2 else { return nil }
        let fields = clock.split(separator: ":").map { Double($0) }
        guard fields.count >= 2, !fields.contains(nil) else { return nil }
        let days = parts.count == 2 ? Double(parts[0]) ?? 0 : 0
        return days * 86400 + fields.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    /// The tunnel and helper are up for the Phone Files window only (no video).
    @Published var filesSession = false

    /// `forFiles`: bring up the tunnel and helper for the files window and
    /// stop there, instead of opening the video.
    func connect(forFiles: Bool = false) {
        guard !isBusy, !isConnected else { return }
        if filesSession {
            // Already up for the files window: just open the video.
            if !forFiles { Task { await startMirroring(port: localPort) } }
            return
        }

        let currentTicket = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard currentTicket.hasPrefix("endpoint") else {
            fail("No ticket yet. Use \"Set up over USB\" or paste the ticket from the phone app.")
            return
        }
        guard let adb = adbPath() else { return }
        guard let dumbpipe = Shell.find("dumbpipe") else {
            fail("dumbpipe not found. Install it with: brew install dumbpipe")
            return
        }

        userStopped = false
        notice = nil
        clipboardBridge.stop()   // the session will own the clipboard
        phase = .working("Opening tunnel...")
        let serial = self.serial
        let port = localPort

        Task {
            // The phone may be sitting in Bluetooth-only mode with its tunnel off.
            // Ask it to start one rather than failing with "couldn't reach phone".
            if bluetoothLinked && !phoneTunnelOn {
                phase = .working("Waking the phone's tunnel…")
                if await !wakePhoneTunnel() {
                    fail("The phone didn't start its tunnel. Turn it on from the phone's screen.")
                    return
                }
                // We turned it on, so we turn it off again at Disconnect: the
                // phone goes back to the free Nearby mode it was in.
                tunnelWokenForSession = true
                try? await Task.sleep(nanoseconds: 2_000_000_000)   // let it reach a relay
            }
            _ = await background { Shell.run(adb, ["start-server"]) }
            _ = await background { Shell.run(adb, ["disconnect", serial], timeout: 5) }

            // Step 1: the tunnel (what terminal window 1 did).
            let tunnelProcess = makeTunnelProcess(dumbpipe: dumbpipe)
            tunnelProcess.terminationHandler = { process in
                Task { @MainActor in BridgeController.shared.processEnded(process) }
            }
            do {
                try tunnelProcess.run()
            } catch {
                fail("Couldn't start dumbpipe: \(error.localizedDescription)")
                return
            }
            tunnel = tunnelProcess

            // Step 2: tell the phone to switch USB debugging on for this session.
            // Retried because the tunnel needs a moment to find the phone.
            phase = .working("Waking the phone...")
            var reply: String?
            for _ in 0..<15 {
                if userStopped { return }
                let me = Self.computerName
                reply = await background { Control.send("START by=\(me)", port: port) }
                if reply != nil { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard let startReply = reply else {
                stopProcesses()
                fail("The phone didn't answer. Is the tunnel on in the phone app?")
                return
            }
            appendLog(startReply, source: "phone")
            guard startReply.hasPrefix("OK") else {
                stopProcesses()
                fail("Phone: \(startReply)")
                return
            }
            if forFiles {
                filesSession = true
                phase = .idle
                filesWindow?.model.list(filesWindow?.model.path ?? "")
                return
            }
            await startMirroring(port: port)
        }
    }

    /// Step 3: open the video and control streams and show the window. No adb
    /// involved: the phone's daemon runs scrcpy's server for us.
    private func startMirroring(port: Int) async {
        do {
            phase = .working("Starting mirroring...")
            let window = SessionWindow()
            let session = Session(port: port, player: window.player)
            window.session = session
            // Session logs from its reader threads. The log is @Published, and
            // changing it off the main thread deadlocked SwiftUI against the
            // main thread (the app froze as mirroring started), so hop first.
            session.onLog = { [weak self] line in
                DispatchQueue.main.async { self?.appendLog(line, source: "video") }
            }
            session.onSize = { [weak window] w, h in window?.apply(videoWidth: w, videoHeight: h) }
            session.onClipboard = { [weak self] text in self?.phoneClipboardChanged(text) }
            session.onEnd = { [weak self] message in
                guard let self = self, !self.userStopped else { return }
                self.appendLog("Video stream ended: \(message ?? "")")
                self.disconnect()
            }
            window.onClose = { [weak self] in
                guard let self = self, !self.userStopped else { return }
                self.appendLog("Mirroring window closed.")
                self.disconnect()
            }
            var options = "max_size=\(maxSize) video_bit_rate=\(bitrateMbps)000000"
            if turnScreenOff { options += " power_off_on_close=false" }
            // "playback" capture takes the audio away from the speaker (Android 13+);
            // audio_dup gives it back, i.e. the phone keeps playing too.
            options += mutePhone ? " audio_source=playback" : " audio_source=playback audio_dup=true"
            let finalOptions = options
            let startError: String? = await background {
                do { try session.start(options: finalOptions); return nil } catch { return error.localizedDescription }
            }
            if let startError = startError {
                stopProcesses()
                fail("Couldn't start mirroring: \(startError)")
                return
            }
            if turnScreenOff { session.send(ScrcpyProtocol.displayPower(on: false)) }
            self.session = session
            self.sessionWindow = window
            startClipboardWatch()
            startSessionWatchdog()
            if bluetoothLinked { bluetoothLink.requestStatus() } else { refreshPhoneStatus() }
            // Show in the Dock and ⌘-Tab while the phone window is open.
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            phase = .connected
        }
    }

    // MARK: - Codes

    private var codesWindow: CodesWindow?

    /// Recent codes from texts and email, and Authenticator's, read on request.
    func openCodes() {
        let window = codesWindow ?? CodesWindow()
        codesWindow = window
        window.show()
    }

    /// Asks the phone for Authenticator's codes: over Bluetooth when it's
    /// linked, else over a tunnel that's already up. False if neither.
    func requestCodes() -> Bool {
        if bluetoothLinked {
            bluetoothLink.requestCodes()
            return true
        }
        let port = localPort
        guard TCPStream.portOpen(port) else { return false }
        Task {
            let reply = await background { Control.send("CODES", port: port, timeout: 30) }
            let text = reply.map { $0.hasPrefix("OK ") ? String($0.dropFirst(3)).replacingOccurrences(of: "\u{1e}", with: "\n") : "err failed" }
            PhoneCodes.shared.receive(text ?? "err timeout")
        }
        return true
    }

    // MARK: - Phone files

    private var filesWindow: PhoneFilesWindow?

    /// Browse the phone's shared storage. Without a mirroring session it
    /// brings the tunnel and helper up just for this window, and closing the
    /// window ends that again.
    func openPhoneFiles() {
        guard isPaired else { return }
        let window = filesWindow ?? PhoneFilesWindow(port: localPort)
        filesWindow = window
        window.onClose = { [weak self] in
            guard let self = self, self.filesSession, !self.isConnected, !self.disconnecting else { return }
            self.appendLog("Files window closed; ending the files session.")
            self.disconnect()
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if isConnected || filesSession {
            window.model.list(window.model.path)
        } else if !isBusy {
            window.model.status = "Connecting to the phone…"
            connect(forFiles: true)
        }
    }

    // MARK: - Disconnect

    // MARK: - Session liveness

    private var sessionWatchdog: Timer?
    private var missedPings = 0

    /// Video alone can't tell us the phone is gone: a still screen legitimately
    /// sends nothing for a long time, and dumbpipe keeps the local socket open
    /// even after the far end vanishes. So ask the phone something small every
    /// so often, and give up after two silences.
    private func startSessionWatchdog() {
        stopSessionWatchdog()
        missedPings = 0
        let port = localPort
        sessionWatchdog = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isConnected else { return }
                let reply = await self.background { Control.send("STATUS", port: port, timeout: 6) }
                if reply == nil && !PhoneFiles.transferMoving {
                    self.missedPings += 1
                    if self.missedPings >= 2 {
                        self.appendLog("The phone stopped answering; ending the session.")
                        self.disconnect()
                    }
                } else {
                    self.missedPings = 0
                }
            }
        }
    }

    private func stopSessionWatchdog() {
        sessionWatchdog?.invalidate()
        sessionWatchdog = nil
    }

    // MARK: - Clipboard (both directions, while a session is open)

    private lazy var clipboardBridge = ClipboardBridge(
        onPhoneText: { [weak self] text in self?.phoneClipboardChanged(text) },
        macText: { NSPasteboard.general.string(forType: .string) },
        markSynced: { [weak self] text in self?.lastSyncedText = text })

    /// True while a session is running on a tunnel this Mac switched on.
    private var tunnelWokenForSession = false

    /// Asks the phone (over Bluetooth) to start its tunnel, and waits for it to
    /// say it has. Returns false if it never does.
    private func wakePhoneTunnel() async -> Bool {
        guard bluetoothLinked, !phoneTunnelOn else { return phoneTunnelOn }
        appendLog("Asking the phone to start its tunnel…", source: "bluetooth")
        bluetoothLink.setPhoneTunnel(true)
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if phoneTunnelOn { return true }
        }
        return phoneTunnelOn
    }

    /// Settles "keep ready" between the two devices: the side that changed it
    /// most recently wins, and the stale side is corrected rather than obeyed.
    func reconcileKeepReady(phoneValue: Bool, phoneChangedAt: Double) {
        if phoneChangedAt >= keepReadyChangedAt {
            if phoneValue != keepReady {
                adoptingFromPhone = true
                keepReady = phoneValue
                adoptingFromPhone = false
                appendLog("Took \"keep ready\" = \(phoneValue) from the phone (changed there more recently).")
            }
            keepReadyChangedAt = phoneChangedAt
        } else if phoneValue != keepReady {
            appendLog("Sending \"keep ready\" = \(keepReady) to the phone (changed here more recently).")
            pushKeepReady()
        }
    }

    private func pushKeepReady() {
        bluetoothLink.setKeepReady(keepReady, changedAt: keepReadyChangedAt)
    }

    /// Menu action: look for the phone again, and re-read what it says it can do.
    /// Spins the refresh icon while a refresh is under way.
    @Published var refreshing = false

    /// The refresh button: a fresh connection to the phone. The link can look
    /// "linked" here long after it has actually died, so this always drops
    /// it and connects again; the phone then sends status, Now Playing and
    /// the cover anew, as it does on every new link.
    func refreshBluetooth() {
        guard useBluetooth else {
            notice = "Bluetooth is switched off in Settings."
            return
        }
        refreshing = true
        bluetoothLinked = false
        bluetoothLink.rescan()
        appendLog("Refreshing: reconnecting to the phone", source: "bluetooth")
        refreshPhoneStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.refreshing = false }
    }

    /// Menu action: switch the phone's tunnel on or off from here.
    func togglePhoneTunnel() {
        guard bluetoothLinked else {
            notice = "The phone isn't nearby, so it can't be reached over Bluetooth."
            return
        }
        let turningOff = phoneTunnelOn
        if turningOff && (isConnected || isBusy) {
            // Mirroring can't survive without the tunnel, so close it cleanly
            // rather than leaving a window reading a socket that never answers.
            notice = "Ending the session first: mirroring needs the tunnel."
            disconnect()
        }
        bluetoothLink.setPhoneTunnel(!turningOff)
    }

    // MARK: - What works right now

    enum Capability {
        case working(String)        // green: works, with a short note
        case limited(String)        // amber: works, but with a caveat
        case off(String)            // grey: doesn't work, and why

        var symbol: String {
            switch self {
            case .working: return "checkmark.circle.fill"
            case .limited: return "exclamationmark.circle.fill"
            case .off: return "circle.dotted"
            }
        }
        var detail: String {
            switch self {
            case .working(let s), .limited(let s), .off(let s): return s
            }
        }
    }

    /// Mirroring needs the phone's tunnel: Bluetooth can't carry video.
    var screenCapability: Capability {
        if isConnected { return .working("Mirroring now") }
        if ticket.trimmingCharacters(in: .whitespaces).isEmpty { return .off("Not paired yet") }
        if bluetoothLinked || phoneTunnelOn { return .working("Ready to mirror") }
        return .limited("Needs the phone nearby, or set to Anywhere")
    }

    /// The Mac's own radio is off (not just "phone out of range").
    var macBluetoothOff: Bool { useBluetooth && isPaired && bluetoothState == .off }

    var notificationCapability: Capability {
        if !mirrorNotifications { return .off("Switched off") }
        if bluetoothLinked { return .working("Over Bluetooth") }
        if notificationsAnywhere { return .limited("Phone is far: using the tunnel") }
        return .off(macBluetoothOff ? "Bluetooth is off on this Mac" : "Phone out of Bluetooth range")
    }

    var clipboardCapability: Capability {
        if !syncClipboard { return .off("Switched off") }
        if isConnected { return .working("Both ways, in this session") }
        if bluetoothLinked {
            return phoneDaemonAlive
                ? .working("Both ways, over Bluetooth")
                : .limited("Mac to phone only — turn on \"Keep the phone ready\" for both")
        }
        return .off(macBluetoothOff ? "Bluetooth is off on this Mac" : "Phone out of Bluetooth range")
    }

    // MARK: - Settings sync with the phone
    //
    // Only one setting lives on both sides: "keep ready". The Mac pushes it
    // whenever it changes (if the phone is reachable without dialling out), and
    // pulls the phone's view when the menu opens, so the two can't drift apart
    // if it was changed on the phone's own screen.

    /// Sends the current mode to the phone, but only over a tunnel that already
    /// exists: changing a switch should never start dialling the phone.
    var adoptingFromPhone = false

    private func pushMode() {
        guard !adoptingFromPhone else { return }
        // Bluetooth first: the tunnel is off most of the time now, and this
        // setting used to sit unsent because of that.
        if bluetoothLinked {
            pushKeepReady()
            return
        }
        guard TCPStream.portOpen(localPort) else { return }
        let mode = keepReady ? "MODE keep" : "MODE lock"
        let port = localPort
        Task { _ = await background { Control.send(mode, port: port, timeout: 8) } }
    }

    /// Pulls `keep=` and `paused=` from the phone and reflects them in the menu.
    func refreshPhoneStatus() {
        guard TCPStream.portOpen(localPort) else { return }
        let port = localPort
        Task {
            guard let reply = await background { Control.send("STATUS", port: port, timeout: 8) },
                  reply.hasPrefix("OK") else { return }
            var phoneKeep: Bool?
            var phoneKeepAt: Double = 0
            var phonePaused = false
            for field in reply.split(separator: " ") {
                if field.hasPrefix("keep=") { phoneKeep = field.hasSuffix("true") }
                if field.hasPrefix("keepAt=") { phoneKeepAt = Double(field.dropFirst("keepAt=".count)) ?? 0 }
                if field.hasPrefix("paused=") { phonePaused = field.hasSuffix("true") }
            }
            if let phoneKeep = phoneKeep {
                reconcileKeepReady(phoneValue: phoneKeep, phoneChangedAt: phoneKeepAt)
            }
            phonePausedForBanking = phonePaused
        }
    }

    @Published var phonePausedForBanking = false

    /// Watches which twin apps are open and tells the phone over Bluetooth.
    private lazy var twins = MacTwins { [weak self] packages in
        self?.bluetoothLink.reportOpenTwins(packages)
    }

    private lazy var bluetoothLink = BluetoothLink(
        log: { [weak self] line in Task { @MainActor in self?.appendLog(line, source: "bluetooth") } },
        onNotification: { [weak self] line in Task { @MainActor in self?.showPhoneNotification(line) } },
        onClipboard: { [weak self] text in Task { @MainActor in self?.phoneClipboardChanged(text) } })

    /// The ticket and secret the Bluetooth link was started for.
    private var linkCredentials = ""

    func updateBluetooth() {
        // Asleep: stay off the air until didWake (see watchSleep).
        if sleeping { return }
        guard useBluetooth, isPaired else {
            bluetoothLink.stop()
            bluetoothLinked = false
            bluetoothState = .searching     // not "off": simply not started yet
            linkCredentials = ""
            return
        }
        // Set Up Over USB with a different phone (or a pasted ticket for one):
        // the link was still running for the old phone, and start() on a
        // running link does nothing, so the Mac stayed on the old phone and
        // never even asked the new one to pair. Start over for the new one.
        let credentials = ticket + " " + pairSecret
        if !linkCredentials.isEmpty, linkCredentials != credentials {
            appendLog("New phone paired; dropping the link to the previous one", source: "bluetooth")
            bluetoothLink.stop()
            bluetoothLinked = false
            phoneTunnelOn = false; phoneDaemonAlive = false
            media = [:]; mediaArt = nil
            phoneBattery = nil; phoneModel = ""; phoneMode = ""; phoneNetwork = ""
            phoneVersion = ""; phoneUpdate = "none"; phoneIssues = []; phoneKeyExpiresAt = 0; phoneKeyRenew = "none"
            iconsRequested.removeAll()
        }
        linkCredentials = credentials
        bluetoothLink.onStateChange = { [weak self] state in
            Task { @MainActor in
                guard let self = self else { return }
                self.bluetoothState = state
            }
        }
        // A fresh (or re-verified) link: the phone has no idea what's open here yet.
        bluetoothLink.onVerified = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.twins.report(force: true); self.iconsRequested.removeAll()
                // Who we are, in our own words: the phone's Bluetooth name
                // for a Mac is often just "Mac".
                self.bluetoothLink.hello(name: Self.computerName)
            }
        }
        bluetoothLink.onRemoved = { [weak self] id in
            Task { @MainActor in
                if self?.syncDismissals == true { NotificationBridge.remove(id: id) }
            }
        }
        bluetoothLink.onMedia = { [weak self] fields in
            Task { @MainActor in
                guard let self = self else { return }
                self.media = fields["state"] == "none" ? [:] : fields
                self.mediaReceivedAt = Date()
                self.mediaArt = fields["art"].flatMap { self.artByKey[$0] }
            }
        }
        bluetoothLink.onArt = { [weak self] key, jpeg in
            Task { @MainActor in
                guard let self = self, let image = NSImage(data: jpeg) else { return }
                if self.artByKey.count > 30 { self.artByKey.removeAll() }
                self.artByKey[key] = image
                // Its own song, or the song on screen that came without a cover
                // (the phone sends a late cover by itself).
                if self.media["art"] == key || (!self.media.isEmpty && (self.media["art"] ?? "").isEmpty) {
                    self.media["art"] = key
                    self.mediaArt = image
                }
            }
        }
        bluetoothLink.onCodes = { text in
            Task { @MainActor in PhoneCodes.shared.receive(text) }
        }
        PhoneCodes.shared.request = { [weak self] in self?.requestCodes() ?? false }
        bluetoothLink.onIcon = { [weak self] package, png in
            Task { @MainActor in
                NotificationBridge.cacheIcon(png, for: package)
                self?.appendLog("Cached the icon for \(package).", source: "bluetooth")
            }
        }
        bluetoothLink.onStatus = { [weak self] fields in
            Task { @MainActor in
                guard let self = self else { return }
                let wasOn = self.phoneTunnelOn
                let daemon = fields["daemon"] == "1"
                let tunnel = fields["tunnel"] == "1"
                self.phoneDaemonAlive = daemon
                self.phoneTunnelOn = tunnel
                if let paused = fields["paused"] { self.phonePausedForBanking = paused == "1" }
                if let b = fields["battery"].flatMap(Int.init), b >= 0 { self.phoneBattery = b }
                self.phoneCharging = fields["charging"] == "1"
                if let net = fields["net"] { self.phoneNetwork = net }
                if let model = fields["model"] { self.phoneModel = model.replacingOccurrences(of: "_", with: " ") }
                if let mode = fields["mode"] { self.phoneMode = mode }
                if let ver = fields["ver"] { self.phoneVersion = ver }
                if let upd = fields["upd"] {
                    self.phoneUpdate = upd
                    // Its app is about to restart: reconnect as soon as it goes quiet.
                    if upd.hasPrefix("installing") { self.bluetoothLink.phoneIsRestarting() }
                }
                if let issues = fields["issues"] {
                    self.phoneIssues = issues.split(separator: ",").map(String.init)
                }
                if let exp = fields["keyexp"].flatMap(Double.init) { self.phoneKeyExpiresAt = exp / 1000 }
                if let renew = fields["keyrenew"] { self.phoneKeyRenew = renew }
                if let codes = fields["codes"] { PhoneCodes.shared.sharing = codes == "1" }
                if let keep = fields["keep"] {
                    self.reconcileKeepReady(phoneValue: keep == "1",
                                            phoneChangedAt: Double(fields["keepAt"] ?? "0") ?? 0)
                }
                // Mirroring rides the tunnel, so if the phone drops it the
                // session is already dead: the video socket would otherwise just
                // stall, leaving a frozen window until a read finally times out.
                if wasOn && !tunnel && self.isConnected {
                    self.appendLog("The phone turned its tunnel off; ending the session.")
                    self.disconnect()
                }
            }
        }
        bluetoothLink.onLinkChange = { [weak self] linked in
            Task { @MainActor in
                guard let self = self else { return }
                self.bluetoothLinked = linked
                if !linked {
                    self.phoneDaemonAlive = false; self.phoneTunnelOn = false
                    self.media = [:]; self.phoneBattery = nil
                }
                // Bluetooth covers both while it's in range, so the tunnel-based
                // helpers should stand down, and the clipboard watcher should
                // start (or stop) with the link.
                self.updateNotificationBridge()
                self.updateBackgroundClipboard()
                if linked { self.startClipboardWatch() } else if !self.isConnected { self.stopClipboardWatch() }
            }
        }
        bluetoothLink.start()
    }

    /// This Mac's name as the user set it (System Settings › General › About).
    static var computerName: String {
        (Host.current().localizedName ?? "Mac").replacingOccurrences(of: "\n", with: " ")
    }

    /// Packages whose icon has been asked for over this Bluetooth link.
    private var iconsRequested = Set<String>()

    /// One notification from the phone: "app\ttitle\ttext\tpackage".
    func showPhoneNotification(_ line: String) {
        let parts = line.components(separatedBy: "\t")
        guard parts.count >= 3, mirrorNotifications else { return }
        let package = parts.count > 3 ? parts[3] : ""
        let id = parts.count > 4 ? Int(parts[4]) ?? 0 : 0
        let flags = parts.count > 5 ? parts[5] : ""
        // A sign-in code, when the phone's "Share codes" is on: code, then who it's for.
        let code = parts.count > 6 ? parts[6] : ""
        if !code.isEmpty { PhoneCodes.shared.addRecent(code: code, from: parts.count > 7 ? parts[7] : "", app: parts[0]) }
        // First notification from an app: ask the phone for its icon (a small
        // PNG over Bluetooth, cached for good). This one goes out without it.
        if !package.isEmpty, !NotificationBridge.hasIcon(for: package), bluetoothLinked, !iconsRequested.contains(package) {
            iconsRequested.insert(package)
            bluetoothLink.requestIcon(package)
        }
        NotificationBridge.post(app: parts[0], title: parts[1], body: parts[2], package: package,
                                id: id, replyable: flags.contains("r") && bluetoothLinked, code: code)
    }

    /// A reply typed into a phone notification here.
    func replyOnPhone(id: Int, text: String) {
        guard bluetoothLinked else {
            NotificationBridge.post(app: "Bridge", title: "Reply not sent",
                                    body: "The phone isn't linked over Bluetooth right now.")
            return
        }
        bluetoothLink.reply(id: id, text: text)
        appendLog("Reply sent to the phone.", source: "notify")
    }

    /// Cleared here: clear it on the phone too.
    func dismissOnPhone(id: Int) {
        if syncDismissals, bluetoothLinked { bluetoothLink.dismiss(id: id) }
    }

    // MARK: - Phone app version, its update, and what's wrong with the phone

    /// The phone app's version, from its status ("0.3.2"), or "" before it says.
    @Published var phoneVersion = ""
    /// The phone's own updater: "none", "avail:0.3.2", "dl:0.3.2:45", "paused:…",
    /// "verify:…", "perm:…", "confirm:…", "installing:…" or "failed:…".
    @Published var phoneUpdate = "none"
    /// Problem codes from the phone (see PhoneIssue for the wording).
    @Published var phoneIssues: [String] = [] {
        didSet { notifyNewPhoneIssues() }
    }
    /// When the phone's ADB key lapses unless renewed (seconds since 1970), or 0.
    @Published var phoneKeyExpiresAt: Double = 0
    /// How the phone's latest key renewal went: "none", "busy", "ok", "nowifi",
    /// "refused" or "failed".
    @Published var phoneKeyRenew = "none" {
        didSet {
            guard phoneKeyRenew != oldValue, phoneKeyRenew != "busy", let note = keyRenewNote else { return }
            appendLog(note, source: "phone")
        }
    }
    /// What became of Renew Now, in words, while the phone still reports it.
    var keyRenewNote: String? {
        switch phoneKeyRenew {
        case "busy": return "Renewing on the phone…"
        case "ok": return "Renewed just now."
        case "nowifi": return "Couldn't renew: the phone needs to be on Wi-Fi."
        case "refused": return "Couldn't renew: Android no longer trusts Bridge. Set up over USB again."
        case "failed": return "Couldn't renew. If the phone asks to allow wireless debugging on this network, allow it and try again."
        default: return nil
        }
    }
    /// Which Settings tab to show (menu rows open straight to Updates).
    @Published var settingsTab = "general"

    /// The phone's problems, worded for this Mac, worst first.
    var phoneProblems: [PhoneIssue] {
        phoneIssues.compactMap { PhoneIssue(code: $0) }.sorted { $0.isError && !$1.isError }
    }

    /// Problems already notified about, so each one is announced once, and
    /// again only if it goes away and comes back.
    private var notifiedIssues = Set<String>()

    private func notifyNewPhoneIssues() {
        let current = Set(phoneIssues.map { $0.components(separatedBy: ":")[0] })
        notifiedIssues.formIntersection(current)
        for issue in phoneProblems where issue.worthNotifying && !notifiedIssues.contains(issue.kind) {
            notifiedIssues.insert(issue.kind)
            NotificationBridge.post(app: "Bridge", title: issue.title, body: issue.detail)
        }
    }

    /// The phone's update, as (version, what's happening, percent).
    var phoneUpdateInfo: (version: String, stage: String, percent: Int?)? {
        let parts = phoneUpdate.split(separator: ":").map(String.init)
        guard parts.count >= 2, parts[0] != "none" else { return nil }
        return (parts[1], parts[0], parts.count > 2 ? Int(parts[2]) : nil)
    }

    /// "update install" and friends, over Bluetooth.
    func phoneUpdateCommand(_ verb: String) {
        guard bluetoothLinked else {
            appendLog("Phone update: \(verb) not sent, the phone isn't linked over Bluetooth", source: "update")
            return
        }
        bluetoothLink.phoneCommand("update \(verb)")
    }

    /// Asks the phone to use its ADB key now, which resets Android's expiry timer.
    func renewPhoneKey() {
        guard bluetoothLinked else {
            appendLog("Renew not sent: the phone isn't linked over Bluetooth", source: "phone")
            return
        }
        bluetoothLink.phoneCommand("renew key")
        appendLog("Asked the phone to renew its debugging permission.", source: "phone")
    }

    /// Before an update installs: end any session, stop the background
    /// bridges, Bluetooth and the tunnel, and the adb server if it's ours,
    /// so nothing is left running from the old copy.
    func prepareForUpdate() async {
        appendLog("Stopping the session, tunnel, Bluetooth and adb for the update", source: "update")
        if isConnected || filesSession {
            disconnect()
            for _ in 0..<50 where disconnecting { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        stopClipboardWatch()
        clipboardBridge.stop()
        notificationBridge.stop()
        bluetoothLink.stop()
        stopProcesses()
        // Only the adb server this copy started (it lives inside the bundle
        // being replaced); one from Android Studio or Homebrew is left alone.
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/adb").path
        await Task.detached {
            if Shell.run("/usr/bin/pgrep", ["-f", bundled], timeout: 5).ok {
                _ = Shell.run(bundled, ["kill-server"], timeout: 10)
            }
        }.value
    }

    /// The install didn't go ahead after [prepareForUpdate]: start things again.
    func resumeAfterFailedUpdate() {
        userStopped = false
        updateBluetooth()
        updateNotificationBridge()
        updateBackgroundClipboard()
    }

    // MARK: - Phone status and Now Playing (shown in the menu)

    @Published var phoneBattery: Int?
    @Published var phoneCharging = false
    @Published var phoneNetwork = ""
    @Published var phoneModel = ""
    /// Now Playing fields from the phone, and when they arrived (the position
    /// is extrapolated from then).
    @Published var media: [String: String] = [:]
    @Published var mediaReceivedAt = Date()
    @Published var mediaArt: NSImage?
    private var artByKey: [String: NSImage] = [:]
    /// "nearby" or "anywhere": the mode chosen on the phone.
    @Published var phoneMode = ""

    func mediaCommand(_ command: String) {
        guard bluetoothLinked else {
            appendLog("Media: \(command) not sent, the phone isn't linked over Bluetooth", source: "bluetooth")
            return
        }
        bluetoothLink.media(command)
        appendLog("Media: \(command)", source: "bluetooth")
        // React now instead of waiting a round trip for the phone to confirm;
        // its next update puts things right if the player did something else.
        let now = Date()
        let pos = (Double(media["pos"] ?? "") ?? 0) +
            (media["state"] == "playing" ? now.timeIntervalSince(mediaReceivedAt) * 1000 : 0)
        switch command {
        case "toggle":
            media["state"] = media["state"] == "playing" ? "paused" : "playing"
            media["pos"] = String(Int(pos)); mediaReceivedAt = now
        case "next", "prev":
            media["pos"] = "0"; mediaReceivedAt = now
        default:
            if command.hasPrefix("seek "), let ms = Int(command.dropFirst(5)) {
                media["pos"] = String(ms); mediaReceivedAt = now
            }
        }
    }

    private lazy var notificationBridge = NotificationBridge(
        log: { [weak self] line in Task { @MainActor in self?.appendLog(line, source: "phone") } })

    func updateNotificationBridge() {
        let t = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        // Bluetooth is far cheaper, so only fall back to the tunnel when the
        // phone is out of range and the user asked for notifications anywhere.
        if mirrorNotifications, !bluetoothLinked, notificationsAnywhere, t.hasPrefix("endpoint") {
            notificationBridge.start(ticket: t, port: localPort)
        } else {
            notificationBridge.stop()
        }
    }

    /// The background bridge runs only when enabled AND no window is mirroring.
    func updateBackgroundClipboard() {
        let t = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        if backgroundClipboard, !isConnected, t.hasPrefix("endpoint") {
            clipboardBridge.start(ticket: t, port: localPort)
        } else {
            clipboardBridge.stop()
        }
    }

    private var clipboardTimer: Timer?
    private var lastChangeCount = 0
    private var lastSyncedText: String?   // to break the Mac<->phone echo loop

    /// Watches the Mac clipboard and pushes changes to the phone over whichever
    /// transport is available: the session's control socket while mirroring,
    /// otherwise Bluetooth. Runs whenever either of those exists.
    func startClipboardWatch() {
        stopClipboardWatch()
        guard syncClipboard, isConnected || bluetoothLinked else { return }
        lastChangeCount = NSPasteboard.general.changeCount
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let pb = NSPasteboard.general
            guard pb.changeCount != self.lastChangeCount else { return }
            self.lastChangeCount = pb.changeCount
            guard let text = pb.string(forType: .string), text != self.lastSyncedText else { return }
            self.lastSyncedText = text
            if let session = self.session {
                session.send(ScrcpyProtocol.clipboard(text))
            } else if self.bluetoothLinked {
                self.bluetoothLink.sendClipboard(text)
            }
        }
    }

    private func stopClipboardWatch() {
        clipboardTimer?.invalidate()
        clipboardTimer = nil
    }

    /// The phone copied something; put it on the Mac clipboard (without echoing back).
    private func phoneClipboardChanged(_ text: String) {
        guard syncClipboard, text != lastSyncedText else { return }
        lastSyncedText = text
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastChangeCount = pb.changeCount
    }

    func disconnect() {
        guard !disconnecting else { return }
        disconnecting = true
        let wokeTunnel = tunnelWokenForSession     // read now: the Task below runs later
        tunnelWokenForSession = false
        userStopped = true
        stopSessionWatchdog()
        session?.stop()

        let port = localPort
        let tunnelAlive = tunnel?.isRunning == true
        let viaBluetooth = bluetoothLinked
        let currentTicket = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        let dumbpipe = Shell.find("dumbpipe")
        phase = .working("Ending the session…")

        Task {
            // Bluetooth first. When mirroring ends because the tunnel dropped,
            // talking to the phone *through* that tunnel is waiting on a corpse,
            // which is what used to leave this stuck for minutes.
            if viaBluetooth {
                bluetoothLink.endSession()
                appendLog("Told the phone over Bluetooth.", source: "phone")
                if wokeTunnel {
                    // Back to Nearby: the tunnel was only up for this session.
                    try? await Task.sleep(nanoseconds: 1_000_000_000)   // let the phone finish STOP first
                    bluetoothLink.setPhoneTunnel(false)
                    appendLog("Tunnel off again; the phone is back to Nearby.", source: "phone")
                }
            } else {
                var temp: Process?
                if !tunnelAlive, let dumbpipe = dumbpipe, currentTicket.hasPrefix("endpoint") {
                    let p = makeTunnelProcess(dumbpipe: dumbpipe)
                    try? p.run()
                    temp = p
                }
                // A short, bounded attempt: three tries, five seconds each.
                var reply: String?
                for _ in 0..<3 {
                    reply = await background { Control.send("STOP", port: port, timeout: 5) }
                    if reply != nil { break }
                }
                temp?.terminate()
                appendLog(reply ?? "Couldn't reach the phone to turn USB debugging off. Use the phone's \"USB debugging off\" button.",
                          source: "phone")
            }

            stopProcesses()
            filesSession = false
            phase = .idle
            disconnecting = false
            if syncClipboard && !keepReady {
                // Locking down kills the helper that reads the phone's clipboard,
                // so copying *on the phone* stops reaching the Mac by itself.
                notice = "Phone locked down. Copying on the phone now needs its \"Send clipboard\" tile; turn on \"Keep the phone ready\" to keep it automatic."
            }
            self.startClipboardWatch()         // Bluetooth may still be carrying it
            self.updateBackgroundClipboard()   // resume background sync if enabled
        }
    }

    private var disconnecting = false

    /// Sends one control line to the phone, opening a temporary tunnel if needed.
    func sendCommand(_ command: String, label: String) {
        guard !isBusy else { return }
        let port = localPort
        if tunnel?.isRunning == true {
            Task {
                let reply = await background { Control.send(command, port: port, timeout: 30) }
                appendLog(reply ?? "No reply", source: "phone")
                notice = reply
            }
            return
        }
        let currentTicket = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard currentTicket.hasPrefix("endpoint"), let dumbpipe = Shell.find("dumbpipe") else {
            fail("No ticket, or dumbpipe is missing.")
            return
        }
        phase = .working(label)
        Task {
            let p = makeTunnelProcess(dumbpipe: dumbpipe)
            do { try p.run() } catch { fail("Couldn't start dumbpipe"); return }
            var reply: String?
            for _ in 0..<15 {
                reply = await background { Control.send(command, port: port, timeout: 30) }
                if reply != nil { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            p.terminate()
            appendLog(reply ?? "The phone didn't answer.", source: "phone")
            notice = reply ?? "The phone didn't answer."
            phase = .idle
        }
    }

    /// Called by the app delegate when quitting.
    func stopProcessesNow() {
        userStopped = true
        mirror?.terminate()
        tunnel?.terminate()
    }

    private func stopProcesses() {
        // Clear references first so processEnded() ignores these exits.
        let oldMirror = mirror
        let oldTunnel = tunnel
        mirror = nil
        tunnel = nil
        session?.stop()
        session = nil
        if let w = sessionWindow { sessionWindow = nil; w.onClose = nil; w.close() }
        filesSession = false
        filesWindow?.close()   // it needs the session's tunnel
        NSApp.setActivationPolicy(.accessory)   // back to menu-bar only
        if let m = oldMirror, m.isRunning { m.terminate() }
        if let adb = Shell.find("adb") {
            let serial = self.serial
            DispatchQueue.global().async { _ = Shell.run(adb, ["disconnect", serial], timeout: 5) }
        }
        if let t = oldTunnel, t.isRunning { t.terminate() }
    }

    private func processEnded(_ process: Process) {
        if process === mirror {
            mirror = nil
            if !userStopped {
                appendLog("Mirroring window closed.")
                disconnect()
            }
        } else if process === tunnel {
            tunnel = nil
            if !userStopped, isConnected || filesSession {
                filesSession = false
                stopProcesses()
                fail("Lost the connection to the phone.")
            }
        }
    }
}
