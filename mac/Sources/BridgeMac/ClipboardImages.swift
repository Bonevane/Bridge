import AppKit

/// Copied pictures, both ways, while a phone window is open. scrcpy's clipboard
/// carries only text, so these have streams of their own:
///   IMGS <size> <mime>   Mac → phone, when you paste (see pasteImage)
///   IMGR                 phone → Mac, open for the session; pictures arrive as copied
final class ClipboardImages {
    struct Picture { let data: Data; let mime: String }

    private let onPicture: (Data, Bool) -> Void      // the bytes, and whether it's a PNG (else JPEG)
    private var stream: TCPStream?
    /// Which start() is the current one; an earlier one's thread sees that and ends.
    private var run = 0
    private var running = false

    init(onPicture: @escaping (Data, Bool) -> Void) { self.onPicture = onPicture }

    /// The picture on the Mac's clipboard, at most 2560 px and small enough to
    /// paste without a long wait. A copied image *file* counts too.
    static func onPasteboard() -> Picture? {
        let pb = NSPasteboard.general
        guard let image = NSImage(pasteboard: pb), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        if let png = pb.data(forType: .png), png.count < 600_000 { return Picture(data: png, mime: "image/png") }
        let scale = min(1, 2560 / CGFloat(max(cg.width, cg.height)))
        let w = Int(CGFloat(cg.width) * scale), h = Int(CGFloat(cg.height) * scale)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let small = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: small)
        // Screenshots of text are sharper, and often smaller, as PNG.
        if let png = rep.representation(using: .png, properties: [:]), png.count < 600_000 { return Picture(data: png, mime: "image/png") }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]).map { Picture(data: $0, mime: "image/jpeg") }
    }

    /// Blocking. Returns what went wrong, or nil once the phone can paste it.
    static func send(_ picture: Picture, port: Int) -> String? {
        do {
            let s = try TCPStream(port: port, timeout: 60)
            defer { s.closeStream() }
            try s.write("IMGS \(picture.data.count) \(picture.mime)\n")
            let bytes = [UInt8](picture.data)
            for at in stride(from: 0, to: bytes.count, by: 64 * 1024) {
                try s.write(Array(bytes[at..<min(at + 64 * 1024, bytes.count)]))
            }
            let reply = try s.readLine()
            if reply.hasPrefix("OK") { return nil }
            return reply.contains("unknown") ? "update Bridge on the phone" : reply
        } catch { return error.localizedDescription }
    }

    func start(port: Int) {
        guard !running else { return }
        running = true
        run += 1
        let mine = run
        Thread { [weak self] in
            while let self = self, self.running, self.run == mine {
                if !self.listen(port: port) { break }            // an older phone: don't ask again
                Thread.sleep(forTimeInterval: 3)                 // the connection went; try once more
            }
        }.start()
    }

    func stop() {
        running = false
        stream?.closeStream()
        stream = nil
    }

    /// Returns false when the phone doesn't know this.
    private func listen(port: Int) -> Bool {
        guard let s = try? TCPStream(port: port, timeout: 30) else { return true }
        stream = s
        defer { s.closeStream() }
        do {
            try s.write("IMGR\n")
            guard try s.readLine().hasPrefix("OK") else { return false }
            s.waitForever()            // pictures are rare; quiet is normal
            while running {
                let head = try s.readLine().split(separator: " ")
                guard head.count == 2, let size = Int(head[0]), size > 0, size < 40_000_000 else { return true }
                let data = Data(try s.readExactly(size))
                DispatchQueue.main.async { [weak self] in self?.onPicture(data, head[1] == "image/png") }
            }
        } catch {}
        return true
    }
}
