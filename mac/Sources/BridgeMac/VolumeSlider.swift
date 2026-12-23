import SwiftUI

/// The phone's volume, under what it's playing: Material's thick track with an
/// upright handle of Liquid Glass on its edge. The glass bends the track under
/// it, and widens while you hold it.
struct VolumeSlider: View {
    let step: Int, steps: Int
    let color: Color
    let set: (Int) -> Void

    /// `@StateObject`, not `@State`: see ScrubState.
    private final class Hold: ObservableObject {
        /// Where the pointer has it, 0…1; nil when it isn't held.
        @Published var at: Double?
    }
    @StateObject private var hold = Hold()

    var body: some View {
        GeometryReader { place in
            let width = place.size.width
            let level = hold.at ?? Double(step) / Double(steps)
            let handle: CGFloat = hold.at == nil ? 14 : 22
            // Never over the speaker, nor past the end.
            let edge = 34 + (width - 34 - handle / 2) * level
            let track = RoundedRectangle(cornerRadius: 9, style: .continuous)
            ZStack(alignment: .leading) {
                track.fill(color.opacity(0.2))
                Rectangle().fill(color).frame(width: edge)
                Image(systemName: symbol(level)).font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.7)).padding(.leading, 10)
            }
            .frame(height: 26)
            .clipShape(track)
            .overlay(alignment: .leading) {
                Color.clear.frame(width: handle, height: 38).modifier(HandleGlass()).offset(x: edge - handle / 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let to = min(max((drag.location.x - 34) / (width - 34 - 11), 0), 1)
                    withAnimation(.interactiveSpring(duration: 0.18)) { hold.at = to }
                    set(Int((to * Double(steps)).rounded()))
                }
                .onEnded { _ in withAnimation(.bouncy) { hold.at = nil } })
        }
        .frame(height: 38)
        .accessibilityElement()
        .accessibilityLabel("Phone volume")
        .accessibilityValue("\(step * 100 / steps)%")
        .accessibilityAdjustableAction { way in set(min(max(step + (way == .increment ? 1 : -1), 0), steps)) }
    }

    private func symbol(_ level: Double) -> String {
        level < 0.01 ? "speaker.slash.fill" : level < 0.34 ? "speaker.wave.1.fill" : level < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
    }
}

/// The glass alone goes dark in the menu's panel, which is never the active
/// window, so light is laid over it: nearly white, with what's behind just showing.
private struct HandleGlass: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        glass(content, shape)
            .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.9), .white.opacity(0.74)], startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(.white.opacity(0.5), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
    }

    @ViewBuilder private func glass(_ content: Content, _ shape: RoundedRectangle) -> some View {
        if #available(macOS 26.0, *) { content.glassEffect(.clear.interactive(), in: shape) } else { content }
    }
}

/// The colour a cover is remembered by.
enum AlbumColor {
    /// For covers without colour, and songs without a cover.
    static let plain = Color(white: 0.88)

    /// The strongest hue, made light enough to stand on the card, which is a
    /// darkened blur of the same cover.
    static func of(_ cover: NSImage) -> Color {
        let n = 32
        guard let small = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
                                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return plain }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: small)
        cover.draw(in: NSRect(x: 0, y: 0, width: n, height: n))
        NSGraphicsContext.restoreGraphicsState()
        // 18 groups of similar hues; strong, bright pixels count most.
        var weight = [Double](repeating: 0, count: 18), hue = weight, strength = weight
        for y in 0..<n {
            for x in 0..<n {
                guard let c = small.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let h = Double(c.hueComponent), s = Double(c.saturationComponent), k = s * s * Double(c.brightnessComponent)
                let i = min(17, Int(h * 18))
                weight[i] += k; hue[i] += h * k; strength[i] += s * k
            }
        }
        let i = weight.indices.max { weight[$0] < weight[$1] }!, k = weight[i]
        guard weight.reduce(0, +) / Double(n * n) > 0.02 else { return plain }
        return Color(hue: hue[i] / k, saturation: min(0.55, strength[i] / k * 0.75), brightness: 0.92)
    }
}
