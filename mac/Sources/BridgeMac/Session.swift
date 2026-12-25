import Foundation

/// One mirroring session: a VIDEO stream and a CTRL stream through the tunnel
/// (see ControlProxy.kt and Daemon.kt on the phone). Video packets go to the
/// player; input from the window goes out as scrcpy control messages.
final class Session {
    let port: Int
    let player: H264Player
    private(set) var deviceName = ""
    /// Current video size, as reported by the server's session meta.
    private(set) var videoWidth: UInt16 = 0
    private(set) var videoHeight: UInt16 = 0

    private var video: TCPStream?
    private var audio: TCPStream?
    private var control: TCPStream?
    let audioPlayer = AudioPlayer()
    private let controlQueue = DispatchQueue(label: "bridge.control")
    private var stopped = false

    var onSize: ((Int, Int) -> Void)?
    var onEnd: ((String?) -> Void)?
    var onLog: ((String) -> Void)?
    var onPhoneDark: (() -> Void)?         // an app, with the phone's own screen off: before Android 14 it may stay black
    var onClipboard: ((String) -> Void)?   // phone → Mac

    // MARK: Adaptive bitrate
    //
    // Each frame carries the phone's capture time (PTS). If frames arrive later
    // and later relative to their PTS, the link can't carry the bitrate: bits
    // are queueing up somewhere between the encoder and us. Then we ask the
    // phone for a lower bitrate, and after a quiet stretch for a higher one. A
    // phone app before 0.4.1 can't change it while the video runs: there the
    // stream starts again, which takes a few seconds.
    private var baseOptions = ""
    private var targetBitrate = 0          // bits/s the user chose
    private(set) var level = 0             // 0 = target, 1 = half, 2 = quarter, 3 = eighth
    private var restarting = false
    /// The phone can change the bitrate of a running video.
    private var liveRate = false
    /// This stream was opened in the small size of the lowest level.
    private var openedSmall = false
    private var firstPts: Int64 = 0, firstArrival: Double = 0
    private var minLag: Double = .infinity
    private var slowSince: Double? = nil
    private var levelStart: Double = 0
    /// How long a lower level must run clean before a step up is tried. Every
    /// try restarts the stream, so a link that can't keep up shouldn't be tried
    /// every 30 s: each failed try doubles the wait, up to 8 minutes.
    private var stepUpAfter: Double = 30
    private var lastStepUp: Double = 0

    /// Set for an app in its own window: no sound, and this app is started on
    /// the stream's own screen.
    private var app: String?

    /// `slowedTo`: the bit rate the last session on this network ended up at, if
    /// it had to slow down, so a slow link isn't tried at full rate again.
    init(port: Int, player: H264Player, slowedTo: Double = 0, limit: (bits: Double, at: Double)? = nil, app: String? = nil) {
        self.app = app
        self.limit = limit
        self.port = port
        startAt = slowedTo
        self.player = player
    }

    /// Opens both streams. Throws with a readable message on failure.
    /// `options` are scrcpy server options; `video_bit_rate=` is managed here.
    func start(options: String) throws {
        baseOptions = options.split(separator: " ").filter { !$0.hasPrefix("video_bit_rate=") }.joined(separator: " ")
        if let bits = options.split(separator: " ").first(where: { $0.hasPrefix("video_bit_rate=") }) {
            targetBitrate = Int(bits.dropFirst("video_bit_rate=".count)) ?? 4_000_000
        }
        if startAt > 0 { level = (0...3).first { Double(bitrate(at: $0)) <= startAt * 1.01 } ?? 3 }
        try open()
    }

    /// What it had to slow down to, in bits a second; 0 at full rate. (Not the
    /// level: that means something else when the bitrate setting changes.)
    var slowedTo: Double { level == 0 ? 0 : Double(bitrate(at: level)) }
    private let startAt: Double

    /// H.265 when both ends can: at the same data rate it looks better than
    /// H.264, most of all at the low rates that matter on a slow link. Turned off
    /// for good (until Bridge restarts) if this phone's encoder can't do it.
    private static var hevcWorks = H264Player.canHEVC
    private var usingHEVC = false
    private var gotFrame = false
    /// When the last piece of video came in: proof that the phone is there.
    private(set) var lastArrival = Date.distantPast
    private static var hevcFailures = 0

    private func bitrate(at level: Int) -> Int {
        max(targetBitrate >> level, 250_000)
    }

