import SwiftUI
import AppKit

// Centralized Liquid Glass (macOS 26 "Tahoe") helpers with native macOS 15
// Sequoia fallbacks so MacSweep runs across macOS 15+ while adopting true
// Liquid Glass automatically on macOS 26+.
//
// Design rule (Apple HIG / WWDC25 "Meet Liquid Glass"): glass is the
// navigation/control layer that floats above content, not wallpaper. Reserve it
// for chrome and prominent controls; leave content cards, rows, and result lists
// on standard materials. See `.agents/skills/liquid-glass/SKILL.md` for the full
// guidance.

// MARK: - Glass factory

@available(macOS 26.0, *)
enum LiquidGlass {
    /// Build a `Glass` value with optional tint / interactivity.
    /// Tint is an accent — use sparingly (tinting everything makes nothing stand
    /// out). `interactive` belongs only on tappable controls.
    static func make(tint: Color? = nil, interactive: Bool = false) -> Glass {
        var glass: Glass = .regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }
}

/// Wraps grouped glass controls in `GlassEffectContainer` on macOS 26+ and
/// passes content through unchanged on macOS 15.
struct MacSweepGlassContainer<Content: View>: View {
    let spacing: CGFloat?
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            if let spacing {
                GlassEffectContainer(spacing: spacing) {
                    content()
                }
            } else {
                GlassEffectContainer {
                    content()
                }
            }
        } else {
            content()
        }
    }
}

// MARK: - Button styling

/// Applies the native Liquid Glass button style on macOS 26+ or native bordered
/// styles on macOS 15. `prominent` selects the single primary call-to-action
/// treatment; otherwise the secondary treatment.
private struct GlassButtonModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        }
    }
}

// MARK: - Custom-control glass

/// Applies a raw `.glassEffect` clipped to `shape` on macOS 26+, falling back to
/// `.regularMaterial` with a subtle stroke on macOS 15. For genuinely custom
/// controls (floating pills, circular action buttons) — NOT for content cards,
/// which stay on standard materials.
private struct GlassControlModifier<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(
                LiquidGlass.make(tint: tint, interactive: interactive),
                in: shape
            )
        } else {
            content
                .background {
                    if let tint {
                        shape.fill(tint.opacity(0.85))
                    } else {
                        shape.fill(.regularMaterial)
                    }
                }
                .overlay {
                    shape.stroke(Color.primary.opacity(0.12), lineWidth: 1)
                }
                .clipShape(shape)
        }
    }
}

extension View {
    /// Native Liquid Glass button style (macOS 26+) with bordered fallback (macOS 15).
    func glassButton(prominent: Bool = false) -> some View {
        modifier(GlassButtonModifier(prominent: prominent))
    }

    /// Liquid Glass material on a custom control shape (macOS 26+) with material
    /// fallback (macOS 15). Pass `interactive: true` only when tappable.
    func glassControl<S: Shape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(GlassControlModifier(shape: shape, tint: tint, interactive: interactive))
    }

    /// Applies `glassEffectID` on macOS 26+ and no-ops on macOS 15.
    @ViewBuilder
    func macSweepGlassEffectID(_ id: some Hashable & Sendable, in namespace: Namespace.ID) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

// MARK: - App Surface Theme

