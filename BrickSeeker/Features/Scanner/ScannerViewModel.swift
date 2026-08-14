import Foundation
import AVFoundation
import Observation
import UIKit

/// Deliberately non-synthesized `==`: `.found` compares **only** `setNum`, ignoring the
/// `CollectionStatus` payload, so a silent live reconcile of the same set doesn't count as a
/// state change and re-present the already-open detail sheet. Consequence to keep in mind: an
/// `.onChange(of: state)` observer does NOT re-fire when only the collection status changes for
/// the same set — today that's compensated by `SetDetailView`'s own reconcile-on-appear. Don't
/// "fix" this by comparing the payload without re-testing the sheet re-presentation flow.
enum ScannerState: Equatable {
    case scanning
    case processing
    case found(LegoSet, CollectionStatus)
    case ambiguous([LegoSet])
    case notFound
    case error(String)
    case permissionDenied

    static func == (lhs: ScannerState, rhs: ScannerState) -> Bool {
        switch (lhs, rhs) {
        case (.scanning, .scanning),
             (.processing, .processing),
             (.notFound, .notFound),
             (.permissionDenied, .permissionDenied):
            return true
        case let (.found(a, _), .found(b, _)):
            return a.setNum == b.setNum
        case let (.ambiguous(a), .ambiguous(b)):
            return a.map(\.setNum) == b.map(\.setNum)
        case let (.error(a), .error(b)):
            return a == b
        default:
            return false
        }
    }
}

/// Why a set is being looked up — drives whether `recordScanEventIfNeeded` creates a
/// `ScanEvent`, independent of `playsFeedbackSounds` (which is only about haptics/sounds and is
/// forced off wholesale on `HomeView`'s shared instance, see its doc comment). Only `.listReopen`
/// (History/Collection/Wishlist/Statistics row taps, and re-viewing a batch entry) skips
/// recording — a genuine camera detection, manual entry, or photo import is "I found this set"
/// and should always get a history entry (issue #133).
enum LookupSource {
    case camera
    case manualEntry
    case photoImport
    case listReopen

    var shouldRecordScanEvent: Bool {
        switch self {
        case .camera, .manualEntry, .photoImport:
            return true
        case .listReopen:
            return false
        }
    }
}

@Observable
@MainActor
final class ScannerViewModel {
    var state: ScannerState = .scanning
    var torchOn = false
    var candidateDetected = false
    /// A crop of the reticle region captured the moment a candidate is detected — lets the
    /// overlay show "this is what got scanned" before the network result comes back. Captured
    /// once per candidate (see `scheduleResolution`), cleared on `resumeScanning` — see #32.
    var candidateThumbnail: UIImage?
    /// The on-screen reticle size, shared with `ScanOverlayView` and the Vision region of
    /// interest / thumbnail crop, so "what's aimed at" and "what's detected" always agree.
    static let reticleSize = CGSize(width: 280, height: 180)
    /// True when the current `.found` state was served from the local cache (instant display)
    /// rather than a fresh fetch — lets the presenting view know to silently reconcile it live.
    var lastFoundWasFromCache = false
    /// True when the current `.found` state came from `OfflineCatalogStore` (the bundled catalogue
    /// snapshot) because the live lookup failed for lack of network — collection status and prices
    /// are not in that snapshot, so the presenting view should flag them as needing a refresh.
    var lastFoundWasOffline = false
    /// The `ScanEvent` just recorded for the current `.found` state, when it came from a genuine
    /// new camera scan (see `recordScanEventIfNeeded`) — `SetDetailView` reads this once to prompt
    /// "quel prix as-tu vu ?" for that scan. Nil for lookups, live reconciles, and re-views of a
    /// set already captured earlier in the same batch session.
    var pendingPriceScanEvent: ScanEvent?
    /// The list the current `.found` state was opened from (#239), when there is one — read once by
    /// `LookupResultSheetsModifier` to decide whether the sheet pages between sets. Only ever
    /// non-nil for a `lookupSetNumber` call that explicitly passed one (the list/gallery screens);
    /// every other path — camera, photo import, ambiguity resolution — goes through `resolveSet`'s
    /// default `nil` and therefore clears it.
    private(set) var navigationContext: SetNavigationContext?

