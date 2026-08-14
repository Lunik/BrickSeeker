import Foundation
import Observation
import SwiftData

@Observable
@MainActor
final class SettingsViewModel {
    var apiKey: String
    var username = ""
    var password = ""
    var isLinkingAccount = false
    var linkAccountErrorMessage: String?
    var isAccountLinked: Bool

    var bricksetApiKey: String
    var bricksetUsername = ""
    var bricksetPassword = ""
    var isLinkingBricksetAccount = false
    var linkBricksetAccountErrorMessage: String?
    var isBricksetAccountLinked: Bool

    var bricklinkConsumerKey: String
    var bricklinkConsumerSecret: String
    var bricklinkToken: String
    var bricklinkTokenSecret: String

    var isUpdatingOfflineCatalog = false
    var offlineCatalogDownloadProgress: Double = 0
    var offlineCatalogErrorMessage: String?
    var offlineCatalogMetadata: OfflineCatalogStore.Metadata?

    var isUpdatingMinifigCatalog = false
    var minifigCatalogDownloadProgress: Double = 0
    var minifigCatalogErrorMessage: String?
    var minifigCatalogMetadata: OfflineMinifigCatalogStore.Metadata?

    private let offlineCatalogStore: OfflineCatalogStore
    private let minifigCatalogStore: OfflineMinifigCatalogStore
    /// Set right before `cancelActiveDownloadPreservingProgress()` so the resulting
    /// `.networkUnavailable` thrown back into `downloadOfflineCatalog()` is recognized as a
    /// deliberate pause (app backgrounding) rather than a real connectivity failure, and shown
    /// with reassuring copy instead of an error.
    private var pausedForBackgrounding = false

    private let repository: RebrickableRepositoryProtocol
    private let bricksetRepository: BricksetRepositoryProtocol

    init(
        repository: RebrickableRepositoryProtocol = RebrickableRepository(),
        bricksetRepository: BricksetRepositoryProtocol = BricksetRepository(),
        offlineCatalogStore: OfflineCatalogStore = .shared,
        minifigCatalogStore: OfflineMinifigCatalogStore = .shared
    ) {
        self.apiKey = KeychainService.shared.load(key: .apiKey) ?? ""
        self.isAccountLinked = KeychainService.shared.load(key: .userToken) != nil
        self.bricksetApiKey = KeychainService.shared.load(key: .bricksetApiKey) ?? ""
        self.isBricksetAccountLinked = !KeychainService.shared.bricksetUserHashState.isKnownMissing
        self.bricklinkConsumerKey = KeychainService.shared.load(key: .bricklinkConsumerKey) ?? ""
        self.bricklinkConsumerSecret = KeychainService.shared.load(key: .bricklinkConsumerSecret) ?? ""
        self.bricklinkToken = KeychainService.shared.load(key: .bricklinkToken) ?? ""
        self.bricklinkTokenSecret = KeychainService.shared.load(key: .bricklinkTokenSecret) ?? ""
        self.repository = repository
        self.bricksetRepository = bricksetRepository
        self.offlineCatalogStore = offlineCatalogStore
        self.offlineCatalogMetadata = offlineCatalogStore.metadata
        self.minifigCatalogStore = minifigCatalogStore
        self.minifigCatalogMetadata = minifigCatalogStore.metadata
    }

    var hasResumableOfflineCatalogDownload: Bool {
        offlineCatalogStore.hasResumableDownload
    }