enum MacSweepTheme {
    static let panel = Color.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.035),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045),
        lightHighContrast: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.07),
        darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.09)
    )
    static let panelStrong = Color.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.055),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.075),
        lightHighContrast: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10),
        darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
    )
    static let cardTint = Color.adaptive(
        light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.055),
        lightHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28),
        darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
    )
    static let cardStroke = Color.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.12),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.15),
        lightHighContrast: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24),
        darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28)
    )
    static let companionTint = Color.adaptive(
        light: NSColor(srgbRed: 0.50, green: 0.66, blue: 0.72, alpha: 0.16),
        dark: NSColor(srgbRed: 0.08, green: 0.20, blue: 0.24, alpha: 0.18),
        lightHighContrast: NSColor(srgbRed: 0.50, green: 0.66, blue: 0.72, alpha: 0.20),
        darkHighContrast: NSColor(srgbRed: 0.08, green: 0.20, blue: 0.24, alpha: 0.20)
    )
    static let companionCardTint = Color.adaptive(
        light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.24),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07),
        lightHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.34),
        darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.13)
    )
    static let companionCardStroke = Color.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.05),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06),
        lightHighContrast: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14),
        darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16)
    )
    static let accent = Color(red: 0.22, green: 0.86, blue: 0.58)
    static let accentBlue = Color(red: 0.22, green: 0.52, blue: 0.84)
    /// Purple accent for decorative feature icons (Privacy category cards, the
    /// Homebrew AI-insight sparkle). A fixed brand hue like `accent` /
    /// `accentBlue`, so it reads the same in light and dark.
    static let accentPurple = Color(red: 0.60, green: 0.40, blue: 0.86)

    // MARK: Semantic status tints
    //
    // Adaptive info / warning / error surfaces so every banner and callout snaps
    // to one set of hues (tracking systemBlue / systemOrange / systemRed) instead
    // of hardcoding `Color.orange.opacity(...)` per call site. Light and dark keep
    // the historical alpha; the high-contrast variants deepen it for legibility.
    static let infoPanel = Color.adaptive(
        light: NSColor(srgbRed: 0, green: 0.478, blue: 1, alpha: 0.10),
        dark: NSColor(srgbRed: 0.039, green: 0.518, blue: 1, alpha: 0.10),
        lightHighContrast: NSColor(srgbRed: 0, green: 0.478, blue: 1, alpha: 0.16),
        darkHighContrast: NSColor(srgbRed: 0.039, green: 0.518, blue: 1, alpha: 0.16)
    )
    static let warningPanel = Color.adaptive(
        light: NSColor(srgbRed: 1, green: 0.584, blue: 0, alpha: 0.12),
        dark: NSColor(srgbRed: 1, green: 0.624, blue: 0.039, alpha: 0.12),
        lightHighContrast: NSColor(srgbRed: 1, green: 0.584, blue: 0, alpha: 0.18),
        darkHighContrast: NSColor(srgbRed: 1, green: 0.624, blue: 0.039, alpha: 0.18)
    )
    static let warningStroke = Color.adaptive(
        light: NSColor(srgbRed: 1, green: 0.584, blue: 0, alpha: 0.22),
        dark: NSColor(srgbRed: 1, green: 0.624, blue: 0.039, alpha: 0.22),
        lightHighContrast: NSColor(srgbRed: 1, green: 0.584, blue: 0, alpha: 0.34),
        darkHighContrast: NSColor(srgbRed: 1, green: 0.624, blue: 0.039, alpha: 0.34)
    )
    static let errorPanel = Color.adaptive(
        light: NSColor(srgbRed: 1, green: 0.231, blue: 0.188, alpha: 0.10),
        dark: NSColor(srgbRed: 1, green: 0.271, blue: 0.227, alpha: 0.10),
        lightHighContrast: NSColor(srgbRed: 1, green: 0.231, blue: 0.188, alpha: 0.16),
        darkHighContrast: NSColor(srgbRed: 1, green: 0.271, blue: 0.227, alpha: 0.16)
    )

    // MARK: Semantic status tints
    //
    // The single source of truth for the meaning-colors used by status labels
    // (see `TagBadge`) and any other semantic accent: danger = red, warning =
    // orange, success = brand green (`accent`), info = brand blue (`accentBlue`),
    // neutral = secondary/gray. Callers should reference these tokens (or a
    // `TagRole`) instead of hardcoding `.red` / `.orange.opacity(...)` so the
    // palette stays consistent and re-themable in one place. Introduced for the
    // badge unification; the broader design-token sweep can reuse them.
    static let infoTint = accentBlue
    static let successTint = accent
    static let warningTint = Color.orange
    static let dangerTint = Color.red
    static let neutralTint = Color.secondary

    /// The single selection accent — the checkmark tint on every selectable row
    /// and the fill behind a selected card. Centralizes the `.blue` that the row
    /// structs and category cards used to hardcode; adaptive like every other
    /// token (tracks systemBlue across light / dark / high-contrast).
    static let selection = Color.adaptive(
        light: NSColor(srgbRed: 0, green: 0.478, blue: 1, alpha: 1),
        dark: NSColor(srgbRed: 0.039, green: 0.518, blue: 1, alpha: 1),
        lightHighContrast: NSColor(srgbRed: 0, green: 0.34, blue: 0.85, alpha: 1),
        darkHighContrast: NSColor(srgbRed: 0.25, green: 0.61, blue: 1, alpha: 1)
    )
    static let selectionFill = Color.adaptive(
        light: NSColor(srgbRed: 0, green: 0.478, blue: 1, alpha: 0.10),
        dark: NSColor(srgbRed: 0.039, green: 0.518, blue: 1, alpha: 0.14),
        lightHighContrast: NSColor(srgbRed: 0, green: 0.34, blue: 0.85, alpha: 0.16),
        darkHighContrast: NSColor(srgbRed: 0.25, green: 0.61, blue: 1, alpha: 0.22)
    )

    static let smallRadius: CGFloat = 8
    static let mediumRadius: CGFloat = 10
    static let largeRadius: CGFloat = 16
}

