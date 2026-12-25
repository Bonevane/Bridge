import AppKit
import CoreBluetooth
import CryptoKit
import Foundation

/// The short-range link to the phone.
///
/// Notifications and clipboard are a few hundred bytes each, which doesn't
/// justify holding an internet tunnel open all day (measured: ~5.5 MB/hour just
/// in keepalives). Over Bluetooth they cost almost nothing and the phone needs
/// no privileges at all.
///
/// The Mac is the central: it scans for the phone's Bridge service, subscribes
/// to its notify characteristic, and writes to the other one. The phone requires
/// encryption on both, so this only works with a Mac the phone is paired with.
final class BluetoothLink: NSObject {

    /// What the link is doing, so the menu can say so instead of just "not nearby".
    enum LinkState {
        case off             // Bluetooth is switched off on the Mac
        case unauthorized    // macOS hasn't granted Bridge permission
        case searching       // looking for the phone
        case linked          // connected and subscribed
    }

    private(set) var state: LinkState = .off {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((LinkState) -> Void)?
    /// Every time the phone proves itself, including a phone app that
    /// restarted under a connection that stayed up (state stays .linked
    /// then, so onStateChange doesn't fire). Whatever the phone keeps only in
    /// memory (open twin apps, this Mac's name) must be resent here.
    var onVerified: (() -> Void)?
    private static let service = CBUUID(string: "b71d0001-5c8f-4b1e-9a3a-3f1f0a7c9e11")
    private static let txUUID = CBUUID(string: "b71d0002-5c8f-4b1e-9a3a-3f1f0a7c9e11")   // phone → Mac
    private static let rxUUID = CBUUID(string: "b71d0003-5c8f-4b1e-9a3a-3f1f0a7c9e11")   // Mac → phone

    private static let typeNotification: UInt8 = 1
    private static let typeClipboard: UInt8 = 2
    private static let typePing: UInt8 = 3
    private static let typeStatus: UInt8 = 4
    private static let typeCommand: UInt8 = 5
    /// The pairing handshake (see BleLink.kt). Nothing is trusted before it.
    private static let typeAuth: UInt8 = 6
    /// An app's icon, answering `icon <package>`: "package\t<base64 PNG>".
    private static let typeIcon: UInt8 = 7
    /// A mirrored notification left the phone: "<id>".
    private static let typeRemoved: UInt8 = 8
    /// Now Playing: tab-separated key=value pairs, or "state=none" (MediaRelay.kt).
    private static let typeMedia: UInt8 = 9
    /// Album art: "<key>\t<base64 JPEG>".
    private static let typeArt: UInt8 = 10
    /// Authenticator codes, answering `codes`: "ok <phone ms>" then
    /// "account\tcode" lines, or "err <why>" (Codes.kt).
    private static let typeCodes: UInt8 = 11
    private static let typeShared: UInt8 = 12
    /// The phone's wallpaper, answering `wallpaper` (LockPicture.kt).
    private static let typeWallpaper: UInt8 = 13
    /// Part of a copied picture, both ways: "<picture> <part> <parts> <mime>\n<bytes>" (PictureParts.kt).
    private static let typePicture: UInt8 = 14

    private var central: CBCentralManager?
    private var phone: CBPeripheral?
    private var rx: CBCharacteristic?
    private var inbox: [UInt8] = []
    private var wanted = false
    private var watchdog: Timer?
    /// When the phone last said anything. Its heartbeat arrives every 30 s.
    private var lastHeard = Date.distantPast
    /// When we last asked a quiet phone to speak (see ensureScanning).
    private var probedAt: Date?
    /// Our half of the handshake: the nonce the phone must sign back.
    private var ourNonce: String?
    /// The challenge it goes with.
    private var theirNonce: String?
    /// Subscribe attempts refused for want of pairing, on this connection.
    private var subscribeRetries = 0
    /// Set once the phone has proved it knows the pairing secret.
    private var verified = false

    private let log: (String) -> Void
    private let onNotification: (String) -> Void
    private let onClipboard: (String) -> Void
    /// What the phone says about itself: every field it reports, by name.
    var onStatus: (([String: String]) -> Void)?
    /// An app icon from the phone (package name, PNG bytes).
    var onIcon: ((String, Data) -> Void)?
    /// A notification's id when the phone clears it.
    var onRemoved: ((Int) -> Void)?
    /// Now Playing fields (title, artist, state, pos, dur…).
    var onMedia: (([String: String]) -> Void)?
    /// Album art: its key and JPEG bytes.
    var onArt: ((String, Data) -> Void)?
    /// The phone's answer to `codes`, as text (see typeCodes).
    var onCodes: ((String) -> Void)?
    /// Files shared to Bridge on the phone are waiting: "<count>\t<bytes>\t<first name>".
    var onShared: ((String) -> Void)?

    /// A picture copied on the phone: its bytes, and whether it's a PNG (else JPEG).
    var onPicture: ((Data, Bool) -> Void)?
    /// The one coming in, by part, and the pieces of the one going out.
    private var picture: (id: String, parts: [Data?]) = ("", [])
    private var pieces: [Data] = []
    private var picturesStarted = Date()

    /// The phone's wallpaper, see PhonePicture.
    var onWallpaper: ((String) -> Void)?

    /// True while the phone is connected and subscribed.
    private(set) var isLinked = false {
        didSet { if isLinked != oldValue { onLinkChange?(isLinked) } }
    }
    var onLinkChange: ((Bool) -> Void)?

    init(log: @escaping (String) -> Void,
         onNotification: @escaping (String) -> Void,
         onClipboard: @escaping (String) -> Void) {
        self.log = log
        self.onNotification = onNotification
        self.onClipboard = onClipboard
        super.init()
    }

    func start() {
        guard !wanted else { return }
        wanted = true
        switch CBCentralManager.authorization {
        case .denied, .restricted:
            state = .unauthorized
            log("Bluetooth: Bridge isn't allowed to use Bluetooth (System Settings › Privacy & Security).")
        case .notDetermined:
            log("Bluetooth: asking macOS for permission…")
        default:
            break
        }
        // Created lazily: making a CBCentralManager is what triggers macOS's
        // Bluetooth permission prompt, so don't do it until it's wanted.
        central = CBCentralManager(delegate: self, queue: nil)
        // The phone's GATT server goes away whenever its app restarts, and
        // CoreBluetooth can sit on a stale peripheral for a long time before it
        // notices. Re-check every 10 s and start scanning again if we're adrift.
        watchdog = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.ensureScanning()
        }
    }

