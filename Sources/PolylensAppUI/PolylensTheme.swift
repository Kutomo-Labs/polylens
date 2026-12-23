import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Shared Polylens brand palette. Kept deliberately small: the brand blue is
/// applied as an accent/tint and on a single contained hero, not as a full-bleed
/// wash behind Liquid Glass bars.
enum PolylensPalette {
    static let iconBlue = Color(
        light: Color(red: 0.114, green: 0.306, blue: 0.847),
        dark: Color(red: 0.376, green: 0.647, blue: 0.980)
    )
    /// Fill for prominent buttons with white content; unlike `iconBlue` it stays
    /// dark enough for white text in dark mode.
    static let buttonBlue = Color(red: 0.114, green: 0.306, blue: 0.847)
    static let iconInk = Color(
        light: Color(red: 0.122, green: 0.161, blue: 0.216),
        dark: Color(red: 0.898, green: 0.918, blue: 0.945)
    )
    static let titleText = Color(
        light: Color(red: 0.122, green: 0.161, blue: 0.216),
        dark: .white
    )
    static let panelBlue = Color(
        light: Color(red: 0.902, green: 0.941, blue: 1.0),
        dark: Color(red: 0.070, green: 0.102, blue: 0.180)
    )
}

/// Caps a full-screen `List`/`Form` at a comfortable reading column on
/// regular-width layouts (large iPad windows) while leaving compact widths —
/// iPhone and narrowed iPadOS windows — full-bleed. Keyed on
/// `horizontalSizeClass`, not device idiom, so it re-flows live as an iPadOS
/// window is resized across the compact/regular boundary.
///
/// The column is centered, with a matching `systemGroupedBackground` painted
/// behind the constrained frame so the grey surface stays full-bleed on both
/// sides. The list keeps its own grouped background (we don't hide
/// `scrollContentBackground`), so on compact width the large title's scroll-edge
/// effect is preserved — the two identical greys read as one seamless surface.
/// No-op on macOS.
///
/// Centering only aligns cleanly because `adaptiveTabTitle` suppresses the
/// system large title on regular width; a big left-pinned title would otherwise
/// drift away from the centered column.
private struct ReadableFormWidth: ViewModifier {
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if sizeClass == .regular {
            content
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
                .background(Color(.systemGroupedBackground))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Renders the large per-tab title on compact width (iPhone, narrow iPadOS
/// windows) and suppresses it on regular width, where the centered top tab pill
/// ("Home | Settings") already labels the screen and a big left-pinned title
/// would clash with the centered content column. Keyed on `horizontalSizeClass`
/// so it flips live as an iPadOS window is resized. No-op on macOS.
private struct AdaptiveTabTitle: ViewModifier {
    let title: String
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if sizeClass == .regular {
            content
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
        } else {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
        }
        #else
        content
        #endif
    }
}

extension View {
    /// Apply to a `List`/`Form` root inside a `NavigationStack`. See
    /// `ReadableFormWidth`.
    func readableFormWidth() -> some View {
        modifier(ReadableFormWidth())
    }

    /// Apply to a tab root's `List`/`Form`. See `AdaptiveTabTitle`.
    func adaptiveTabTitle(_ title: String) -> some View {
        modifier(AdaptiveTabTitle(title: title))
    }
}

extension Color {
    init(light: Color, dark: Color) {
        #if os(iOS)
        self.init(uiColor: UIColor { traitCollection in
            traitCollection.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light)
        })
        #elseif os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            let bestMatch = appearance.bestMatch(from: [.darkAqua, .aqua])
            return bestMatch == .darkAqua ? NSColor(dark) : NSColor(light)
        })
        #else
        self = light
        #endif
    }
}
