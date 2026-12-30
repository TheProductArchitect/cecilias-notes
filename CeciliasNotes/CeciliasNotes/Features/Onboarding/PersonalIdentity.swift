import Foundation
import SwiftData
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(WidgetKit)
import WidgetKit
#endif

// MARK: - Storage keys

enum PersonalIdentity {
    static let nameKey               = "app.user.name"
    static let onboardingCompletedKey = "app.onboarding.completed"

    /// App Group key the widget extension reads to render the
    /// possessive in the brand wordmark. Must be kept in sync with
    /// `nameKey` — every commit path that touches `nameKey` should
    /// call `mirrorNameToAppGroup()` so the widget never lags the
    /// app's identity.
    static let appGroupNameKey = "user.displayName"
    private static let appGroupSuite = "group.app.ceciliasnotes"

    /// Mirror the canonical user name into the App Group's shared
    /// `UserDefaults` so the widget extension can read it. Falls
    /// back to `nameKey` from `UserDefaults.standard` when no
    /// explicit value is supplied — useful from app-launch hooks
    /// that just want to make sure the App Group is in sync with
    /// whatever the user previously committed. No-ops cleanly in
    /// dev builds without the App Group entitlement.
    static func mirrorNameToAppGroup(_ name: String? = nil) {
        let resolved = name ?? UserDefaults.standard.string(forKey: nameKey) ?? ""
        let suite    = UserDefaults(suiteName: appGroupSuite)
        // Defensive guard — no-op when the value hasn't changed. This
        // makes the function safe to call from any stray site without
        // risking a write loop. `RootView.init` used to call it on
        // every re-evaluation, and even though that call has been
        // removed, the guard means any *future* accidental caller
        // can't relight the same fuse. Skips the UserDefaults write
        // AND the WidgetCenter reload — both are pointless when the
        // stored value is already what we'd write.
        let existing = suite?.string(forKey: appGroupNameKey) ?? ""
        guard existing != resolved else { return }
        suite?.set(resolved, forKey: appGroupNameKey)
        publishNameToCloud(resolved)
        #if DEBUG
        dlog("[PersonalIdentity] mirror → \(appGroupSuite)/\(appGroupNameKey) = \"\(resolved)\"")
        #endif
        // WidgetKit's natural refresh cadence is up to 15 minutes;
        // without an explicit reload the brand-mark possessive
        // (e.g. "cecilia's") lags every name change. `reloadAllTimelines`
        // tells the system to re-fetch every active widget's data
        // and re-render — the user sees the new name within
        // 2–3s on the home / lock screen. macOS builds skip this —
        // WidgetKit is iOS-only in this project's scope for now.
        #if canImport(WidgetKit) && !os(macOS)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}

// MARK: - Name shared between the user's devices

extension PersonalIdentity {
    private static let cloudNameKey = "user.displayName"

    /// Off in tests and when the user turned iCloud sync off.
    private static var usesCloud: Bool {
        let info = ProcessInfo.processInfo
        return !info.arguments.contains("-uiTesting")
            && info.environment["XCTestConfigurationFilePath"] == nil
            && info.environment["XCTestBundlePath"] == nil
            && !UserDefaults.standard.bool(forKey: ModelContainer.swiftDataCloudKitDisabledKey)
    }

    /// The user cleared their name in Settings.
    static func removeNameFromCloud() {
        guard usesCloud else { return }
        NSUbiquitousKeyValueStore.default.removeObject(forKey: cloudNameKey)
    }

    /// Call at launch: fetches the name chosen on another device, or
    /// shares this device's name if there is none yet.
    static func startCloudSync() {
        guard usesCloud else { return }
        NSUbiquitousKeyValueStore.default.synchronize()
        if cloudName == nil, let name = UserDefaults.standard.string(forKey: nameKey) {
            publishNameToCloud(name)
        }
    }

    private static func publishNameToCloud(_ name: String) {
        guard usesCloud, !name.isEmpty,
              NSUbiquitousKeyValueStore.default.string(forKey: cloudNameKey) != name else { return }
        NSUbiquitousKeyValueStore.default.set(name, forKey: cloudNameKey)
    }

    private static var cloudName: String? {
        guard usesCloud,
              let name = NSUbiquitousKeyValueStore.default.string(forKey: cloudNameKey),
              case .accept(let accepted) = validateName(name) else { return nil }
        return accepted
    }

    /// Set this device up with the name from the user's other device.
    /// Returns false when there is none, or this device already has one.
    @discardableResult
    static func adoptCloudName() -> Bool {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: onboardingCompletedKey), let name = cloudName else { return false }
        defaults.set(name, forKey: nameKey)
        defaults.set(true, forKey: onboardingCompletedKey)
        mirrorNameToAppGroup(name)
        return true
    }
}

// MARK: - Name validation

/// Outcome of validating a name TextField. Onboarding now requires a
/// name on first launch — the Continue button is disabled when input
/// is empty, so this validator is only invoked on non-empty input.
/// Empty input therefore falls through to `.invalid` (the defensive
/// choice if a future caller forgets the gate); callers that want a
/// "clear the name" path (Settings → About) should handle the
/// empty case themselves before calling.
enum NameValidationResult: Sendable {
    /// Valid input. The associated value is the stored name (first
    /// whitespace-separated word, original casing preserved).
    case accept(String)
    /// Empty input, or contains digits or emoji. Show
    /// "Letters only, please." inline for the latter.
    case invalid
}

// Manual nonisolated Equatable. The module hosts @MainActor types,
// so synthesised conformance gets inferred MainActor — and the
// XCTest assertion helpers consume Equatable from a nonisolated
// context, which fails. Hand-writing the witness side-steps the
// inference.
extension NameValidationResult: Equatable {
    nonisolated static func == (lhs: NameValidationResult, rhs: NameValidationResult) -> Bool {
        switch (lhs, rhs) {
        case (.accept(let a), .accept(let b)): return a == b
        case (.invalid, .invalid):             return true
        default:                                return false
        }
    }
}

/// Runs the validation rules from the spec.
///   • empty / whitespace               → invalid (callers must gate)
///   • any digit (U+0030…U+0039)        → invalid
///   • any extended-pictographic emoji   → invalid
///   • otherwise → accept(firstWord)
///
/// Apostrophes, hyphens, diacritics, non-Latin letters all pass through.
func validateName(_ input: String) -> NameValidationResult {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .invalid }