    /// Starts the hunt again from scratch: drops anything half-connected and
    /// rescans. What the menu's refresh button calls.
    func rescan() {
        guard let central = central, central.state == .poweredOn else { return }
        if let stale = phone { central.cancelPeripheralConnection(stale) }
        phone = nil
        rx = nil
        isLinked = false
        state = .searching
        central.stopScan()
        central.scanForPeripherals(withServices: [Self.service])
        log("Bluetooth: looking again")
    }

    func stop() {
        wanted = false
        watchdog?.invalidate()
        watchdog = nil
        if let phone = phone { central?.cancelPeripheralConnection(phone) }
        central?.stopScan()
        phone = nil
        rx = nil
        isLinked = false
    }

    /// Drops anything stale and makes sure a scan is running when not linked.
    private func ensureScanning() {
        guard wanted, let central = central, central.state == .poweredOn else { return }
        // A link can look alive long after the phone's app was replaced: the
        // Bluetooth connection survives even though the service behind it is
        // gone. Missing two heartbeats means it's really finished.
        // The phone's 30 s heartbeat is a timer, and an idle phone's CPU
        // sleeps, timers with it: the radio keeps the link but the app goes
        // quiet. Dropping it after 90 s of silence meant tearing down a
        // healthy link and redialling every ~100 s all night (and waking the
        // phone each time). So ask first: a write from us wakes the phone's
        // app, which answers with its status. Only no answer to that is dead.
        let silent = Date().timeIntervalSince(lastHeard)
        if isLinked, let expected = restartExpectedAt {
            if silent > 8 {
                log("Bluetooth: the phone app is restarting for its update; reconnecting")
                restartExpectedAt = nil
                probedAt = nil
                isLinked = false
            } else if Date().timeIntervalSince(expected) > 300 {
                restartExpectedAt = nil      // it never happened; back to normal
            }
        }
        if isLinked, silent > 60 {
            if let asked = probedAt, asked > lastHeard {
                if Date().timeIntervalSince(asked) > 20 {
                    log("Bluetooth: phone didn't answer, reconnecting")
                    probedAt = nil
                    isLinked = false
                }
            } else {
                probedAt = Date()
                requestStatus()
            }
        }
        guard !isLinked else { return }
        // A connection that's mid-handshake is not stale: give it the tick
        // after this one before treating it as dead. Without this the watchdog
        // tore down every link between "subscribed" and "verified".
        if let stale = phone {
            if stale.state == .connected, Date().timeIntervalSince(lastHeard) < 20 { return }
            central.cancelPeripheralConnection(stale)
            self.phone = nil
            rx = nil
        }
        if !central.isScanning {
            central.scanForPeripherals(withServices: [Self.service])
        }
    }

