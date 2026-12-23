import AppKit
import CoreText
import SwiftUI

/// The little picture of the phone: its own lock screen wallpaper with a big
/// stacked clock in the middle, the same for every phone.
///
/// The phone's helper reads the wallpaper and sends it over Bluetooth when it
/// has changed (LockPicture.kt); it's kept here for the next start. Without
/// one (an animated wallpaper, or the helper hasn't run yet) the background is
/// the wallpaper's main colour, or a plain gradient.
@MainActor
final class PhonePicture: ObservableObject {
    static let shared = PhonePicture()

    @Published private(set) var wallpaper: NSImage?
    @Published private(set) var color = Color(red: 0.20, green: 0.25, blue: 0.42)
    /// Light digits, as phones have them, unless the picture is nearly white.
    @Published private(set) var darkInk = false
    /// Which wallpaper this is; the phone's status names the one it has now.
    private(set) var id = ""

    private static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Bridge")
    private static let file = folder.appendingPathComponent("wallpaper.txt")

    private init() {
        if let text = try? String(contentsOf: Self.file, encoding: .utf8) { show(text) }
    }

    /// "<id>\t<#rrggbb>\t<base64 JPEG or nothing>", as the phone sends it.
    func receive(_ text: String) {
        guard show(text) else { return }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? text.write(to: Self.file, atomically: true, encoding: .utf8)
    }

    /// Another phone was paired: its picture isn't this one.
    func forget() {
        wallpaper = nil; id = ""; darkInk = false
        try? FileManager.default.removeItem(at: Self.file)
    }

    @discardableResult private func show(_ text: String) -> Bool {
        let parts = text.components(separatedBy: "\t")
        guard parts.count == 3, let rgb = UInt32(parts[1].dropFirst(), radix: 16) else { return false }
        id = parts[0]
        let r = Double(rgb >> 16 & 255) / 255, g = Double(rgb >> 8 & 255) / 255, b = Double(rgb & 255) / 255
        color = Color(red: r, green: g, blue: b)
        wallpaper = Data(base64Encoded: parts[2]).flatMap { $0.isEmpty ? nil : NSImage(data: $0) }
        let light = wallpaper.flatMap(Self.middleBrightness) ?? (0.2126 * r + 0.7152 * g + 0.0722 * b)
        darkInk = light > 0.85
        return true
    }

    /// How bright the picture is where the clock goes, 0…1.
    private static func middleBrightness(_ image: NSImage) -> Double? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = Double(cg.width), h = Double(cg.height)
        guard let middle = cg.cropping(to: CGRect(x: w * 0.2, y: h * 0.28, width: w * 0.6, height: h * 0.44)),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(middle, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let p = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return (0.2126 * Double(p[0]) + 0.7152 * Double(p[1]) + 0.0722 * Double(p[2])) / 255
    }
}

/// The phone's lock screen, at whatever width it's given.
struct PhoneScreenView: View {
    @ObservedObject var picture = PhonePicture.shared
    let width: CGFloat
    var corner: CGFloat = 11

    private var height: CGFloat { (width * 2.25).rounded() }

