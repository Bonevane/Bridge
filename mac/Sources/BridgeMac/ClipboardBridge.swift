import AppKit
import Foundation

/// Keeps the clipboard synced when no mirroring window is open.
///
/// It holds its own tunnel to the phone, brings the daemon up, and opens a
/// standalone `CLIP` stream (a control-only scrcpy-server on the phone, no
/// video). Clipboard changes flow both ways over it, using the same
/// scrcpy clipboard messages a full session uses.
///
/// Only runs while there is no video session (the session owns the clipboard
/// then). Needs the phone's daemon, so it works when "keep ready" is on or a
/// session left the daemon up; with lock-down idle it simply waits.
final class ClipboardBridge {
    private let onPhoneText: (String) -> Void          // phone → Mac (shared echo guard)
    private let macText: () -> String?                 // current Mac clipboard
    private let markSynced: (String) -> Void           // update the shared guard

    private var thread: Thread?
    private var stream: TCPStream?
    private var ownTunnel: Process?
    private var enabled = false

    /// The Mac clipboard's change count when the phone was last known to be
    /// listening. A new stream picks up from here, so something copied while
    /// the old one was down (or dying) is still sent. Only `run`'s thread uses it.
    private var deliveredCount = 0
    /// The last text the phone sent, so it isn't sent straight back.
    private var lastFromPhone: String?

    init(onPhoneText: @escaping (String) -> Void,
         macText: @escaping () -> String?,
         markSynced: @escaping (String) -> Void) {
        self.onPhoneText = onPhoneText
        self.macText = macText
        self.markSynced = markSynced
    }

    func start(ticket: String, port: Int) {
        guard !enabled else { return }
        enabled = true
        deliveredCount = NSPasteboard.general.changeCount
        lastFromPhone = nil
        let t = Thread { [weak self] in self?.run(ticket: ticket, port: port) }
        t.stackSize = 512 * 1024
        thread = t
        t.start()
    }

    func stop() {
        enabled = false
        stream?.closeStream(); stream = nil
        ownTunnel?.terminate(); ownTunnel = nil
    }

    private static let log: (String) -> Void = { line in
        Task { @MainActor in BridgeController.shared.appendLog(line, source: "clipboard") }
    }

    private func run(ticket: String, port: Int) {
        while enabled {
            // Make sure a tunnel exists (reuse the app's, else start our own).
            var startedOwn = false
            if !TCPStream.portOpen(port), let dumbpipe = Shell.find("dumbpipe"), ticket.hasPrefix("endpoint") {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: dumbpipe)
                p.arguments = ["connect-tcp", "--addr", "127.0.0.1:\(port)", ticket]
                p.environment = Shell.environment
                TunnelWatch.watch(p, port: port, log: Self.log)
                try? p.run()
                ownTunnel = p; startedOwn = true
                Thread.sleep(forTimeInterval: 3)
            }

            if enabled, let reply = Control.send("START", port: port, timeout: 20), reply.hasPrefix("OK") {
                openClip(port: port)   // blocks until the stream drops
            }

            if startedOwn { ownTunnel?.terminate(); ownTunnel = nil }
            // A tunnel we reused may be dead but still holding the port (see
            // TunnelWatch): if the phone doesn't answer through it, clear it.
            if enabled && !startedOwn { TunnelWatch.checkNow(port: port, log: Self.log) }
            if enabled { Thread.sleep(forTimeInterval: 5) }   // retry after a drop
        }
    }

    private func openClip(port: Int) {
        guard let s = try? TCPStream(port: port) else { return }
        do {
            try s.write("CLIP\n")
            guard try s.readLine().hasPrefix("OK") else { return }
        } catch { return }
        stream = s
        // Whichever way this ends, close it: that also stops the poller below.
        defer { s.closeStream(); if stream === s { stream = nil } }
        let resumeFrom = deliveredCount
        // Pull the phone's current clipboard once, so the two start in sync.
        try? s.write(ScrcpyProtocol.getClipboard())

        // Poll the Mac clipboard on a side thread; the main loop reads the phone's.
        let poller = Thread { [weak self] in
            guard let self = self else { return }
            var lastChangeCount = resumeFrom
            while self.enabled, self.stream === s {
                let pb = NSPasteboard.general
                if pb.changeCount != lastChangeCount {
                    lastChangeCount = pb.changeCount
                    if let text = pb.string(forType: .string), text != self.lastFromPhone {
                        self.markSynced(text)
                        try? s.write(ScrcpyProtocol.clipboard(text))
                    }
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        poller.start()

        // Device → client messages; we only care about clipboard (type 0).
        while enabled {
            let count = NSPasteboard.general.changeCount
            let type: UInt8
            do {
                guard let byte = try s.readByteIfAny() else {
                    // Nobody copied anything for a while. That's normal, so ask the
                    // phone whether it's still there instead of dropping the stream.
                    guard TunnelWatch.checkNow(port: port, log: Self.log) else { return }
                    deliveredCount = count
                    continue
                }
                type = byte
            } catch { return }
            switch type {
            case 0:
                guard let len = try? s.readExactly(4) else { return }
                let n = Int(len[0]) << 24 | Int(len[1]) << 16 | Int(len[2]) << 8 | Int(len[3])
                guard let data = try? s.readExactly(n) else { return }
                let text = String(decoding: data, as: UTF8.self)
                lastFromPhone = text
                deliveredCount = count
                DispatchQueue.main.async { self.onPhoneText(text) }
            case 1:
                _ = try? s.readExactly(8)
            case 2:
                guard let h = try? s.readExactly(4) else { return }
                _ = try? s.readExactly(Int(h[2]) << 8 | Int(h[3]))
            default:
                return
            }
        }
    }
}
