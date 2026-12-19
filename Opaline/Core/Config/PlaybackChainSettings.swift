import Foundation

/// The user's playback chain: which steps are on, and in what order.
///
/// Playback used to pick sources by a hardcoded ladder, and every time YouTube
/// moved, the ladder was wrong in a way only a release could fix. This is the
/// same decision expressed as data, so it can be reordered on the device.
enum PlaybackChainSettings {
    /// Keep the known-good visionOS path first. TV SABR remains a fallback:
    /// putting it first caused ordinary videos to enter the failing TV stream.
    static let defaultOrder = [
        "visionos.range", "visionos.sabr", "tv.sabr", "tv.sabr.wiiu", "progressive"
    ]
    private static let previousDefaultOrder = [
        "visionos.range", "visionos.sabr", "tv.sabr", "progressive"
    ]
    private static let previousTVFirstDefault = [
        "tv.sabr", "visionos.range", "visionos.sabr", "progressive"
    ]
    /// Everything is on by default: a step that cannot run (TV without an
    /// account) already skips itself.
    static let defaultEnabled = defaultOrder

    static var order: [String] {
        get {
            let stored = UserDefaults.standard
                .stringArray(forKey: UserDefaultsKeys.Debug.playbackChainOrder)
            guard let stored, !stored.isEmpty else {
                return defaultOrder
            }
            // Migrate only the exact former default. Preserve an order the
            // user deliberately customized.
            if stored == previousDefaultOrder || stored == previousTVFirstDefault {
                return defaultOrder
            }
            // A step added by a later version is unknown to the stored order;
            // append it rather than dropping it silently.
            return stored + defaultOrder.filter { !stored.contains($0) }
        }
        set {
            UserDefaults.standard.set(
                newValue, forKey: UserDefaultsKeys.Debug.playbackChainOrder
            )
        }
    }

    static var enabled: Set<String> {
        get {
            let stored = UserDefaults.standard
                .stringArray(forKey: UserDefaultsKeys.Debug.playbackChainEnabled)
            guard let stored else {
                return Set(defaultEnabled)
            }
            if stored == previousDefaultOrder || stored == previousTVFirstDefault {
                return Set(defaultEnabled)
            }
            var result = Set(stored)
            if result.contains("tv.sabr") {
                result.insert("tv.sabr.wiiu")
            }
            return result
        }
        set {
            UserDefaults.standard.set(
                Array(newValue), forKey: UserDefaultsKeys.Debug.playbackChainEnabled
            )
        }
    }

    /// The steps to try, in order: enabled, and possible for this session.
    static func activeSteps(
        from registry: PlaybackStepRegistry = .default,
        isSignedIn: Bool = OAuthClient.shared.isSignedIn
    ) -> [PlaybackStep] {
        let on = enabled
        return order
            .compactMap { registry.step(id: $0) }
            .filter { on.contains($0.id) }
            .filter { isSignedIn || !$0.requiresSignIn }
    }
}
