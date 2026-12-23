import AppKit
import Foundation
import UserNotifications

/// Shows the phone's notifications on the Mac.
///
/// Keeps a `NOTIF` stream open to the phone and posts each line it receives as
/// a real macOS notification. The phone side is an ordinary notification
/// listener, so this keeps working with USB debugging off.
final class NotificationBridge {
    private var thread: Thread?
    private var stream: TCPStream?
    private var ownTunnel: Process?
    private var enabled = false
    private var warnedAboutAccess = false
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    func start(ticket: String, port: Int) {
        guard !enabled else { return }
        enabled = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error {
                self.log("Notifications: \(error.localizedDescription)")
            } else if !granted {
                self.log("macOS refused permission to show notifications.")
            }
        }
        let t = Thread { [weak self] in self?.run(ticket: ticket, port: port) }
        thread = t
        t.start()
    }

    func stop() {
        enabled = false
        stream?.closeStream(); stream = nil
        ownTunnel?.terminate(); ownTunnel = nil
    }

    private func run(ticket: String, port: Int) {
        while enabled {
            var startedOwn = false
            if !TCPStream.portOpen(port), let dumbpipe = Shell.find("dumbpipe"), ticket.hasPrefix("endpoint") {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: dumbpipe)
                p.arguments = ["connect-tcp", "--addr", "127.0.0.1:\(port)", ticket]
                p.environment = Shell.environment
                TunnelWatch.watch(p, port: port, log: log)
                try? p.run()
                ownTunnel = p; startedOwn = true
                Thread.sleep(forTimeInterval: 3)
            }
            let connected = listen(port: port)
            if startedOwn { ownTunnel?.terminate(); ownTunnel = nil }
            // The port may still be held by a tunnel that leads nowhere (the
            // app's, or one left over): if the phone doesn't answer through
            // it, clear it so the next round starts a fresh one.
            if enabled && !startedOwn { TunnelWatch.checkNow(port: port, log: log) }
            // Back off when the phone isn't answering, so an unreachable phone
            // doesn't mean spawning a tunnel every few seconds all day.
            if enabled { Thread.sleep(forTimeInterval: connected ? 5 : 60) }
        }
    }

    /// Returns true if it actually got a stream, so the caller knows how long to wait.
    @discardableResult
    private func listen(port: Int) -> Bool {
        // The phone sends a blank line every 30 s, so 75 s of silence means
        // the tunnel died under us (dumbpipe keeps the local socket open when
        // it loses the relay, so the read would otherwise wait forever).
        guard let s = try? TCPStream(port: port, timeout: 75) else { return false }
        do {
            try s.write("NOTIF\n")
            let reply = try s.readLine()
            guard reply.hasPrefix("OK") else {
                // Usually "notification access not granted on the phone". Keep
                // retrying quietly: the user may grant it at any moment, and
                // giving up here would mean it silently never starts.
                if !warnedAboutAccess {
                    log(reply)
                    warnedAboutAccess = true
                }
                s.closeStream()
                return false
            }
        } catch { s.closeStream(); return false }
        stream = s
        warnedAboutAccess = false
        log("Mirroring phone notifications.")

        while enabled {
            guard let line = try? s.readLine() else { break }   // nil = phone gone, or 75 s of silence
            if line.isEmpty { continue }                            // keepalive
            let parts = line.components(separatedBy: "\t")
            guard parts.count >= 3 else { continue }
            let code = parts.count > 6 ? parts[6] : ""
            if !code.isEmpty {
                let from = parts.count > 7 ? parts[7] : ""
                DispatchQueue.main.async { PhoneCodes.shared.addRecent(code: code, from: from, app: parts[0]) }
            }
            Self.post(app: parts[0], title: parts[1], body: parts[2], package: parts.count > 3 ? parts[3] : "", code: code)
        }
        s.closeStream()
        stream = nil
        return true
    }


    /// Where the phone's app icons are cached, one PNG per package.
    static var iconDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Bridge/icons", isDirectory: true)
    }

    static func iconURL(for package: String) -> URL {
        iconDirectory.appendingPathComponent("\(package).png")
    }

    static func hasIcon(for package: String) -> Bool {
        !package.isEmpty && FileManager.default.fileExists(atPath: iconURL(for: package).path)
    }

    static func cacheIcon(_ png: Data, for package: String) {
        try? FileManager.default.createDirectory(at: iconDirectory, withIntermediateDirectories: true)
        try? png.write(to: iconURL(for: package))
    }

    /// Posts one phone notification on the Mac. Shared by both transports
    /// (Bluetooth when the phone is nearby, the tunnel when it isn't).
    /// With a cached icon for the app, it rides along as the attachment
    /// thumbnail: the app icon slot itself always belongs to Bridge, that's
    /// how macOS works.
    ///
    /// `id` (from the phone) makes an update replace the notification (a
    /// chat's next message) instead of stacking, lets the phone take it down
    /// when it's cleared there, and is what Reply and dismiss refer to.
    static func post(app: String, title: String, body: String, package: String = "",
                     id: Int = 0, replyable: Bool = false, code: String = "") {
        let content = UNMutableNotificationContent()
        // The app name is the most useful thing to lead with; the phone's own
        // title goes in the subtitle so both are visible.
        content.title = app
        content.subtitle = title
        content.body = body
        content.sound = nil
        if id > 0 {
            content.userInfo = ["phoneId": id]
            content.categoryIdentifier = replyable ? Category.reply : Category.plain
        }
        // A sign-in code gets a Copy Code button (next to Reply if it has one).
        if !code.isEmpty {
            content.userInfo["code"] = code
            content.categoryIdentifier = replyable ? Category.codeReply : Category.code
        }
        if hasIcon(for: package) {
            // UNNotificationAttachment takes the file over (it moves it), so
            // hand it a copy and keep the cache.
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("bridge-\(UUID().uuidString).png")
            if (try? FileManager.default.copyItem(at: iconURL(for: package), to: copy)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: package, url: copy, options: nil) {
                content.attachments = [attachment]
            }
        }
        let identifier = id > 0 ? "phone-\(id)" : UUID().uuidString
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// The phone cleared it: take it out of Notification Center too.
    static func remove(id: Int) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["phone-\(id)"])
    }

    enum Category {
        static let reply = "phone.reply"
        static let plain = "phone.plain"
        static let code = "phone.code"
        static let codeReply = "phone.code.reply"
    }

    /// The Reply box, and "tell us when it's dismissed" (customDismissAction),
    /// so clearing a notification here clears it on the phone.
    static func registerCategories() {
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Reply")
        let copy = UNNotificationAction(identifier: "copyCode", title: "Copy Code", options: [])
        let open = UNNotificationAction(identifier: "openOnPhone", title: "Open App", options: [.foreground])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Category.code, actions: [copy, open], intentIdentifiers: [],
                                   options: [.customDismissAction]),
            UNNotificationCategory(identifier: Category.codeReply, actions: [copy, reply, open], intentIdentifiers: [],
                                   options: [.customDismissAction]),
            UNNotificationCategory(identifier: Category.reply, actions: [reply, open], intentIdentifiers: [],
                                   options: [.customDismissAction]),
            UNNotificationCategory(identifier: Category.plain, actions: [open], intentIdentifiers: [],
                                   options: [.customDismissAction]),
        ])
    }

    /// macOS only shows notifications once the user has allowed them.
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}

/// Hears what the user does with a phone notification: a typed reply, or
/// clearing it. Set as the notification center's delegate at launch.
final class PhoneNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = PhoneNotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        if response.actionIdentifier == "copyCode",
           let code = response.notification.request.content.userInfo["code"] as? String {
            Task { @MainActor in PhoneCodes.shared.copy(code) }
            return
        }
        guard let id = response.notification.request.content.userInfo["phoneId"] as? Int else { return }
        if let typed = response as? UNTextInputNotificationResponse {
            let text = typed.userText
            Task { @MainActor in BridgeController.shared.replyOnPhone(id: id, text: text) }
        } else if response.actionIdentifier == UNNotificationDismissActionIdentifier {
            Task { @MainActor in BridgeController.shared.dismissOnPhone(id: id) }
        } else if response.actionIdentifier == "openOnPhone" {
            // Only when asked for from the notification's menu; a plain click
            // opens nothing. Opens the chat or email it's about, in the phone window.
            Task { @MainActor in BridgeController.shared.openOnPhone(id: id) }
        }
    }

    /// Show phone notifications even while Bridge's own window is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