    /// At least one BrickLink field filled in — partial entry is allowed to save (#146), the
    /// full-4-values requirement is `isBrickLinkConfigured` below.
    var hasAnyBrickLinkCredential: Bool {
        !bricklinkConsumerKey.isEmpty || !bricklinkConsumerSecret.isEmpty
            || !bricklinkToken.isEmpty || !bricklinkTokenSecret.isEmpty
    }
    /// All 4 BrickLink values present — the section is fully configured and prices can be
    /// fetched from BrickLink.
    var isBrickLinkConfigured: Bool {
        !bricklinkConsumerKey.isEmpty && !bricklinkConsumerSecret.isEmpty
            && !bricklinkToken.isEmpty && !bricklinkTokenSecret.isEmpty
    }
    /// Save as soon as any section actually has something to persist (#146) — previously gated
    /// on `apiKey` alone, which made a BrickLink-only or Brickset-only entry impossible to save.
    var canSave: Bool {
        !apiKey.isEmpty || !bricksetApiKey.isEmpty || hasAnyBrickLinkCredential
    }
    var canLinkAccount: Bool { !apiKey.isEmpty && !username.isEmpty && !password.isEmpty }
    var canLinkBricksetAccount: Bool { !bricksetApiKey.isEmpty && !bricksetUsername.isEmpty && !bricksetPassword.isEmpty }

    func downloadOfflineCatalog() async {
        isUpdatingOfflineCatalog = true
        offlineCatalogDownloadProgress = 0
        offlineCatalogErrorMessage = nil
        pausedForBackgrounding = false
        defer { isUpdatingOfflineCatalog = false }

        do {
            try await offlineCatalogStore.download { [weak self] value in
                self?.offlineCatalogDownloadProgress = value
            }
            offlineCatalogMetadata = offlineCatalogStore.metadata
        } catch let error as APIError {
            if pausedForBackgrounding {
                offlineCatalogErrorMessage = String(localized: "Téléchargement interrompu — il reprendra où il s'est arrêté à la prochaine ouverture.")
            } else {
                offlineCatalogErrorMessage = error.errorDescription
            }
        } catch {
            offlineCatalogErrorMessage = String(localized: "Téléchargement impossible. Vérifiez votre réseau.")
        }
    }

    /// Called from `SettingsView`'s `scenePhase` observer when the app stops being active. If a
    /// download is in flight, pauses it so its resume data is preserved instead of being lost to
    /// the app suspending/terminating mid-transfer (see `OfflineCatalogStore.
    /// cancelActiveDownloadPreservingProgress`).
    func handleScenePhaseChange(isActive: Bool) {
        guard !isActive else { return }
        if isUpdatingOfflineCatalog {
            pausedForBackgrounding = true
            offlineCatalogStore.cancelActiveDownloadPreservingProgress()
        }
        if CollectionPriceUpdater.shared.isRunning {
            CollectionPriceUpdater.shared.cancelPreservingProgress()
        }
        if BricksetWishlistImporter.shared.isRunning {
            BricksetWishlistImporter.shared.cancelPreservingProgress()
        }
    }

    func purgeOfflineCatalog() {
        offlineCatalogStore.purge()
        offlineCatalogMetadata = nil
    }

    /// Downloads the minifig catalogue (issue #170's "Mes minifigs" gallery). Unlike
    /// `downloadOfflineCatalog()`, this isn't resumable across app restarts — see
    /// `OfflineMinifigCatalogStore`'s doc for why (combined payload is small enough that a retry
    /// is cheap) — so there's no `pausedForBackgrounding`-style distinction here, just a plain
    /// error message on failure.
    func downloadMinifigCatalog() async {
        isUpdatingMinifigCatalog = true
        minifigCatalogDownloadProgress = 0
        minifigCatalogErrorMessage = nil
        defer { isUpdatingMinifigCatalog = false }

        do {
            try await minifigCatalogStore.download { [weak self] value in
                self?.minifigCatalogDownloadProgress = value
            }
            minifigCatalogMetadata = minifigCatalogStore.metadata
        } catch let error as APIError {
            minifigCatalogErrorMessage = error.errorDescription
        } catch {
            minifigCatalogErrorMessage = String(localized: "Téléchargement impossible. Vérifiez votre réseau.")
        }
    }

    func purgeMinifigCatalog() {
        minifigCatalogStore.purge()
        minifigCatalogMetadata = nil
    }