    private func currentOptions() -> String {
        usingHEVC = Self.hevcWorks
        var opts = "\(baseOptions) video_bit_rate=\(bitrate(at: level)) bridge_rate=1" + (usingHEVC ? " video_codec=h265" : "")
        openedSmall = level >= 3
        if level >= 3 { opts += " max_size=720" }   // keep text readable at very low rates
        return opts
    }

    private func open() throws {
        let options = currentOptions()
        let v = try TCPStream(port: port)
        try v.write("VIDEO \(options)\n")
        let reply = try v.readLine()
        guard reply.hasPrefix("OK scid=") else { throw TCPStream.StreamError.failed("phone: \(reply)") }
        let words = reply.dropFirst("OK scid=".count).split(separator: " ")
        guard let scid = words.first else { throw TCPStream.StreamError.failed("phone: \(reply)") }
        // The app is still open there, as you left it: starting it again could
        // take you back to its first page.
        let kept = words.contains("kept")
        liveRate = words.contains("rate")
        if words.contains("dark") { DispatchQueue.main.async { self.onPhoneDark?() } }

        // Both at once: each takes a few round trips through the tunnel.
        let a = app == nil ? try TCPStream(port: port) : nil
        let c = try TCPStream(port: port)
        try a?.write("AUDIO \(scid)\n")
        try c.write("CTRL \(scid)\n")
        if let areply = try a?.readLine(), !areply.hasPrefix("OK") { throw TCPStream.StreamError.failed("phone: \(areply)") }
        let creply = try c.readLine()
        guard creply.hasPrefix("OK") else { throw TCPStream.StreamError.failed("phone: \(creply)") }

        // The 30 s read limit was for the opening exchange. Left on, half a
        // minute of still screen counted as a lost connection, and the same of
        // silence ended the sound and the phone's clipboard for good. A phone
        // that's really gone is found by asking it (startSessionWatchdog).
        v.waitForever(); a?.waitForever(); c.waitForever()
        video = v
        audio = a
        control = c
        gotFrame = false; recentBytes.removeAll()
        firstArrival = 0; minLag = .infinity; slowSince = nil; levelStart = Date().timeIntervalSince1970
        if let app = app {
            if !kept { try c.write(ScrcpyProtocol.startApp(app)) }
        } else {
            try? c.write(ScrcpyProtocol.getClipboard())   // start in sync with the phone
        }
        Thread(block: { [weak self] in self?.readVideo(v) }).start()
        if let a = a { Thread(block: { [weak self] in self?.readAudio(a) }).start() }
        Thread(block: { [weak self] in self?.readControl(c) }).start()
    }

    /// Changes the bitrate level: live if the phone can, else by starting the
    /// stream again (also to grow back from the small size). Called from the video thread.
    private func changeLevel(to newLevel: Int, reason: String) {
        guard !restarting, !stopped, newLevel != level, (0...3).contains(newLevel) else { return }
        level = newLevel
        if liveRate, !(openedSmall && newLevel < 3) {
            slowSince = nil
            levelStart = Date().timeIntervalSince1970
            onLog?("\(reason): bitrate → \(bitrate(at: level) / 1000) kbps, live")
            send(ScrcpyProtocol.videoBitRate(Int32(bitrate(at: level))))
            return
        }
        restart("\(reason): bitrate → \(bitrate(at: level) / 1000) kbps")
    }

    private func restart(_ why: String) {
        restarting = true
        onLog?(why)
        video?.closeStream(); audio?.closeStream(); control?.closeStream()
        Thread { [weak self] in
            guard let self = self else { return }
            Thread.sleep(forTimeInterval: 0.3)   // let the phone tear the old server down
            do { try self.open() } catch {
                DispatchQueue.main.async { self.onEnd?("restart failed: \(error.localizedDescription)") }
            }
            self.restarting = false
            self.sendHeld()
        }.start()
    }

    /// Bytes of recent frames, with when they arrived.
    private var recentBytes: [(at: Double, count: Int)] = []

    /// What the link managed the last time it was too slow, and when. A still
    /// screen always looks "fine again", and every try at more quality costs a
    /// few seconds' standstill, so nothing above this is tried for ten minutes.
    private(set) var limit: (bits: Double, at: Double)?

    private func worthTrying(_ level: Int, _ now: Double) -> Bool {
        guard let limit = limit, now - limit.at < 600 else { return true }
        return Double(bitrate(at: level)) <= limit.bits * 0.8
    }