    for scalar in trimmed.unicodeScalars {
        // Digits.
        if scalar.value >= 0x30 && scalar.value <= 0x39 {
            return .invalid
        }
        // Emoji. `isEmojiPresentation` catches the typical pictographic
        // emoji (faces, hearts, etc.). Some letter-like scalars below
        // U+2600 confuse `isEmoji` alone, so we require the
        // *presentation* property as the disqualifier.
        if scalar.properties.isEmojiPresentation {
            return .invalid
        }
    }

    let firstWord = trimmed.split(whereSeparator: { $0.isWhitespace })
        .first
        .map(String.init) ?? ""
    if firstWord.isEmpty { return .invalid }
    return .accept(firstWord)
}

// MARK: - Icon variant mapping

/// Maps a name (or arbitrary first character) to one of the 26 alternate
/// icon keys (`a` … `z`), or `nil` if no Latin letter is reachable. Strips
/// diacritics so "Naïve" → "n", "Émile" → "e", "Ångström" → "a". Returns
/// `nil` for names that don't start with a Latin letter (Cyrillic,
/// Chinese, Arabic, etc.) — those keep the default app icon.
enum BrandIcon {
    static func variantKey(for firstCharacter: Character) -> String? {
        // Diacritic strip via folding; works for Latin-derived scripts
        // including Vietnamese, Polish, Czech, Turkish.
        let stripped = String(firstCharacter)
            .folding(options: .diacriticInsensitive, locale: .current)
        guard let asciiChar = stripped.lowercased().first,
              asciiChar.isLetter,
              asciiChar.isASCII
        else { return nil }
        return String(asciiChar)
    }