    /// Sends the Mac's clipboard to the phone. A normal Android app is allowed
    /// to *write* the clipboard in the background, so this needs no daemon.
    func sendClipboard(_ text: String) {
        send(type: Self.typeClipboard, text: text)
    }

    /// Whether pictures copied on the phone should come here.
    func wantPictures(_ on: Bool) {
        send(type: Self.typeCommand, text: "pictures \(on ? "on" : "off")")
    }

    /// A copied picture for the phone. It goes in small pieces, without waiting
    /// for each to be confirmed (much faster), and only as fast as the radio takes
    /// them, so anything else can go in between.
    func sendPicture(_ data: Data, mime: String) {
        guard isLinked, let phone = phone else { return }
        let id = String(UInt32.random(in: 0...UInt32.max), radix: 36), size = 6000
        let count = (data.count + size - 1) / size
        let room = max(20, phone.maximumWriteValueLength(for: .withoutResponse) - 2)
        pieces = (0..<count).flatMap { i -> [Data] in
            let part = data.dropFirst(i * size).prefix(size)
            let bytes = Array("\(id) \(i) \(count) \(mime)\n".utf8) + part
            return stride(from: 0, to: bytes.count, by: room).map { at in
                let end = min(at + room, bytes.count)
                return Data([Self.typePicture, end < bytes.count ? 1 : 0] + bytes[at..<end])
            }
        }
        picturesStarted = Date()
        sendPieces()
    }

    private func sendPieces() {
        guard let phone = phone, let rx = rx, isLinked else { pieces = []; return }
        var sent = 0
        while sent < pieces.count, phone.canSendWriteWithoutResponse {
            phone.writeValue(pieces[sent], for: rx, type: .withoutResponse)
            sent += 1
        }
        pieces.removeFirst(sent)        // the rest when the radio is ready again
        if sent > 0, pieces.isEmpty {
            log(String(format: "Bluetooth: picture sent in %.1f s", Date().timeIntervalSince(picturesStarted)))
        }
    }

    private func receivePicturePart(_ message: [UInt8]) {
        guard let line = message.prefix(100).firstIndex(of: 10) else { return }
        let head = String(decoding: message[..<line], as: UTF8.self).split(separator: " ").map(String.init)
        guard head.count == 4, let part = Int(head[1]), let count = Int(head[2]), (1...200).contains(count),
              (0..<count).contains(part) else { return }
        if picture.id != head[0] || picture.parts.count != count { picture = (head[0], Array(repeating: nil, count: count)) }
        picture.parts[part] = Data(message[(line + 1)...])
        guard !picture.parts.contains(where: { $0 == nil }) else { return }
        let whole = picture.parts.reduce(into: Data()) { $0.append($1!) }
        picture = ("", [])
        // WebP saves time on the way, but few Mac apps can paste it.
        if head[3] == "image/webp" {
            guard let png = NSBitmapImageRep(data: whole)?.representation(using: .png, properties: [:]) else { return }
            onPicture?(png, true)
        } else {
            onPicture?(whole, head[3] == "image/png")
        }
    }