    /// While frames are queueing, what arrives is what the link can carry: so
    /// go straight to the level that fits it (with a fifth to spare), instead of
    /// one step at a time with a few seconds' standstill for each.
    private func levelThatFits(_ now: Double) -> Int {
        let window = recentBytes.filter { now - $0.at < 1.5 }
        guard let first = window.first, now - first.at > 0.5 else { return level + 1 }
        let carried = Double(window.reduce(0) { $0 + $1.count }) * 8 / (now - first.at)
        var fit = level + 1
        while fit < 3, Double(bitrate(at: fit)) > carried * 0.8 { fit += 1 }
        limit = (carried, now)
        return fit
    }

    /// Per-frame lag bookkeeping. `pts` in microseconds from the phone.
    private func observe(pts: Int64) {
        let now = Date().timeIntervalSince1970
        // A file transfer shares the tunnel and makes the video fall behind.
        // That's not the link getting worse, and a restart (about 10 s with
        // no picture and no input) only made it worse. So: hold the bitrate
        // while a transfer runs, and publish the lag so the transfer can
        // pause while the picture catches up (PhoneFiles.yieldToVideo).
        if firstArrival == 0 { firstArrival = now; firstPts = pts; return }
        // How much later than "expected" did this frame arrive, relative to the first one?
        let lag = (now - firstArrival) - Double(pts - firstPts) / 1_000_000
        minLag = min(minLag, lag)
        let backlog = lag - minLag           // seconds of queued video, roughly
        PhoneFiles.noteVideoBacklog(backlog)
        if PhoneFiles.transferActive { slowSince = nil; return }   // the transfer backs off by itself
        // After a step down, what was queued before it still has to come in.
        if backlog > 0.35, level > 0, now - levelStart < 4 { slowSince = nil; return }
        if backlog > 0.35 {
            if slowSince == nil { slowSince = now }
            if now - slowSince! > 1.5, level < 3 {
                // Slow again soon after stepping up: that step was the mistake.
                if lastStepUp > 0 { stepUpAfter = now - lastStepUp < 60 ? min(stepUpAfter * 2, 480) : 30 }
                lastStepUp = 0
                changeLevel(to: levelThatFits(now), reason: "Link is slow (\(Int(backlog * 1000)) ms behind)")
            }
        } else {
            slowSince = nil
            // Clean for a while at a reduced level: try one step up.
            if level > 0, now - levelStart > stepUpAfter, backlog < 0.1, worthTrying(level - 1, now) {
                lastStepUp = now
                changeLevel(to: level - 1, reason: "Link looks fine again")
            }
        }
    }

    func stop() {
        stopped = true
        video?.closeStream()
        audio?.closeStream()
        control?.closeStream()
        audioPlayer.stop()
    }

    /// Sends dropped files and folders to the phone's Download folder, queued
    /// behind any other transfer and streamed from disk. A lost connection is
    /// waited out: mirroring reconnects, and the file goes on where it stopped.
    func pushFiles(_ urls: [URL], completion: @escaping (String) -> Void) {
        let port = self.port
        let number = PhoneFiles.newJob()
        let job = Transfers.shared.add("Sending", count: urls.count)
        PhoneFiles.queue.async {
            defer { Transfers.shared.remove(job) }
            do {
                try PhoneFiles.begin(number)
                completion(try PhoneFiles.sendAll(port: port, urls: urls, dir: "", job: job))
            } catch is PhoneFiles.Unsupported {
                completion("Update Bridge on the phone to send whole folders.")
            } catch {
                completion("Couldn't send: \(error.localizedDescription)")
            }
        }
    }

    private var held: [[UInt8]] = []       // only touched on controlQueue
    private static let worthKeeping: Set<UInt8> = [0, 1, ScrcpyProtocol.setClipboard]   // key, text, clipboard

    /// Sends what was typed during a restart, now that it's over.
    private func sendHeld() {
        controlQueue.async { [weak self] in
            guard let self = self, !self.restarting else { return }
            for m in self.held { try? self.control?.write(m) }
            self.held.removeAll()
        }
    }

    func send(_ message: [UInt8]) {
        controlQueue.async { [weak self] in
            guard let self = self, !self.stopped else { return }
            // While the stream restarts (a change of quality, a few seconds)
            // there's nowhere to send to. Keys, text and pastes wait for the
            // new one; touches don't: they'd land on a screen that has moved on.
            if self.restarting {
                if let kind = message.first, Self.worthKeeping.contains(kind), self.held.count < 200 { self.held.append(message) }
                return
            }
            for m in self.held { try? self.control?.write(m) }
            self.held.removeAll()
            try? self.control?.write(message)
        }
    }