    /// Convenience wrapper: takes the user's full name (possibly empty),
    /// returns the key — or nil if no valid letter is reachable.
    static func variantKey(forName name: String) -> String? {
        guard let firstChar = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .first
        else { return nil }
        return variantKey(for: firstChar)
    }
}

// MARK: - Greeting

/// Possessive grammar for the Library home greeting.
///   • Empty name → empty string (Library shows nothing in that slot).
///   • Name ending in "s" (case-insensitive) → "name' notes" (Chris' notes).
///   • Otherwise → "name's notes" (alex's notes).
/// Entire string is lowercased — matches the wordmark convention.
func libraryGreeting(forName name: String) -> String {
    guard !name.isEmpty else { return "" }
    let lower  = name.lowercased()
    let suffix = lower.hasSuffix("s") ? "'" : "'s"
    return "\(lower)\(suffix) notes"
}

// MARK: - Icon switching
//
// The app icon mirrors the first letter of the user's name — one
// bundled alternate icon per letter; the primary is the "C."
// letterform.
//
// iOS 26 issue: `UIApplication.setAlternateIconName(_:)` can fail
// with `NSPOSIXErrorDomain` 35 (EAGAIN) when invoked during scene
// churn — notably right after onboarding, while the keyboard is
// dismissing and the trait environment is still transitioning —
// because the system can't present its mandatory "you changed the
// icon for…" alert (which apps cannot suppress).
//
// Design — `reconcileAppIcon()` is idempotent and self-healing:
//   • It derives the desired icon from the stored user name and, if
//     the live `alternateIconName` doesn't match, runs a gated swap.
//     Nothing is consumed — a failed attempt simply leaves the
//     mismatch in place for the next reconcile to retry.
//   • It runs from `LibraryView.onAppear` (every launch and every
//     return to the library) and on theme apply, so a swap that
//     loses the iOS 26 race during onboarding lands automatically on
//     a later, settled pass — no user action, no Settings toggle.
//   • `IconUpdateGate` still holds each attempt until the scene is
//     foreground-active and the keyboard dismissed; the in-session
//     retry covers residual `LSIconAlertManager` contention.
//
// This replaces an earlier one-shot `pendingIconUpdateKey` scheme
// that removed its pending flag *before* attempting the swap — so a
// single EAGAIN failure stranded the icon permanently with no retry
// path. The mandatory system alert still appears whenever a swap
// finally succeeds.

// The app icon reconcile system is iOS-only — macOS apps carry
// their icon in the app bundle as a static `.icns` and can't swap
// alternates at runtime. We keep the function symbols visible on
// macOS as no-ops so shared library-onAppear code paths that call
// `reconcileAppIcon()` compile cleanly.
#if canImport(UIKit)

/// True while a reconcile swap is queued in the gate or its retry
/// chain is running — prevents overlapping attempts (and duplicate
/// system alerts) when several call sites reconcile at once.
@MainActor private var iconReconcileInFlight = false

/// Icon key this session already confirmed (or successfully set).
/// `UIApplication.alternateIconName` is a synchronous LaunchServices
/// round-trip (`LSApplicationRecord.alternateIconName` →
/// `dispatch_sync`) on the main thread; with lsd busy it blocked the
/// main thread indefinitely (sampled in unit-test hosts, 2026-11-06).
/// Library onAppear / theme change / launch all reconcile, so query
/// once per desired key per session instead of on every appearance.
@MainActor private var iconKeyConfirmedThisSession: String??

/// Hosted by XCTest (unit-test host app, or a `-uiTesting` UI run).
/// Icon swaps are cosmetic and their system alert + LaunchServices
/// IPC have hung both kinds of test run.
private var isRunningUnderTests: Bool {
    let info = ProcessInfo.processInfo
    return info.arguments.contains("-uiTesting")
        || info.environment["XCTestConfigurationFilePath"] != nil
        || info.environment["XCTestBundlePath"] != nil
}

