import Foundation

/// "3:07" for a length in seconds. Lengths also arrive in shared files, and
/// `Int` stops the app on one that is not a sensible number.
nonisolated func clockTime(_ seconds: Double) -> String {
    let whole = seconds.isFinite ? Int(min(max(seconds, 0), 999_999).rounded()) : 0
    return String(format: "%d:%02d", whole / 60, whole % 60)
}