    // MARK: - Reading

    private func readVideo(_ s: TCPStream) {
        do {
            let name = try s.readExactly(64)
            deviceName = String(decoding: name.prefix { $0 != 0 }, as: UTF8.self)
            let codec = try s.readExactly(4)
            onLog?("Video from \(deviceName), codec \(String(decoding: codec, as: UTF8.self))")
            player.hevc = codec == Array("h265".utf8)

            while !stopped {
                let header = try s.readExactly(12)
                // Session meta and frame headers share the 12-byte slot; the top bit tells them apart.
                if header[0] & 0x80 != 0 {
                    let w = Int(be32(header, 4)), h = Int(be32(header, 8))
                    videoWidth = UInt16(w); videoHeight = UInt16(h)
                    DispatchQueue.main.async { self.onSize?(w, h) }
                    continue
                }
                let ptsAndFlags = be64(header, 0)
                let size = Int(be32(header, 8))
                let isConfig = ptsAndFlags & (1 << 62) != 0
                let isKey = ptsAndFlags & (1 << 61) != 0
                let data = try s.readExactly(size)
                player.handle(packet: data, isConfig: isConfig, isKeyframe: isKey)
                if !gotFrame, !isConfig { gotFrame = true; if usingHEVC { Self.hevcFailures = 0 } }
                let now = Date().timeIntervalSince1970
                recentBytes.append((now, size))
                lastArrival = Date()
                if recentBytes.count > 400 { recentBytes.removeFirst(200) }
                if !isConfig { observe(pts: Int64(ptsAndFlags & ((1 << 61) - 1))) }
            }
        } catch {
            // It ended before showing anything, with H.265: most likely this
            // phone can't encode it. Say it again in H.264, which all can.
            if !stopped, !restarting, s === video, usingHEVC, !gotFrame, Self.hevcWorks {
                // Once may just be the connection dropping: try the same again.
                Self.hevcFailures += 1
                Self.hevcWorks = Self.hevcFailures < 2
                restart(Self.hevcWorks ? "The video ended before it began; trying again" : "This phone can't send H.265; using H.264")
                return
            }
            if !stopped && !restarting && s === video { DispatchQueue.main.async { self.onEnd?(error.localizedDescription) } }
        }
    }

    /// Same framing as video: 4-byte codec id, then 12-byte packet headers.
    /// A codec id of 0 or 1 means the phone couldn't capture audio (0: continue
    /// without, 1: configuration error).
    private func readAudio(_ s: TCPStream) {
        do {
            let codec = try s.readExactly(4)
            let id = be32(codec, 0)
            if id == 0 || id == 1 { onLog?("Phone: no audio (code \(id))"); return }
            while !stopped {
                let header = try s.readExactly(12)
                let ptsAndFlags = be64(header, 0)
                let size = Int(be32(header, 8))
                let data = try s.readExactly(size)
                audioPlayer.handle(packet: data, isConfig: ptsAndFlags & (1 << 62) != 0)
            }
        } catch {
            // Audio is best-effort; the video stream decides when the session ends.
        }
    }

    /// Device → client messages (clipboard etc.). We don't use them yet, but the
    /// stream must be drained or the server blocks.
    private func readControl(_ s: TCPStream) {
        while !stopped {
            guard let type = try? s.readExactly(1).first else { return }
            switch type {
            case 0:  // clipboard: 4-byte length + text
                guard let len = try? s.readExactly(4) else { return }
                guard let text = try? s.readExactly(Int(be32(len, 0))) else { return }
                let str = String(decoding: text, as: UTF8.self)
                DispatchQueue.main.async { self.onClipboard?(str) }
            case 1:  // ack clipboard: 8-byte sequence
                guard (try? s.readExactly(8)) != nil else { return }
            case 2:  // uhid output: 2-byte id, 2-byte size, data
                guard let head = try? s.readExactly(4) else { return }
                let size = Int(head[2]) << 8 | Int(head[3])
                guard (try? s.readExactly(size)) != nil else { return }
            default:
                return
            }
        }
    }

    private func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }

    private func be64(_ b: [UInt8], _ o: Int) -> UInt64 {
        UInt64(be32(b, o)) << 32 | UInt64(be32(b, o + 4))
    }
}
