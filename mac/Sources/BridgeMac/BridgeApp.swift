import AppKit
import UserNotifications
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // One Bridge at a time. macOS normally refuses a second copy, but not
        // one launched from a different path (build/Bridge.app beside the
        // installed one). Two would both link to the phone over Bluetooth and
        // fight over the tunnel port. Hand over to the running one and quit.
        if let id = Bundle.main.bundleIdentifier,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
               .first(where: { $0 != NSRunningApplication.current }) {
            other.activate()
            NSApp.terminate(nil)
            return
        }
        // Menu-bar only: no Dock icon.
        NSApp.setActivationPolicy(.accessory)
        _ = sigterm
        statusItem = StatusItemController(bridge: BridgeController.shared)
        // The menu gets out of the way of a window it opened.
        BridgeController.shared.onWindowOpened = { [weak self] in self?.statusItem?.closePanel() }
        if !BridgeController.shared.isPaired { BridgeController.shared.openSetup() }
        // Resume the background helpers the user had switched on.
        NotificationBridge.requestPermission()
        UNUserNotificationCenter.current().delegate = PhoneNotificationDelegate.shared
        NotificationBridge.registerCategories()
        BridgeController.shared.updateBluetooth()
        BridgeController.shared.updateNotificationBridge()
        BridgeController.shared.updateBackgroundClipboard()
        // Daily update check (if allowed), and "updated" once after an update.
        MacUpdater.shared.start()
        Report.shared.startRetrying()

        // Settings and About are ordinary windows that need a Dock icon while
        // open. When the last one closes, go back to menu-bar only. Watching
        // the windows themselves is the only reliable hook: SwiftUI hides the
        // Settings window rather than destroying its view, so `onDisappear`
        // doesn't fire, and the About panel isn't SwiftUI at all.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                               object: nil, queue: .main) { [weak self] note in
            let closing = note.object as? NSWindow
            // A beat later, not now: the menu that opened About closes first,
            // and checking at that instant found nothing open and hid the
            // About panel the moment it appeared.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self?.hideDockIconIfNothingOpen(except: closing)
            }
        }
    }

    private func hideDockIconIfNothingOpen(except closing: NSWindow?) {
        let stillOpen = NSApp.windows.contains { window in
            // Titled and visible: Settings, About (which is an NSPanel, so
            // don't exclude panels), a phone window. The menu-bar dropdown is
            // borderless and so falls out on its own.
            window !== closing && window.isVisible && window.styleMask.contains(.titled)
        }
        if !stillOpen && NSApp.activationPolicy() == .regular { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        PhoneFilesModel.quitting = true
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        BridgeController.shared.stopProcessesNow()
    }

    /// A `kill`/`pkill` sends SIGTERM, which skips `applicationWillTerminate`,
    /// and the tunnel child then outlives us and keeps port 7555 for days.
    /// Route the signal through a normal quit so the children go too.
    private lazy var sigterm: DispatchSourceSignal = {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            BridgeController.shared.stopProcessesNow()
            NSApp.terminate(nil)
        }
        source.resume()
        return source
    }()

    private var statusItem: StatusItemController?
}

@main
struct BridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var bridge = BridgeController.shared

    var body: some Scene {
        // The Settings *scene* (not a plain Window) is what makes macOS draw the
        // real preferences toolbar: big icons above labels, like System Settings.
        Settings {
            SettingsView(bridge: bridge)
        }
        .onlyWhenAsked()
    }
}

private extension Scene {
    /// Newer systems open an app's only window as it launches; this one waits
    /// until it's asked for.
    func onlyWhenAsked() -> some Scene {
        if #available(macOS 15.0, *) { return defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled) }
        return self
    }
}
