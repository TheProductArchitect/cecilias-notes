import SwiftUI

/// One of eight cover tones a notebook can wear. Tones are *not*
/// theme-adaptive — a parchment notebook stays parchment in both light
/// and dark mode. The text colour and ghost-letter colour are paired
/// with the surface they sit on, not with the system theme.
///
/// `inkBlack` is reserved for explicit user choice — the auto-assigner
/// in `CoverToneAssigner` never picks it, so users who deliberately go
/// near-black are visually distinct from the default rotation.
enum NotebookCoverTone: String, Codable, CaseIterable {
    case parchment
    case studioWhite
    case ash
    case coal
    /// `midnight` is a cover-tone NAME — a navy/indigo notebook colour
    /// (#1a1a2e). It is NOT the `Theme.midnight` dark theme. The two
    /// share a word but represent unrelated concepts: this is a cover
    /// surface the user can pick (and that stays that hex regardless
    /// of the current theme), the other is the user's chosen dark
    /// theme. Don't rename either — both names are user-facing and
    /// established. Just be aware of the overlap.
    case midnight
    case moss
    case dusk
    case inkBlack

    /// Cover background. Fixed across themes.
    var background: Color { Color(hex: hex) }

    /// Also how the choice is saved and synced (`Notebook.coverColorHex`).
    nonisolated var hex: String {
        switch self {
        case .parchment:    return "#f5f0e8"
        case .studioWhite:  return "#ffffff"
        case .ash:          return "#e8e8e4"
        case .coal:         return "#2e2e2e"
        case .midnight:     return "#1a1a2e"
        case .moss:         return "#2a2e28"
        case .dusk:         return "#2e2228"
        case .inkBlack:     return "#0a0a0a"
        }
    }

    nonisolated init?(hex: String) {
        let all: [Self] = [.parchment, .studioWhite, .ash, .coal, .midnight, .moss, .dusk, .inkBlack]
        guard let tone = all.first(where: { $0.hex == hex }) else { return nil }
        self = tone
    }

    /// Foreground text colour paired with the background. Also fixed
    /// across themes.
    var textColor: Color {
        switch self {
        case .parchment:    return Color(hex: "#1a1209")
        case .studioWhite,
             .ash:          return Color(hex: "#0a0a0a")
        case .coal,
             .midnight,
             .moss,
             .dusk,
             .inkBlack:     return Color(hex: "#ffffff")
        }
    }

    /// Tint for the oversized ghost letter that bleeds behind cover
    /// content. 5% black on light tones, 5% white on dark.
    var ghostLetterColor: Color {
        isLight
            ? Color.black.opacity(0.05)
            : Color.white.opacity(0.05)
    }

    /// True when the cover needs a 0.5px hairline border so it doesn't
    /// disappear into a white surface (only studio-white).
    var requiresBorder: Bool { self == .studioWhite }

    /// True for the three light-stock tones. Drives ghost-letter colour
    /// and the "is this a light cover" decision points elsewhere.
    var isLight: Bool {
        switch self {
        case .parchment, .studioWhite, .ash: return true
        default:                             return false
        }
    }
}