    /// "Mode lot": while true, a resolved candidate is added to `batchSession` instead of opening
    /// the blocking detail sheet, so the camera keeps running across several sets — see issue #13.
    var isBatchModeEnabled = false
    let batchSession = BatchScanSession()
    /// Set by `lookupSetForDetail` to bypass batch capture for one resolution — used when the
    /// user taps a row in the batch summary screen and wants the normal detail sheet, even though
    /// batch mode is still on.
    private var forceDetailNextResolution = false

    var localRepository: LocalRepository?
    /// HomeView reuses this class for its non-camera lookup flows (History tap, manual entry,
    /// photo import) via a second instance that never starts the camera. The detection sound only
    /// makes sense as live feedback while actually looking at the camera screen — Home sets this
    /// false on its instance so picking a result there doesn't unexpectedly play it. Purely a
    /// sound/haptics switch — whether a `ScanEvent` gets recorded is driven separately by
    /// `LookupSource` (see `recordScanEventIfNeeded`), since manual entry and photo import go
    /// through this same false-sound instance but must still record.
    var playsFeedbackSounds = true
    /// The source of the most recent (or in-flight) resolution — stashed here (rather than
    /// threaded through `state`) for two readers: `selectAmbiguousSet`, which needs to know, once
    /// the user later disambiguates, whether the original candidate came from the camera, manual
    /// entry, or a photo import; and the presenting view's `.onChange(of: state)`, which uses it
    /// to decide whether caching the `.found` result should also mark the set "scanned" in
    /// History (see `LocalRepository.cacheSet`'s `markAsScanned`, issue #133).
    private(set) var lastLookupSource: LookupSource = .camera

    let cameraController = CameraController()
    private let ocrScanner = OCRScanner()
    private let repository: RebrickableRepositoryProtocol

    /// When each set number was last resolved, for the 30s anti-repeat lock. Keyed per set number
    /// (not a single scalar) so identifying box A doesn't reset the clock that's protecting box B
    /// — see `scheduleResolution`.
    private var recentlyIdentifiedAt: [String: Date] = [:]
    /// One pending debounce per set number currently in frame, keyed the same way — a single
    /// shared task would mean pointing the camera at a second box within the 1.5s debounce window
    /// cancels the first box's pending resolution, which made batch mode unusable for scanning
    /// several boxes in quick succession (see issue #13 follow-up).
    private var debounceTasks: [String: Task<Void, Never>] = [:]
    private var isPaused = false

    /// Applied to `CameraController.frameInterval` in `onAppear` — the throttle itself runs on
    /// the camera's session queue so discarded frames never reach the main actor (#70).
    private let frameProcessingInterval: TimeInterval = 0.8

    init(repository: RebrickableRepositoryProtocol = RebrickableRepository()) {
        self.repository = repository
    }