    /// Asks the phone to switch its internet tunnel on or off. This is what lets
    /// the phone idle in the free Bluetooth-only mode until mirroring is wanted.
    func setPhoneTunnel(_ on: Bool) {
        send(type: Self.typeCommand, text: on ? "tunnel on" : "tunnel off")
    }

    /// Tells the phone which apps with an Android twin are open here, as
    /// Android package names, so it can hold back duplicate notifications.
    func reportOpenTwins(_ packages: Set<String>) {
        send(type: Self.typeCommand, text: "macapps " + packages.sorted().joined(separator: " "))
    }

    /// Asks the phone to report its state now, rather than waiting for the
    /// next 30-second heartbeat.
    func requestStatus() {
        send(type: Self.typeCommand, text: "status")
    }

    /// Pushes the "keep ready" choice to the phone. Works with no tunnel.
    func setKeepReady(_ on: Bool, changedAt: Double) {
        send(type: Self.typeCommand,
             text: "keep \(on ? "on" : "off") at=\(Int64(changedAt))")
    }

    /// Asks the phone for an app's icon, to show with its notifications.
    /// Comes back once as a small PNG and is cached for good.
    func requestIcon(_ package: String) {
        send(type: Self.typeCommand, text: "icon \(package)")
    }

    /// The refresh button: the phone resends its status, Now Playing and cover.
    func sync() {
        send(type: Self.typeCommand, text: "sync")
    }

    /// Asks the phone for Authenticator's codes; the answer comes to onCodes.
    func requestCodes() {
        send(type: Self.typeCommand, text: "codes")
    }

    /// Tells the phone this computer's name, for its Computers list and chips.
    func hello(name: String) {
        send(type: Self.typeCommand, text: "hello mac \(name)")
    }

    /// Answers notification `id` on the phone, through its own Reply action.
    func reply(id: Int, text: String) {
        let line = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        send(type: Self.typeCommand, text: "reply \(id) \(line)")
    }

    /// Cleared here, so clear it on the phone.
    func dismiss(id: Int) {
        send(type: Self.typeCommand, text: "dismiss \(id)")
    }

    /// "play", "pause", "toggle", "next", "prev" or "seek <ms>".
    func media(_ command: String) {
        send(type: Self.typeCommand, text: "media \(command)")
    }

    /// "update check|install|pause|cancel" for the phone app's own updater,
    /// "renew key", "pause", "resume", "mode anywhere|nearby" or "wallpaper":
    /// things the phone does by itself once asked.
    func phoneCommand(_ text: String) {
        send(type: Self.typeCommand, text: text)
    }

    /// The phone said it's about to restart for an update. Its app goes away
    /// while the Bluetooth connection lingers, so stop waiting for the usual
    /// two missed heartbeats and reconnect as soon as it goes quiet.
    func phoneIsRestarting() {
        restartExpectedAt = Date()
    }
    private var restartExpectedAt: Date?

    /// Tells the phone the session is over, so it can turn USB debugging off.
    /// Bluetooth is the right channel for this: the tunnel is often exactly what
    /// has just died.
    func endSession() {
        send(type: Self.typeCommand, text: "session over")
    }