struct MacSweepCompanionSurface: View {
    var radius: CGFloat = 16
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        shape
            .fill(reduceTransparency
                  ? Color(nsColor: .windowBackgroundColor)
                  : Color(nsColor: .controlBackgroundColor))
            .overlay {
                if !reduceTransparency {
                    shape.fill(MacSweepTheme.companionTint)
                }
            }
            .overlay {
                LinearGradient(
                    colors: [
                        MacSweepTheme.accentBlue.opacity(reduceTransparency ? 0.06 : 0.14),
                        MacSweepTheme.accent.opacity(0.08),
                        .clear,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .clipShape(shape)
            }
            .overlay {
                shape.stroke(MacSweepTheme.cardStroke, lineWidth: 1)
            }
    }
}

private struct MacSweepCardModifier: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        content
            .background {
                shape.fill(reduceTransparency
                           ? Color(nsColor: .windowBackgroundColor)
                           : Color(nsColor: .controlBackgroundColor))
            }
            .overlay {
                shape.stroke(MacSweepTheme.cardStroke, lineWidth: 0.6)
            }
    }
}

/// The companion popover has a translucent, tinted shell, so its compact cards
/// use a lighter material surface that lets that context show through. Regular
/// app content continues to use the semantic, non-glass `macSweepCard` fill.
private struct MacSweepCompanionCardModifier: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        content
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(.ultraThinMaterial)
                }
            }
            .overlay {
                if !reduceTransparency {
                    shape.fill(MacSweepTheme.companionCardTint)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                shape.stroke(MacSweepTheme.companionCardStroke, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func macSweepCard(radius: CGFloat = MacSweepTheme.mediumRadius) -> some View {
        modifier(MacSweepCardModifier(radius: radius))
    }

    func macSweepCompanionCard(radius: CGFloat = MacSweepTheme.mediumRadius) -> some View {
        modifier(MacSweepCompanionCardModifier(radius: radius))
    }

    func macSweepListSurface() -> some View {
        scrollContentBackground(.hidden)
            .background(Color.clear)
    }
}

extension Color {
    static func adaptive(
        light: NSColor,
        dark: NSColor,
        lightHighContrast: NSColor? = nil,
        darkHighContrast: NSColor? = nil
    ) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                switch appearance.bestMatch(from: [
                    .aqua,
                    .darkAqua,
                    .accessibilityHighContrastAqua,
                    .accessibilityHighContrastDarkAqua,
                ]) {
                case .darkAqua:
                    return dark
                case .accessibilityHighContrastAqua:
                    return lightHighContrast ?? light
                case .accessibilityHighContrastDarkAqua:
                    return darkHighContrast ?? dark
                default:
                    return light
                }
            }
        )
    }
}