    var body: some View {
        ZStack {
            if let wallpaper = picture.wallpaper {
                Image(nsImage: wallpaper).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .contentShape(Rectangle())      // or a wide one takes the clicks next to it
            } else if picture.id.isEmpty {
                DefaultWallpaper()                                  // nothing known about it yet
            } else {
                LinearGradient(colors: [picture.color, picture.color.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                    .background(Color.black)
            }
            // The picture a shade darker, as lock screens do, so flat digits read
            // on any wallpaper.
            Color.black.opacity(picture.darkInk ? 0 : 0.14)
            TimelineView(.everyMinute) { context in
                StackedClock(date: context.date)
                    .fill(picture.darkInk ? Color(red: 0.10, green: 0.12, blue: 0.17) : Color(red: 0.93, green: 0.96, blue: 1))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// A wallpaper for a phone we know nothing about, in Bridge's blues.
struct DefaultWallpaper: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            func blue(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(red: r, green: g, blue: b) }
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .linearGradient(Gradient(colors: [blue(0.02, 0.13, 0.23), blue(0, 0.27, 0.43)]),
                                               startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
            // Three hills, nearer ones lighter.
            let hills: [(Double, Double, Double, Color, Color)] = [
                (0.95, 0.86, 0.78, blue(0, 0.36, 0.56), blue(0, 0.27, 0.43)),
                (0.05, 1.06, 0.80, blue(0, 0.52, 0.78), blue(0, 0.38, 0.60)),
                (0.98, 1.24, 0.84, blue(0.36, 0.77, 1), blue(0.05, 0.56, 0.84)),
            ]
            for (x, y, r, top, bottom) in hills {
                let circle = CGRect(x: w * (x - r), y: h * y - w * r, width: w * r * 2, height: w * r * 2)
                context.fill(Path(ellipseIn: circle),
                             with: .linearGradient(Gradient(colors: [top, bottom]), startPoint: CGPoint(x: circle.midX, y: circle.minY),
                                                   endPoint: CGPoint(x: circle.midX, y: circle.midY)))
            }
        }
    }
}

/// Hours over minutes, measured from the digits' own outlines, so they sit
/// exactly in the middle at any size.
struct StackedClock: Shape {
    let date: Date

    func path(in rect: CGRect) -> Path {
        let (hours, minutes) = Self.digits(date)
        let font = BridgeFont.clock
        let top = Self.outline(hours, font), bottom = Self.outline(minutes, font)
        let tall = max(top.boundingBoxOfPath.height, bottom.boundingBoxOfPath.height)
        guard tall > 0 else { return Path() }
        // Both lines and the gap between them take two fifths of the height.
        let gap = tall * 0.13
        let scale = rect.height * 0.40 / (tall * 2 + gap)
        var path = Path()
        for (line, y) in [(top, rect.midY - (gap / 2 + tall / 2) * scale), (bottom, rect.midY + (gap / 2 + tall / 2) * scale)] {
            let box = line.boundingBoxOfPath
            path.addPath(Path(line), transform: CGAffineTransform(translationX: rect.midX, y: y)
                .scaledBy(x: scale, y: -scale)                       // glyphs are drawn upwards
                .translatedBy(x: -box.midX, y: -box.midY))
        }
        return path
    }

    /// Two digits each, in the Mac's own 12 or 24 hour style.
    private static func digits(_ date: Date) -> (String, String) {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        var hour = c.hour ?? 0
        if twelveHours { hour = hour % 12 == 0 ? 12 : hour % 12 }
        return (String(format: "%02d", hour), String(format: "%02d", c.minute ?? 0))
    }
    private static let twelveHours = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current)?.contains("a") == true

    private static func outline(_ text: String, _ font: CTFont) -> CGPath {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let path = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            for i in 0..<CTRunGetGlyphCount(run) {
                var glyph = CGGlyph(), at = CGPoint.zero
                CTRunGetGlyphs(run, CFRange(location: i, length: 1), &glyph)
                CTRunGetPositions(run, CFRange(location: i, length: 1), &at)
                if let g = CTFontCreatePathForGlyph(font, glyph, nil) { path.addPath(g, transform: CGAffineTransform(translationX: at.x, y: at.y)) }
            }
        }
        return path
    }
}

/// Google Sans Flex, the phone app's typeface, bundled for the pictures of a
/// phone (SIL Open Font License). Everything else here is in the system font.
enum BridgeFont {
    private static let base: CTFontDescriptor? = {
        guard let url = Bundle.main.url(forResource: "google_sans_flex", withExtension: "ttf"),
              let all = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] else { return nil }
        return all.first
    }()

    /// Tall, bold and round: Android's stacked lock screen clock.
    static let clock = make(size: 200, ["wght": 700, "wdth": 62, "ROND": 100])

    static func text(_ size: CGFloat, _ weight: Double = 400) -> Font { Font(make(size: size, ["wght": weight])) }

    private static func make(size: CGFloat, _ axes: [String: Double]) -> CTFont {
        guard let base = base else { return NSFont.systemFont(ofSize: size, weight: .bold) as CTFont }
        var values: [NSNumber: NSNumber] = [:]
        for (tag, value) in axes {
            values[NSNumber(value: tag.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })] = NSNumber(value: value)
        }
        let varied = CTFontDescriptorCreateCopyWithAttributes(base, [kCTFontVariationAttribute: values] as CFDictionary)
        return CTFontCreateWithFontDescriptor(varied, size, nil)
    }
}