    private func send(type: UInt8, text: String) {
        guard let phone = phone, let rx = rx else { return }
        // Leave room for the 3-byte ATT header plus our own 2-byte prefix.
        let room = max(20, phone.maximumWriteValueLength(for: .withResponse) - 2)
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let size = min(room, bytes.count - offset)
            let more: UInt8 = (offset + size < bytes.count) ? 1 : 0
            let chunk = [type, more] + bytes[offset..<(offset + size)]
            phone.writeValue(Data(chunk), for: rx, type: .withResponse)
            offset += size
        }
    }

    /// "challenge <nonce>": answer with our HMAC and a nonce of our own.
    /// "ok <hmac>": the phone signed our nonce; now, and only now, it's ours.
    private func handshake(_ text: String) {
        let words = text.split(separator: " ").map(String.init)
        let secret = Keychain.get("pairSecret") ?? ""
        guard words.count == 2, !secret.isEmpty else {
            log("Bluetooth: can't answer the phone's challenge (no pairing secret; set up over USB)")
            return
        }
        switch words[0] {
        case "challenge":
            // The phone says it again when our answer is late. The same answer
            // then: a new nonce would spoil the "ok" that may be on its way.
            let nonce = words[1] == theirNonce ? ourNonce ?? Self.nonce() : Self.nonce()
            theirNonce = words[1]
            ourNonce = nonce
            send(type: Self.typeCommand, text: "auth \(Self.hmac(secret, words[1])) \(nonce)")
        case "ok":
            guard let nonce = ourNonce, Self.hmac(secret, nonce) == words[1] else {
                log("Bluetooth: the phone failed our challenge; dropping it")
                if let phone = phone { central?.cancelPeripheralConnection(phone) }
                return
            }
            ourNonce = nil
            verified = true
            isLinked = true
            state = .linked
            lastHeard = Date()
            log("Bluetooth: linked to the phone (verified)")
            onVerified?()
        default:
            break
        }
    }

    /// The tag our phone advertises: the first 4 bytes of HMAC(secret, "bridge-advertise").
    static func advertTag(_ secret: String) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("bridge-advertise".utf8), using: SymmetricKey(data: Data(secret.utf8)))
        return Data(Data(mac).prefix(4))
    }

    private static func hmac(_ secret: String, _ message: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        return HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func nonce() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Reassembles a chunked message from the phone.
    private func receive(_ data: Data) {
        lastHeard = Date()
        guard data.count >= 2 else { return }
        let type = data[data.startIndex]
        let more = data[data.startIndex + 1] == 1
        inbox.append(contentsOf: data.dropFirst(2))
        guard !more else { return }
        let message = inbox
        inbox.removeAll(keepingCapacity: true)
        if type == Self.typePicture {
            if verified { receivePicturePart(message) }
            return
        }
        let text = String(decoding: message, as: UTF8.self)
        if type == Self.typeAuth {
            handshake(text)
            return
        }
        guard verified else { return }          // nothing from an unverified phone counts
        switch type {
        case Self.typeNotification: onNotification(text)
        case Self.typeClipboard: onClipboard(text)
        case Self.typePing: break        // liveness only
        case Self.typeCodes: onCodes?(text)
        case Self.typeShared: onShared?(text)
        case Self.typeWallpaper: onWallpaper?(text)
        case Self.typeRemoved:
            if let id = Int(text.trimmingCharacters(in: .whitespaces)) { onRemoved?(id) }
        case Self.typeMedia:
            let fields = Dictionary(text.split(separator: "\t").compactMap { field -> (String, String)? in
                let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
            }, uniquingKeysWith: { _, last in last })
            onMedia?(fields)
        case Self.typeArt:
            let parts = text.split(separator: "\t", maxSplits: 1)
            if parts.count == 2, let jpeg = Data(base64Encoded: String(parts[1])) {
                onArt?(String(parts[0]), jpeg)
            }
        case Self.typeIcon:
            let parts = text.split(separator: "\t", maxSplits: 1)
            if parts.count == 2, let png = Data(base64Encoded: String(parts[1])) {
                onIcon?(String(parts[0]), png)
            }
        case Self.typeStatus:
            let fields = Dictionary(uniqueKeysWithValues: text.split(separator: " ").compactMap { field -> (String, String)? in
                // Keep empty values: "issues=" means "no problems any more",
                // and dropping it left the last warning on screen for good.
                let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
            })
            onStatus?(fields)
        default: break
        }
    }
}