    /// Delete-on-empty for every key, not just a conditional save: with `canSave` no longer
    /// requiring `apiKey` (#146), leaving a field blank and tapping "Enregistrer" must actually
    /// clear that credential from the Keychain — persisting an empty string instead would make
    /// `apiKeyState`/`isBrickLinkConfigured` wrongly report "configured" (empty-string API key
    /// still sends an `Authorization: key ` header, dismissed banners would never come back).
    func save() {
        if apiKey.isEmpty {
            KeychainService.shared.delete(key: .apiKey)
        } else {
            KeychainService.shared.save(key: .apiKey, value: apiKey)
        }
        if bricksetApiKey.isEmpty {
            KeychainService.shared.delete(key: .bricksetApiKey)
        } else {
            KeychainService.shared.save(key: .bricksetApiKey, value: bricksetApiKey)
        }
        if bricklinkConsumerKey.isEmpty {
            KeychainService.shared.delete(key: .bricklinkConsumerKey)
        } else {
            KeychainService.shared.save(key: .bricklinkConsumerKey, value: bricklinkConsumerKey)
        }
        if bricklinkConsumerSecret.isEmpty {
            KeychainService.shared.delete(key: .bricklinkConsumerSecret)
        } else {
            KeychainService.shared.save(key: .bricklinkConsumerSecret, value: bricklinkConsumerSecret)
        }
        if bricklinkToken.isEmpty {
            KeychainService.shared.delete(key: .bricklinkToken)
        } else {
            KeychainService.shared.save(key: .bricklinkToken, value: bricklinkToken)
        }
        if bricklinkTokenSecret.isEmpty {
            KeychainService.shared.delete(key: .bricklinkTokenSecret)
        } else {
            KeychainService.shared.save(key: .bricklinkTokenSecret, value: bricklinkTokenSecret)
        }
    }

    func linkAccount() async -> Bool {
        guard !apiKey.isEmpty, !username.isEmpty, !password.isEmpty else { return false }

        isLinkingAccount = true
        linkAccountErrorMessage = nil
        defer { isLinkingAccount = false }

        do {
            let userToken = try await repository.authenticate(apiKey: apiKey, username: username, password: password)
            KeychainService.shared.save(key: .userToken, value: userToken)
            username = ""
            password = ""
            isAccountLinked = true
            return true
        } catch let error as APIError {
            linkAccountErrorMessage = error.errorDescription
            password = ""
            return false
        } catch {
            linkAccountErrorMessage = String(localized: "Connexion impossible. Vérifiez votre réseau.")
            password = ""
            return false
        }
    }

    func unlinkAccount() {
        KeychainService.shared.delete(key: .userToken)
        isAccountLinked = false
    }

    func linkBricksetAccount() async -> Bool {
        guard !bricksetApiKey.isEmpty, !bricksetUsername.isEmpty, !bricksetPassword.isEmpty else { return false }

        isLinkingBricksetAccount = true
        linkBricksetAccountErrorMessage = nil
        defer { isLinkingBricksetAccount = false }

        do {
            let userHash = try await bricksetRepository.authenticate(
                apiKey: bricksetApiKey, username: bricksetUsername, password: bricksetPassword
            )
            KeychainService.shared.save(key: .bricksetUserHash, value: userHash)
            bricksetUsername = ""
            bricksetPassword = ""
            isBricksetAccountLinked = true
            return true
        } catch let error as APIError {
            linkBricksetAccountErrorMessage = error.errorDescription
            bricksetPassword = ""
            return false
        } catch {
            linkBricksetAccountErrorMessage = String(localized: "Connexion impossible. Vérifiez votre réseau.")
            bricksetPassword = ""
            return false
        }
    }

    func unlinkBricksetAccount() {
        KeychainService.shared.delete(key: .bricksetUserHash)
        isBricksetAccountLinked = false
    }
}