/// Reconcile the app icon toward the user's name. Idempotent and
/// self-healing: no-ops when the icon already matches, and a failed
/// attempt leaves the mismatch for the next call to retry. Safe to
/// call from any settled view's `onAppear` and on theme change.
///
/// `preferredName` lets a caller that's mid-write (onboarding
/// completion) pass the name explicitly; otherwise the stored
/// `nameKey` value is the source of truth.
@MainActor
func reconcileAppIcon(preferredName: String? = nil) {
    // The mandatory "you have changed the icon" system alert scrims
    // the whole app and blocks every synthesized tap — UI tests were
    // failing on unrelated flows because the library's onAppear
    // reconcile fired this alert mid-test. `updateAppIcon(for:)` is
    // already guarded; the guard has to live HERE too because
    // LibraryView / ThemeManager / app-launch call this directly.
    guard !isRunningUnderTests else { return }
    let name = preferredName
        ?? UserDefaults.standard.string(forKey: PersonalIdentity.nameKey)
        ?? ""
    let desiredKey = BrandIcon.variantKey(forName: name)
    // Already matched this session — skip the LaunchServices query.
    if case .some(let confirmed) = iconKeyConfirmedThisSession, confirmed == desiredKey { return }
    let app = UIApplication.shared
    guard app.supportsAlternateIcons else { return }
    guard app.alternateIconName != desiredKey else {
        iconKeyConfirmedThisSession = .some(desiredKey)
        return
    }
    guard !iconReconcileInFlight else {
        return
    }

    iconReconcileInFlight = true
    IconUpdateGate.shared.whenReady {
        setAlternateIconWithRetry(desiredKey, attemptsLeft: 3)
    }
}

/// Onboarding entry point. The name is already being written to
/// `nameKey` by the onboarding flow; this forwards to
/// `reconcileAppIcon`, passing the name explicitly in case that
/// write hasn't landed yet.
@MainActor
func updateAppIcon(for name: String) {
    // The system "Change App Icon?" alert hangs XCTest's accessibility
    // snapshot for up to 60s. Skip the icon change entirely during UI
    // tests — it's cosmetic and unrelated to any test assertion.
    guard !isRunningUnderTests else { return }
    reconcileAppIcon(preferredName: name)
}

/// Gated swap with a short in-session retry. `IconUpdateGate` has
/// already held this until the scene/keyboard are settled; the
/// 1s-spaced retries cover residual `LSIconAlertManager` contention.
/// On exhaustion the in-flight flag is cleared so the next
/// `reconcileAppIcon()` — next library appearance or launch —
/// retries automatically.
@MainActor
private func setAlternateIconWithRetry(_ key: String?, attemptsLeft: Int) {
    let app = UIApplication.shared
    app.setAlternateIconName(key) { error in
        // `setAlternateIconName`'s completion is not guaranteed on
        // the main thread — hop back before touching UIKit/state.
        Task { @MainActor in
            if error != nil {
                if attemptsLeft > 1 {
                    try? await Task.sleep(for: .seconds(1))
                    setAlternateIconWithRetry(key, attemptsLeft: attemptsLeft - 1)
                } else {
                    // Give up for this session — `reconcileAppIcon()`
                    // retries on the next library appearance.
                    iconReconcileInFlight = false
                }
            } else {
                iconKeyConfirmedThisSession = .some(key)
                iconReconcileInFlight = false
            }
        }
    }
}

#elseif os(macOS)

import AppKit

@MainActor
func reconcileAppIcon(preferredName: String? = nil) {
    let name = preferredName
        ?? UserDefaults.standard.string(forKey: PersonalIdentity.nameKey)
        ?? ""
    let letter = BrandIcon.variantKey(forName: name).flatMap(\.first) ?? "c"
    let image = MacBrandIconRenderer.render(letter: letter, size: 512)
    NSApplication.shared.applicationIconImage = image
}

@MainActor
func updateAppIcon(for name: String) {
    guard !ProcessInfo.processInfo.arguments.contains("-uiTesting") else { return }
    reconcileAppIcon(preferredName: name)
}

#else

/// macOS stub — the app icon lives in the bundle and isn't swappable
/// at runtime, so onboarding + library `onAppear` calls no-op cleanly.
@MainActor func reconcileAppIcon(preferredName: String? = nil) { }
@MainActor func updateAppIcon(for name: String) { }

#endif