extension BluetoothLink: CBCentralManagerDelegate, CBPeripheralDelegate {

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { sendPieces() }

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        switch manager.state {
        case .poweredOn:
            guard wanted else { return }
            state = .searching
            manager.scanForPeripherals(withServices: [Self.service])
            log("Bluetooth: looking for the phone")
        case .unauthorized:
            state = .unauthorized
            log("Bluetooth: macOS hasn't given Bridge permission")
        case .poweredOff:
            state = .off
            log("Bluetooth: turned off")
            isLinked = false
        case .unsupported:
            state = .off
            log("Bluetooth: not supported on this Mac")
        case .unknown, .resetting:
            // Still starting up, or waiting on the permission prompt. Saying
            // "off" here was a lie, and hid a pending prompt behind a wrong label.
            state = .searching
        @unknown default:
            break
        }
    }

    func centralManager(_ manager: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // Anyone can advertise our service UUID, but the handshake is what
        // decides; a wrong phone is dropped in a second. Pinning the last
        // verified identifier here was a mistake: after the bond is forgotten
        // and remade, the phone gets a new identifier, and the Mac then
        // ignored the real phone forever. So: connect to whoever advertises,
        // and let the challenge sort it out.
        // ...except a phone that says outright it belongs to another pairing:
        // its advert carries a tag from its secret (Pairing.advertTag). With
        // two Bridge phones nearby, dialling the wrong one over and over kept
        // the right one from ever being reached. A phone without the tag
        // (older app) still gets the handshake.
        if let maker = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           maker.count >= 6, maker[maker.startIndex] == 0xFF, maker[maker.startIndex + 1] == 0xFF,
           let secret = Keychain.get("pairSecret"), !secret.isEmpty,
           Data(maker.dropFirst(2).prefix(4)) != Self.advertTag(secret) {
            return
        }
        manager.stopScan()
        phone = peripheral
        peripheral.delegate = self
        manager.connect(peripheral)
    }

    func centralManager(_ manager: CBCentralManager, didConnect peripheral: CBPeripheral) {
        subscribeRetries = 0
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        isLinked = false
        verified = false
        rx = nil
        // The reason matters: "out of range" is a guess. CoreBluetooth gives a
        // code (6 = timeout, 7 = peer closed, 13 = we closed it).
        log("Bluetooth: disconnected" + (error.map { " (\(($0 as NSError).code): \($0.localizedDescription))" } ?? " (by this Mac)"))
        if wanted {
            state = .searching
            manager.scanForPeripherals(withServices: [Self.service])
        }
    }

    func centralManager(_ manager: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if wanted { manager.scanForPeripherals(withServices: [Self.service]) }
    }

    /// The phone's app was replaced or restarted: the connection stays up, but
    /// what we subscribed to is gone. Drop it and link afresh, rather than
    /// notice the silence more than a minute later.
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidated: [CBService]) {
        guard peripheral === phone, invalidated.contains(where: { $0.uuid == Self.service }) else { return }
        log("Bluetooth: Bridge restarted on the phone; linking again")
        isLinked = false
        central?.cancelPeripheralConnection(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else { return }
        peripheral.discoverCharacteristics([Self.txUUID, Self.rxUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == Self.txUUID {
                peripheral.setNotifyValue(true, for: characteristic)
            } else if characteristic.uuid == Self.rxUUID {
                rx = characteristic
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            log("Bluetooth: \(error.localizedDescription)")
            // Refused for want of pairing: the phone (or macOS) is asking to pair
            // right now. Try again once that has had a moment, rather than
            // waiting for the watchdog to tear the link down and start over.
            let code = (error as NSError).code
            let needsPairing = code == CBATTError.insufficientAuthentication.rawValue ||
                code == CBATTError.insufficientEncryption.rawValue
            if needsPairing, subscribeRetries < 20 {   // ~80 s: two prompts take a person a while
                subscribeRetries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak peripheral, weak characteristic] in
                    guard let self = self, let peripheral = peripheral, let characteristic = characteristic,
                          peripheral.state == .connected, !self.verified else { return }
                    self.log("Bluetooth: trying to subscribe again (pairing)")
                    self.lastHeard = Date()   // keep the watchdog off it meanwhile
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
            return
        }
        subscribeRetries = 0
        // Subscribed is not yet linked: the phone now challenges us, and we it.
        verified = false
        if characteristic.isNotifying {
            lastHeard = Date()
            log("Bluetooth: subscribed; waiting for the phone's challenge")
        } else {
            isLinked = false
            state = .searching
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let data = characteristic.value else { return }
        receive(data)
    }
}
