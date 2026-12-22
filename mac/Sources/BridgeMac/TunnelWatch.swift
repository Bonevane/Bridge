import Foundation

/// Notices a tunnel that has gone dead while still looking alive, and clears it.
///
/// When dumbpipe loses its relay ("Lost connection to relay server" and the
/// like) it keeps running and keeps 127.0.0.1:<port> open, so anything that
/// only checks "is the port open?" happily reuses a tunnel that leads nowhere.
/// The background notification and clipboard bridges did exactly that and
/// waited forever, and only quitting Bridge (which killed dumbpipe) fixed it.
///
/// Two ways in:
///  - every dumbpipe's output goes through `watch(_:)`, and a relay error
///    triggers a check a few seconds later;
///  - a bridge whose stream went quiet calls `checkNow`.
/// The check asks the phone for STATUS through the tunnel. No answer means the
/// tunnel is dead: whatever dumbpipe holds the port is stopped, and each user
/// of it starts a fresh one the way it would after any other drop.
enum TunnelWatch {
    /// iroh's wording when the relay goes away (seen in dumbpipe's output).
    static let relayTrouble = [
        "Lost connection to relay server",
        "Failed to connect to relay server",
        "Failed to handshake with relay server",
        "Failed to connect to the home relay",
        "Ping timeout",
    ]

    /// iroh reports a lost relay as a warning, and dumbpipe prints only errors
    /// unless asked: this asks, for the relay code alone.
    static let logFilter = "error,iroh::socket::transports::relay=warn"

    /// A dumbpipe younger than this is left alone: finding the phone can take
    /// it 40 s (after the phone restarts, say), and it may be one that was
    /// started for a new session while the check was running.
    static let settlingTime: TimeInterval = 60

    private static let queue = DispatchQueue(label: "bridge.tunnelwatch")
    private static var checking = false   // only touched on `queue`

    /// Sends a dumbpipe's output to the log and watches it for relay errors.
    static func watch(_ process: Process, port: Int, log: @escaping (String) -> Void) {
        let pipe = Pipe()
        var environment = process.environment ?? Shell.environment
        environment["RUST_LOG"] = logFilter
        environment["NO_COLOR"] = "1"   // no terminal colour codes in the log
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            log(text)
            if relayTrouble.contains(where: { text.contains($0) }) {
                log("The tunnel lost its relay server; checking whether the phone is still reachable.")
                checkSoon(port: port, log: log)
            }
        }
    }

    /// Checks in a few seconds, giving iroh the chance to find the relay again
    /// by itself (it often does) before anything is torn down.
    static func checkSoon(port: Int, log: @escaping (String) -> Void) {
        queue.async {
            guard !checking else { return }
            checking = true
            queue.asyncAfter(deadline: .now() + 8) {
                DispatchQueue.global().async {
                    _ = checkNow(port: port, log: log)
                    queue.async { checking = false }
                }
            }
        }
    }

    /// Asks the phone through the tunnel; if it doesn't answer twice, stops the
    /// dumbpipe holding the port. Returns true if the tunnel was alive.
    /// Blocking: call it off the main thread.
    @discardableResult
    static func checkNow(port: Int, log: @escaping (String) -> Void) -> Bool {
        guard TCPStream.portOpen(port) else { return false }   // nothing to clear
        for _ in 0..<2 {
            if Control.send("STATUS", port: port, timeout: 6) != nil { return true }
            if PhoneFiles.transferMoving { return true }   // busy, not dead
        }
        let pids = BridgeController.reapStaleTunnel(port: port, olderThan: settlingTime)
        if !pids.isEmpty {
            log("The phone stopped answering through the tunnel; stopped it so a fresh one can start.")
        }
        return false
    }
}
