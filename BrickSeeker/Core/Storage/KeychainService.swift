import Foundation
import Security

enum KeychainKey: String, CaseIterable {
    case apiKey = "rebrickable_api_key"
    case userToken = "rebrickable_user_token"
    case bricksetApiKey = "brickset_api_key"
    case bricksetUserHash = "brickset_user_hash"
    case bricklinkConsumerKey = "bricklink_consumer_key"
    case bricklinkConsumerSecret = "bricklink_consumer_secret"
    case bricklinkToken = "bricklink_token"
    case bricklinkTokenSecret = "bricklink_token_secret"
}

/// Whether a Keychain item is there — with "couldn't tell" as a first-class answer rather than a
/// `Bool` that has to lie one way or the other.
///
/// Collapsing the third case into `false` is exactly what caused #249: a Keychain read attempted
/// while the device is locked comes back `errSecInteractionNotAllowed`, the app read that as "no
/// API key configured", and showed the user a banner accusing them of not having set up an app
/// they had in fact set up. Only `errSecItemNotFound` means absent; every other status means *ask
/// again later*.
enum KeychainItemState: Equatable {
    case present
    case absent
    /// The item could not be read — device locked, or any other `SecItemCopyMatching` failure.
    case undetermined

    /// The item is known not to exist. **The only** basis on which the app may tell the user that
    /// something isn't configured, or offer to configure it.
    var isKnownMissing: Bool { self == .absent }

    /// The item is there and readable right now — for deciding whether a call needing that
    /// credential can be attempted at all, where `.undetermined` must not count as a yes.
    var isUsable: Bool { self == .present }
}

final class KeychainService: @unchecked Sendable {
    static let shared = KeychainService()

    /// The accessibility class every item is written with.
    ///
    /// `AfterFirstUnlock` rather than `WhenUnlocked` (#249c) because BrickSeeker legitimately reads
    /// credentials while the device is locked, and under `WhenUnlocked` those reads simply fail:
    /// the `BGAppRefreshTask` of #230 needs the BrickLink OAuth credentials and runs *mostly*
    /// locked, and `CheckSetPriceIntent` needs the Rebrickable key to answer Siri from the lock
    /// screen. `ThisDeviceOnly` is deliberately kept — the items stay out of iCloud Keychain and
    /// out of device backups, which is what `PRIVACY.md`/`PrivacyDetailView` promise.
    /// Bridged to `String` rather than held as the raw `CFString`, which isn't `Sendable` and so
    /// can't be a `static let` under Swift 6 — it bridges back on its way into the query dictionary.
    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String

    private static let accessibilityMigrationKey = "KeychainAccessibilityMigratedToAfterFirstUnlock"

    private init() {}

    func save(key: KeychainKey, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key.rawValue
        ]
        SecItemDelete(query as CFDictionary)

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = Self.accessibility
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func load(key: KeychainKey) -> String? {
        copy(key: key).value
    }

    /// Distinguishes "no such item" from "couldn't read it" — see `KeychainItemState`. Callers that
    /// only need the value keep using `load`; callers about to *tell the user something isn't
    /// configured* must come through here.
    func state(of key: KeychainKey) -> KeychainItemState {
        let result = copy(key: key)
        if result.value != nil { return .present }
        // Anything else — `errSecInteractionNotAllowed` from a locked device above all, but also a
        // stored value that isn't valid UTF-8 — is unknown, not missing.
        return result.status == errSecItemNotFound ? .absent : .undetermined
    }

    /// The one read, keeping the `OSStatus` that `load` throws away.
    private func copy(key: KeychainKey) -> (value: String?, status: OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return (nil, status) }
        return (String(data: data, encoding: .utf8), status)
    }

    /// Re-stamps already-stored items with `Self.accessibility`.
    ///
    /// `kSecAttrAccessible` is fixed at write time, so changing `save` alone would leave every
    /// existing install stuck on the old `WhenUnlocked…` class — i.e. #249 would stay unfixed for
    /// precisely the users who had already configured the app.
    ///
    /// Idempotent, and safe to call on every launch: completion is only recorded once a pass gets
    /// through with no locked-Keychain failure. That matters because a launch can itself be a
    /// `BGAppRefreshTask` wake-up on a locked device, which is the one moment an old-class item
    /// can't be updated — so the migration simply retries at the next launch.
    func migrateAccessibilityIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.accessibilityMigrationKey) else { return }

        var allMigrated = true
        for key in KeychainKey.allCases {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: key.rawValue
            ]
            let attributes: [String: Any] = [kSecAttrAccessible as String: Self.accessibility]
            let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            // An item that was never stored needs no migration — that's a pass, not a failure.
            if status != errSecSuccess, status != errSecItemNotFound {
                allMigrated = false
            }
        }

        if allMigrated {
            UserDefaults.standard.set(true, forKey: Self.accessibilityMigrationKey)
        }
    }

    func delete(key: KeychainKey) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key.rawValue
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Tri-state on purpose — there is no `hasAPIKey: Bool` any more (#249). Callers pick between
    /// `.isKnownMissing` (may I say it isn't configured?) and `.isUsable` (may I make the call?),
    /// which are *not* opposites when the answer is `.undetermined`.
    var apiKeyState: KeychainItemState {
        state(of: .apiKey)
    }

    var userTokenState: KeychainItemState {
        state(of: .userToken)
    }

    var bricksetUserHashState: KeychainItemState {
        state(of: .bricksetUserHash)
    }

    /// All four OAuth 1.0a values, or `nil` if any is missing/empty — BrickLink signing requires
    /// the full set, there's no partial-credentials mode.
    var brickLinkOAuth1Credentials: BrickLinkOAuth1Credentials? {
        guard let consumerKey = load(key: .bricklinkConsumerKey), !consumerKey.isEmpty,
              let consumerSecret = load(key: .bricklinkConsumerSecret), !consumerSecret.isEmpty,
              let token = load(key: .bricklinkToken), !token.isEmpty,
              let tokenSecret = load(key: .bricklinkTokenSecret), !tokenSecret.isEmpty else {
            return nil
        }
        return BrickLinkOAuth1Credentials(
            consumerKey: consumerKey, consumerSecret: consumerSecret, token: token, tokenSecret: tokenSecret
        )
    }

    func clearAll() {
        KeychainKey.allCases.forEach { delete(key: $0) }
    }
}
