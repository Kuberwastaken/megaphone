import Foundation

/// Whether Megaphone may read the window in front of the user — on this Mac
/// only — to understand what they are doing.
///
/// One setting, used wherever the screen is read: a spoken request that
/// points at what is on screen ("reply to this email"), and meetings, which
/// take a call's title and the people on it from the call window. It began
/// as an option under Ask Megaphone and keeps that storage key, so a choice
/// made there carries over.
enum OnScreenContext {
    static let storageKey = "wake_screen_context_enabled"

    enum Status: Equatable {
        case ready
        /// The user turned the setting off.
        case turnedOff
        /// The setting is on but macOS has not granted Accessibility.
        case needsAccessibility
    }

    /// On unless the user has turned it off.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: storageKey) == nil ? true : defaults.bool(forKey: storageKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: storageKey)
    }

    /// What, if anything, stands between Megaphone and the window. The
    /// setting is reported first: with it off, the permission is moot.
    static func status(enabled: Bool, accessibilityTrusted: Bool) -> Status {
        guard enabled else { return .turnedOff }
        return accessibilityTrusted ? .ready : .needsAccessibility
    }
}