    func onAppear() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if granted {
                    self.cameraController.configure()
                    self.cameraController.frameInterval = self.frameProcessingInterval
                    self.cameraController.onFrame = { [weak self] buffer in
                        Task { @MainActor in
                            self?.handleFrame(buffer)
                        }
                    }
                    self.cameraController.start()
                    // Warm up the Taptic Engine now so the first detection haptic isn't late.
                    ScanFeedback.prepare()
                } else {
                    self.state = .permissionDenied
                }
            }
        }
    }

    func onDisappear() {
        cameraController.stop()
    }

    func toggleTorch() {
        torchOn.toggle()
        cameraController.toggleTorch(on: torchOn)
    }

    func resumeScanning() {
        state = .scanning
        isPaused = false
        candidateDetected = false
        candidateThumbnail = nil
        pendingPriceScanEvent = nil
        navigationContext = nil
    }

    /// `navigationContext` (#239) is the list this lookup came from, when it came from one — pass
    /// the array the screen is *displaying* (filtered/sorted), not its raw data source. Omit it
    /// (the default) for anything that isn't a list: the detail sheet then has no previous/next.
    func lookupSetNumber(_ setNum: String, source: LookupSource, navigationContext: SetNavigationContext? = nil) {
        cancelAllDebounceTasks()
        isPaused = true
        Task {
            await resolveSet(setNum, source: source, navigationContext: navigationContext)
        }
    }

    /// Same as `lookupSetNumber`, but always opens the detail sheet even if batch mode is on —
    /// used by the batch summary screen, where tapping a row should show the usual detail view
    /// rather than re-add the set to the session. Always `.listReopen`: the set was already
    /// recorded when it first entered the batch session, so this is a re-view, not a new scan.
    func lookupSetForDetail(_ setNum: String) {
        forceDetailNextResolution = true
        lookupSetNumber(setNum, source: .listReopen)
    }

    func selectAmbiguousSet(_ legoSet: LegoSet) {
        let bypassBatch = forceDetailNextResolution
        forceDetailNextResolution = false
        let source = lastLookupSource
        state = .processing
        Task {
            presentFound(legoSet, await fetchCollectionStatus(for: legoSet.setNum), bypassBatch: bypassBatch)
            // The set number scanned off the box was ambiguous (e.g. missing its "-1" suffix) —
            // only now, once the user has picked the concrete set, do we know what to attach the
            // scan history entry to.
            recordScanEventIfNeeded(setNum: legoSet.setNum, bypassBatch: bypassBatch, source: source)
        }
    }

    /// Routes a resolved candidate either to the batch session (camera keeps running) or to the
    /// normal `.found` state (opens the blocking detail sheet), depending on `isBatchModeEnabled`.
    /// `bypassBatch` is captured once per `resolveSet`/`selectAmbiguousSet` call (not re-read from
    /// `forceDetailNextResolution` on every call) so a live reconcile after a cache-instant display
    /// doesn't flip back to batch-capture mid-flow and yank the just-opened detail sheet away.
    ///
    /// `wasFromCache`/`wasOffline` are only written to the published `lastFoundWas...` flags on the
    /// non-batch branch: while batch-capturing, several resolutions can be in flight concurrently
    /// (see `resolveSet`), and those flags are only meaningful right before a detail sheet reads
    /// them — writing them here for every batch item would let an unrelated in-flight scan's value
    /// win the race and corrupt the one sheet that's actually about to open.
    private func presentFound(
        _ legoSet: LegoSet,
        _ collectionStatus: CollectionStatus,
        bypassBatch: Bool,
        wasFromCache: Bool = false,
        wasOffline: Bool = false
    ) {
        guard isBatchModeEnabled, !bypassBatch else {
            lastFoundWasFromCache = wasFromCache
            lastFoundWasOffline = wasOffline
            state = .found(legoSet, collectionStatus)
            return
        }
        // `resolveSet` already plays the "candidate detected" sound once at the start of this
        // resolution — don't play it again here just because the set landed in the batch session.
        // Cache it exactly like a normal `.found` resolution would (via `ScannerView`'s
        // `onChange(of: state)`) — batch mode never transitions `state` to `.found`, so without
        // this call these sets would never reach `CachedSet`/History (issue #98).
        localRepository?.cacheFoundState(.found(legoSet, collectionStatus), markAsScanned: lastLookupSource.shouldRecordScanEvent)
        batchSession.add(legoSet, collectionStatus: collectionStatus)
        resumeScanning()
    }

    /// The disambiguation list is a *search result* — Rebrickable's catalog answers a bare set
    /// number with keychains, books and T-shirts alongside the actual set — so entries that aren't
    /// sets are dropped from it (#224; always for catalog artifacts, otherwise per Réglages).
    ///
    /// Two guards keep this from ever making things worse than they were:
    /// - if no candidate survives, the unfiltered list is shown instead. A number the
    ///   user deliberately pointed the camera at that only matches a cap should show that cap,
    ///   not an unexplained "Set non trouvé";
    /// - if exactly one candidate survives, it's presented as a normal result — the same thing
    ///   `RebrickableRepository.resolveSet` already does for a single search hit, just now that
    ///   filtering made it single. That branch mirrors `resolveSet`'s own `.found` handling
    ///   (collection status, scan event, success haptic) rather than routing through
    ///   `selectAmbiguousSet`, which would re-read the already-consumed `forceDetailNextResolution`
    ///   and lose this resolution's batch-bypass decision.
    private func presentAmbiguous(
        _ sets: [LegoSet],
        bypassBatch: Bool,
        source: LookupSource,
        wasFromCache: Bool
    ) async {
        let visible = sets.filter { !NonSetFilter.shared.shouldHide(themeId: $0.themeId) }
        guard visible.count == 1, let legoSet = visible.first else {
            state = .ambiguous(visible.isEmpty ? sets : visible)
            return
        }
        presentFound(
            legoSet,
            await fetchCollectionStatus(for: legoSet.setNum),
            bypassBatch: bypassBatch,
            wasFromCache: wasFromCache
        )
        if !wasFromCache {
            recordScanEventIfNeeded(setNum: legoSet.setNum, bypassBatch: bypassBatch, source: source)
            if playsFeedbackSounds { ScanFeedback.playResolutionSucceeded() }
        }
    }

    func importImage(_ cgImage: CGImage) {
        cancelAllDebounceTasks()
        isPaused = true
        state = .processing

        ocrScanner.recognizeText(in: cgImage) { [weak self] texts in
            Task { @MainActor in
                let candidates = SetNumberExtractor.extractFromOCR(texts)
                if let first = candidates.first {
                    await self?.resolveSet(first, source: .photoImport)
                } else {
                    self?.state = .notFound
                    self?.isPaused = false
                }
            }
        }
    }

    private func handleFrame(_ pixelBuffer: CVPixelBuffer) {
        guard !isPaused else { return }

        // Frames arrive already throttled to `frameProcessingInterval` — the interval test
        // lives in `CameraController.captureOutput`, on the session queue (#70).

        // Detect on a crop of just the reticle, rather than the full frame with a Vision
        // `regionOfInterest` — restricts "what's detected" to "what's aimed at", and any
        // resulting bounding box is then unambiguously relative to this same small image (see
        // `CameraController.croppedReticleImage`).
        guard let reticleImage = cameraController.croppedReticleImage(from: pixelBuffer, reticleSize: Self.reticleSize) else {
            return
        }

        ocrScanner.recognizeTextWithBoundingBoxes(in: reticleImage) { observations in
            let candidates = SetNumberExtractor.extractFromOCR(observations)
            if let first = candidates.first {
                self.scheduleResolution(for: first.setNum, reticleImage: reticleImage, detectionBox: first.boundingBox)
            }
        }
    }

    private func scheduleResolution(for setNum: String, reticleImage: CGImage, detectionBox: CGRect?) {
        if let lastDate = recentlyIdentifiedAt[setNum], Date().timeIntervalSince(lastDate) < 30 {
            return
        }

        // Capture the thumbnail once per candidate, not on every throttled frame while its
        // debounce is pending.
        if !candidateDetected {
            candidateThumbnail = cameraController.zoomedThumbnail(in: reticleImage, detectionBox: detectionBox)
        }
        candidateDetected = true
        // Freeze `handleFrame` the moment a candidate enters verification, rather than waiting
        // for `resolveSet` to flip this after the 1.5s debounce — otherwise a second candidate
        // seen during that window cancels/restarts the debounce for it, and a wall of visible
        // set numbers never lets a single one actually resolve (issue #90). Skipped in batch mode,
        // which deliberately keeps several boxes resolving concurrently (see `resolveSet`'s
        // `isBatchCapturing` and issue #13) — pausing here would serialize that back to one at a
        // time.
        if !isBatchModeEnabled {
            isPaused = true
        }
        debounceTasks[setNum]?.cancel()
        // Offline, there's no network round-trip to debounce against — resolving immediately
        // avoids flashing a misleading "Vérification..." label for 1.5s before falling back to
        // the offline catalogue/cache.
        guard NetworkMonitor.shared.isConnected else {
            debounceTasks[setNum] = nil
            Task { [weak self] in await self?.resolveSet(setNum, source: .camera) }
            return
        }
        debounceTasks[setNum] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.debounceTasks[setNum] = nil
            await self?.resolveSet(setNum, source: .camera)
        }
    }

    private func cancelAllDebounceTasks() {
        debounceTasks.values.forEach { $0.cancel() }
        debounceTasks.removeAll()
    }

    /// Lifts the 30s anti-repeat lock set at the start of `resolveSet` — only called on a
    /// terminal failure (not found / error), where there's nothing on screen worth protecting
    /// from being immediately re-triggered, unlike a successful `.found`/offline match.
    private func clearIdentificationLock(for setNum: String) {
        recentlyIdentifiedAt[setNum] = nil
    }

    @MainActor
    private func resolveSet(
        _ setNum: String,
        source: LookupSource,
        navigationContext: SetNavigationContext? = nil
    ) async {
        let bypassBatch = forceDetailNextResolution
        forceDetailNextResolution = false
        lastLookupSource = source
        // Assigned unconditionally, before anything can present a sheet: this is the one funnel
        // every resolution goes through, so defaulting the parameter to `nil` is also what clears
        // a stale context left by a previous list-originated lookup (#239).
        self.navigationContext = navigationContext
        // While batch-capturing, identification of one box must not hold up the next: don't pause
        // frame processing for it, so several boxes can resolve concurrently in the background.
        // Outside batch mode (or when explicitly opening a detail sheet) the camera still pauses
        // exactly as before, since there's only ever one in-flight resolution to wait on then.
        let isBatchCapturing = isBatchModeEnabled && !bypassBatch

        recentlyIdentifiedAt[setNum] = Date()
        if !isBatchCapturing {
            isPaused = true
        }
        candidateDetected = false
        ScanStatsStore.shared.recordScan()

        // Local to this resolution — not written to the published `lastFoundWas...` flags until
        // `presentFound` decides this is the one opening a detail sheet (see its doc comment).
        var foundWasFromCache = false
        var foundWasOffline = false

        if let cached = localRepository?.cachedSet(setNum: setNum) {
            foundWasFromCache = true
            presentFound(cached.asLegoSet(), cached.asCollectionStatus(), bypassBatch: bypassBatch, wasFromCache: true)
            recordScanEventIfNeeded(setNum: cached.setNum, bypassBatch: bypassBatch, source: source)
        } else if !isBatchCapturing {
            state = .processing
        }
        if playsFeedbackSounds {
            ScanFeedback.playCandidateDetected()
        }

        // Skip the network round-trip (and its timeout) entirely when the device is known
        // offline, or when there's no Rebrickable API key configured at all — an unauthenticated
        // request would just come back `.unauthorized` instead of the `.networkUnavailable` the
        // `catch` block below is looking for, so without this the offline catalogue would never
        // get a chance. Treating "no API key" exactly like "no network" here is what lets manual
        // entry / photo import keep working against the offline catalogue before the user has
        // linked any account (#158's onboarding offers downloading it with no account needed).
        // `.isUsable` here, not `!isKnownMissing` (#249): this decides whether an *authenticated*
        // call is worth attempting, and an unreadable Keychain can't authenticate one — so an
        // undetermined read takes the offline branch below, same as a genuinely absent key. The
        // error copy is what has to distinguish them, see `fallbackError`.
        let apiKeyState = KeychainService.shared.apiKeyState
        guard NetworkMonitor.shared.isConnected, apiKeyState.isUsable else {
            if !foundWasFromCache {
                if let offlineSet = await OfflineCatalogStore.shared.lookup(setNum: setNum) {
                    foundWasOffline = true
                    presentFound(
                        offlineSet,
                        .unknown(UserMessage.offlineStatusAndPrices),
                        bypassBatch: bypassBatch,
                        wasOffline: true
                    )
                    recordScanEventIfNeeded(setNum: offlineSet.setNum, bypassBatch: bypassBatch, source: source)
                    if playsFeedbackSounds { ScanFeedback.playResolutionSucceeded() }
                } else if !isBatchCapturing {
                    let fallbackError: String = apiKeyState.isKnownMissing
                        ? UserMessage.missingAPIKey
                        : (APIError.networkUnavailable.errorDescription ?? UserMessage.unknownError)
                    state = .error(fallbackError)
                    clearIdentificationLock(for: setNum)
                    if playsFeedbackSounds { ScanFeedback.playResolutionFailed() }
                }
                if !isBatchCapturing {
                    isPaused = false
                }
            }
            return
        }

        do {
            let resolution = try await repository.resolveSet(setNum: setNum)
            switch resolution {
            case .found(let legoSet):
                presentFound(
                    legoSet,
                    await fetchCollectionStatus(for: legoSet.setNum),
                    bypassBatch: bypassBatch,
                    wasFromCache: foundWasFromCache,
                    wasOffline: foundWasOffline
                )
                // Not for a live reconcile of an already cache-shown result — that one already
                // got its scan event recorded from the cache-hit branch above.
                if !foundWasFromCache {
                    recordScanEventIfNeeded(setNum: legoSet.setNum, bypassBatch: bypassBatch, source: source)
                }
                // No haptic when this is just the live reconcile of a cache-instant result —
                // the user already got the detection feedback for this candidate.
                if playsFeedbackSounds, !foundWasFromCache { ScanFeedback.playResolutionSucceeded() }
            case .ambiguous(let sets):
                await presentAmbiguous(
                    sets,
                    bypassBatch: bypassBatch,
                    source: source,
                    wasFromCache: foundWasFromCache
                )
            case .notFound:
                // Some cached numbers (e.g. minifigs, "fig-…") can't be re-resolved through the
                // sets endpoint at all — don't let a live reconcile failure close a detail view
                // that was already showing valid cached data; just keep it as-is.
                if !foundWasFromCache, !isBatchCapturing {
                    state = .notFound
                    isPaused = false
                    if playsFeedbackSounds { ScanFeedback.playResolutionFailed() }
                    // "Set non trouvé" isn't a reason to lock this set number out for 30s like a
                    // successful identification — the user is told to rescan right away, so let
                    // them, including rescanning the exact same box (e.g. after repositioning it).
                    clearIdentificationLock(for: setNum)
                }
            }
        } catch {
            if !foundWasFromCache {
                if case .networkUnavailable = error as? APIError,
                   let offlineSet = await OfflineCatalogStore.shared.lookup(setNum: setNum) {
                    presentFound(
                        offlineSet,
                        .unknown(UserMessage.offlineStatusAndPrices),
                        bypassBatch: bypassBatch,
                        wasOffline: true
                    )
                    recordScanEventIfNeeded(setNum: offlineSet.setNum, bypassBatch: bypassBatch, source: source)
                    if playsFeedbackSounds { ScanFeedback.playResolutionSucceeded() }
                } else if !isBatchCapturing {
                    state = .error((error as? APIError)?.errorDescription ?? UserMessage.unknownError)
                    clearIdentificationLock(for: setNum)
                    if playsFeedbackSounds { ScanFeedback.playResolutionFailed() }
                }
                if !isBatchCapturing {
                    isPaused = false
                }
            }
        }
    }

    /// Appends the scan to the per-set history (issue #46) and, when the user opted in, kicks
    /// off the one-shot location capture in the background — the scan flow never waits on GPS
    /// or geocoding; the fix is attached to the already-saved event whenever it arrives.
    ///
    /// Called once per genuinely new presentation of a resolved set (`setNum` here is always the
    /// final, concrete set number — never the raw, possibly-ambiguous OCR string). Guarded
    /// against: reopening a set from a list (`source == .listReopen` — History/Collection/
    /// Wishlist/Statistics row taps aren't "I found this set" moments, see `LookupSource`), the
    /// silent live-reconcile of an already cache-shown result (callers only invoke this on the
    /// branch that first showed the set), and re-opening a set already captured earlier in the
    /// same batch session (`bypassBatch`, set only by `lookupSetForDetail` from the batch summary
    /// — a re-view, not a new physical scan).
    private func recordScanEventIfNeeded(setNum: String, bypassBatch: Bool, source: LookupSource) {
        guard source.shouldRecordScanEvent, !bypassBatch, let localRepository else { return }
        let cached = localRepository.cachedSet(setNum: setNum)
        // The event is recorded with no price: `priceSeenEUR` means "the in-store price the user
        // actually entered", nothing more. It stays nil unless the user types a value and taps
        // "Enregistrer" in the prompt — skipping the prompt, or scanning an owned set with no
        // prompt, leaves it nil rather than silently backfilling the online market price (which is
        // a different thing, already shown on the price card and tracked in price history).
        let event = localRepository.recordScanEvent(setNum: setNum)

        // A set already in the collection isn't a deal being hunted: no "where did I see it"
        // location capture and no "what price did you see" prompt — same rationale, the geo/price
        // memory only matters while the set is still a candidate purchase (issue #46).
        guard cached?.isInCollection != true else { return }
        pendingPriceScanEvent = event

        guard ScanLocationService.shared.isEnabled else { return }
        Task { [weak self] in
            guard let fix = await ScanLocationService.shared.captureLocation() else { return }
            let placeName = await ScanLocationService.reverseGeocode(latitude: fix.latitude, longitude: fix.longitude)
            self?.localRepository?.attachLocation(
                to: event,
                latitude: fix.latitude,
                longitude: fix.longitude,
                placeName: placeName
            )
        }
    }

    private func fetchCollectionStatus(for setNum: String) async -> CollectionStatus {
        guard NetworkMonitor.shared.isConnected else {
            return .unknown(UserMessage.offlineStatus)
        }
        do {
            let userSet = try await repository.fetchUserSet(setNum: setNum)
            return userSet.map(CollectionStatus.inCollection) ?? .notInCollection
        } catch let error as APIError {
            return .unknown(error.errorDescription ?? UserMessage.unknownCollectionStatus)
        } catch {
            return .unknown(UserMessage.unknownCollectionStatus)
        }
    }
}
