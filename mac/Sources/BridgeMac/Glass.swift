import SwiftUI

/// Liquid Glass helpers.
///
/// The glass APIs arrived in macOS 26. Bridge still builds for macOS 13, so
/// every use goes through these wrappers: real glass on 26 and later, a
/// material-backed shape before that. Keeping the availability checks in one
/// place stops `if #available` from cluttering the views.
extension View {

    /// Floating panel surface: glass in a rounded rectangle.
    @ViewBuilder
    func glassPanel(cornerRadius: CGFloat = 16, tint: Color? = nil) -> some View {
        if #available(macOS 26.0, *) {
            // A full-strength tint turns the panel into a solid slab of colour;
            // glass is meant to be a hint of it, so the colour is heavily diluted.
            let glass = tint.map { Glass.regular.tint($0.opacity(0.22)) } ?? .regular
            clearGlass(glass, cornerRadius)
        } else {
            self.background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
            )
        }
    }

    /// Glass that blurs half as much as the system's own, which hid too much of
    /// what's behind. There's no setting for that, but the blur scales with the
    /// view: so the glass is laid out twice as big and drawn at half size.
    ///
    /// The invisible speck of material keeps the glass in its sharper look.
    /// macOS switches to that as soon as a material shows up anywhere inside
    /// (a tooltip did, so hovering changed the whole menu).
    ///
    /// Not inside a GlassEffectContainer: that draws it over the text.
    @available(macOS 26.0, *)
    private func clearGlass(_ glass: Glass, _ cornerRadius: CGFloat) -> some View {
        // macOS passes clicks on see-through parts of a window to the app behind,
        // and this glass counts as see-through. The faintest fill stops that.
        background(Color.black.opacity(0.01), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .background {
            GeometryReader { place in
                Color.clear
                    .frame(width: place.size.width * 2, height: place.size.height * 2)
                    .overlay(alignment: .topLeading) {
                        Color.clear.frame(width: 2, height: 2).background(.regularMaterial).opacity(0.01)
                    }
                    .glassEffect(glass, in: .rect(cornerRadius: cornerRadius * 2, style: .continuous))
                    .scaleEffect(0.5, anchor: .topLeading)
                    .frame(width: place.size.width, height: place.size.height, alignment: .topLeading)
            }
            .allowsHitTesting(false)
        }
    }

    /// Capsule-shaped buttons, from macOS 14 on.
    @ViewBuilder
    func capsuleButton() -> some View {
        if #available(macOS 14.0, *) { buttonBorderShape(.capsule) } else { self }
    }
}

/// The one main button of a panel or window. Drawn here because the system's
/// goes grey whenever its window isn't the active one, and the menu never is.
struct PillButtonStyle: ButtonStyle {
    var quiet = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(quiet ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .frame(maxWidth: .infinity).frame(height: 28)
            .background(quiet ? AnyShapeStyle(Color.primary.opacity(0.18)) : AnyShapeStyle(Color.accentColor), in: Capsule())
            .brightness(configuration.isPressed ? -0.1 : 0)
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Capsule())
    }
}

extension Bundle {
    /// The version shown in the About panel and Settings.
    var shortVersion: String {
        (object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1"
    }
}
