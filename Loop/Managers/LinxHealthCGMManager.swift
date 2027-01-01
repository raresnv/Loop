//
//  LinxHealthCGMManager.swift
//  Loop
//
//  Copyright © 2017 LoopKit Authors. All rights reserved.
//

import HealthKit
import LoopKit
import LoopKitUI
import UniformTypeIdentifiers
import UIKit

/// Loop also observes glucose from other apps independently of the CGM.
/// When LinX owns the feed, only its validated query may import those samples.
/// Preserve Loop's own writes, deletions and the standard observer's anchor.
final class LinxGlucoseImport: HealthKitSampleStoreDelegate {
    private weak var store: GlucoseStore?
    // Main-queue only. A change from another app can prompt a folder read, never a fallback.
    var directWake: (() -> Void)?
    private let activeManager = Locked<ObjectIdentifier?>(nil)

    init(store: GlucoseStore) {
        self.store = store
    }

    // latestGlucose is nil until GlucoseStore has loaded the local cache.
    // Wait on its queue without blocking the main or CGM delegate queues.
    func whenReady(_ completion: @escaping (Bool) -> Void) {
        guard let store else { completion(false); return }
        store.onReady { error in completion(error == nil) }
    }

    func select(_ manager: LinxHealthCGMManager?) {
        activeManager.value = manager.map(ObjectIdentifier.init)
    }

    func storeQueryAnchor(_ anchor: HKQueryAnchor) {
        store?.storeQueryAnchor(anchor)
    }

    func processResults(from query: HKAnchoredObjectQuery, added: [HKSample], deleted: [HKDeletedObject],
                        anchor: HKQueryAnchor, completion: @escaping (Bool) -> Void) {
        guard let store else { completion(false); return }
        let samples = activeManager.value == nil ? added : added.filter { $0.sourceRevision.source == HKSource.default() }
        if samples.count < added.count {
            DispatchQueue.main.async { [weak self] in self?.directWake?() }
        }
        store.processResults(from: query, added: samples, deleted: deleted, anchor: anchor, completion: completion)
    }

    func importValidated(_ samples: [HKQuantitySample], from query: HKAnchoredObjectQuery,
                         anchor: HKQueryAnchor, manager: LinxHealthCGMManager, completion: @escaping (Bool) -> Void) {
        guard let store, activeManager.value == ObjectIdentifier(manager) else { completion(false); return }
        // Keep HealthKit UUIDs. Converting these to fresh CGM writes would echo them into Health.
        store.processResults(from: query, added: samples, deleted: [], anchor: anchor, completion: completion)
    }
}

final class LinxHealthCGMManager: CGMManagerUI {
    static let pluginIdentifier = "LinxHealthCGMManager"
    static let localizedTitle = "LinX Direct"

    private static let onboardedKey = "onboarded"
    private static let trustedSourceNameKey = "trustedSourceName"
    private static let trustedSourceBundleIdentifierKey = "trustedSourceBundleIdentifier"
    private static let queryAnchorDataKey = "queryAnchorData"
    private static let directDatabaseFolderBookmarkKey = "directDatabaseFolderBookmark"
    private static let directDatabaseFolderNameKey = "directDatabaseFolderName"
    private static let directDatabaseSelectedStreamKey = "directDatabaseSelectedStream"
    private static let lookbackInterval: TimeInterval = 12 * 60 * 60
    private static let currentInterval: TimeInterval = 15 * 60
    private static let healthShareTypes: Set<HKSampleType> = []
    private static let healthReadTypes: Set<HKObjectType> = [HealthKitSampleStore.glucoseType]
    private static let healthKitQueryLimit = Int(lookbackInterval / 60) + 60
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    private static let simulatorStreamEnabledKey = "simulatorStreamEnabled"
    private static let simulatorLastSampleDateKey = "simulatorLastSampleDate"
    private static let simulatorMetadataKey = "com.loopkit.Loop.LinxHealthCGMManager.simulated"
    private static let simulatorMetadataVersionKey = "com.loopkit.Loop.LinxHealthCGMManager.simulated.version"
    private static let simulatorSyncIdentifierPrefix = "linx-debug-simulator"
    private static let simulatorSampleInterval: TimeInterval = 60
    private static let simulatorBackfillSampleCount = 60
    private static let simulatorCatchUpMaxSampleCount = Int(lookbackInterval / simulatorSampleInterval)
#endif

    private let healthStore = HKHealthStore()
    weak var glucoseImport: LinxGlucoseImport?
    private let delegate = WeakSynchronizedDelegate<CGMManagerDelegate>()
    private let processQueue = DispatchQueue(label: "com.loopkit.Loop.LinxHealthCGMManager")
    private var observerQuery: HKObserverQuery?
    private var fileSignals: LinxFileSignals?
    private var directSignalQuery: HKObserverQuery?

    private func stopDirectSignalQuery() {
        if let directSignalQuery { healthStore.stop(directSignalQuery) }
        directSignalQuery = nil
    }

    // Loop already registers for glucose background delivery. Use the event
    // itself, before the anchored Health read which can fail while locked.
    // No Health sample is imported through this observer.
    private func observeDirectSignalIfNeeded() {
        guard directSignalQuery == nil, HKHealthStore.isHealthDataAvailable(),
              directDatabaseFolderBookmark != nil, directDatabaseSelectedStream != nil else { return }
        let query = HKObserverQuery(sampleType: HealthKitSampleStore.glucoseType, predicate: nil) {
            [weak self] query, complete, error in
            guard let self, error == nil else { complete(); return }
            self.processQueue.async {
                guard self.directSignalQuery === query, self.fileSignals != nil else { complete(); return }
                DispatchQueue.main.async { [weak self] in
                    self?.glucoseImport?.directWake?()
                    complete()
                }
            }
        }
        directSignalQuery = query
        healthStore.execute(query)
    }

    func observeDirectFiles(_ wake: (() -> Void)?) {
        processQueue.async {
            guard let wake else {
                self.fileSignals = nil
                self.stopDirectSignalQuery()
                return
            }
            self.observeDirectSignalIfNeeded()
            if self.fileSignals == nil {
                self.fileSignals = LinxFileSignals(queue: self.processQueue) {
                    DispatchQueue.main.async { wake() }
                }
            }
        }
    }
    private var isFetching = false
    private var sourceRevision = UUID()
    private var onboarded: Bool
    private var trustedSourceName: String?
    private var trustedSourceBundleIdentifier: String?
    private var queryAnchor: HKQueryAnchor?
    private var directDatabaseFolderBookmark: Data?
    private var directDatabaseFolderName: String?
    private var directDatabaseSelectedStream: LinxDirectStreamFingerprint?

    private var latestQuantity: HKQuantity?
    private var latestDate: Date?
    private var latestTrend: GlucoseTrend?
    private var latestTrendRate: HKQuantity?
    private var latestDevice: HKDevice?
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    private var simulatorStreamEnabled: Bool
    private var simulatorLastSampleDate: Date?
    private var simulatedGlucoseTimer: DispatchSourceTimer?
#endif

    var localizedTitle: String { Self.localizedTitle }
    var debugDescription: String { "\(Self.localizedTitle)(onboarded: \(onboarded), trustedSource: \(trustedSourceDescription))" }
    var isOnboarded: Bool { onboarded }
    var rawState: RawStateValue {
        processQueue.sync { serializedState() }
    }

    private func serializedState() -> RawStateValue {
        var state: RawStateValue = [Self.onboardedKey: onboarded]

        if let trustedSourceName {
            state[Self.trustedSourceNameKey] = trustedSourceName
        }

        if let trustedSourceBundleIdentifier {
            state[Self.trustedSourceBundleIdentifierKey] = trustedSourceBundleIdentifier
        }

        if let queryAnchorData = Self.encodedQueryAnchor(queryAnchor) {
            state[Self.queryAnchorDataKey] = queryAnchorData
        }

        if let directDatabaseFolderBookmark {
            state[Self.directDatabaseFolderBookmarkKey] = directDatabaseFolderBookmark
        }

        if let directDatabaseFolderName {
            state[Self.directDatabaseFolderNameKey] = directDatabaseFolderName
        }

        if let directDatabaseSelectedStream,
           let selectedStreamData = try? JSONEncoder().encode(directDatabaseSelectedStream) {
            state[Self.directDatabaseSelectedStreamKey] = selectedStreamData
        }

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        state[Self.simulatorStreamEnabledKey] = simulatorStreamEnabled
        if let simulatorLastSampleDate {
            state[Self.simulatorLastSampleDateKey] = simulatorLastSampleDate.timeIntervalSinceReferenceDate
        }
#endif

        return state
    }
    var appURL: URL? { URL(string: "x-apple-health://") }
    let providesBLEHeartbeat = false
    let managedDataInterval: TimeInterval? = nil
    let shouldSyncToRemoteService = true

    var directDatabaseBackgroundRefreshEnabled: Bool {
        processQueue.sync { directDatabaseFolderBookmark != nil && directDatabaseSelectedStream != nil }
    }

    private var sourceTrust: LinxHealthSourceTrust {
        LinxHealthSourceTrust(
            trustedSourceName: trustedSourceName,
            trustedSourceBundleIdentifier: trustedSourceBundleIdentifier
        )
    }

    private var trustedSourceDescription: String {
        switch (trustedSourceName, trustedSourceBundleIdentifier) {
        case let (name?, bundle?):
            return "\(name) (\(bundle))"
        case let (name?, nil):
            return name
        case let (nil, bundle?):
            return bundle
        case (nil, nil):
            return "not set"
        }
    }

    var cgmManagerDelegate: CGMManagerDelegate? {
        get { delegate.delegate }
        set { delegate.delegate = newValue }
    }

    var delegateQueue: DispatchQueue! {
        get { delegate.queue }
        set { delegate.queue = newValue }
    }

    var glucoseDisplay: GlucoseDisplayable? {
        guard let latestQuantity else {
            return nil
        }

        return LinxHealthGlucoseDisplay(
            isStateValid: latestDate.map { Date().timeIntervalSince($0) <= Self.currentInterval } ?? false,
            trendType: latestTrend,
            trendRate: latestTrendRate,
            currentGlucose: latestQuantity
        )
    }

    var cgmManagerStatus: CGMManagerStatus {
        CGMManagerStatus(
            hasValidSensorSession: onboarded && (latestDate.map { Date().timeIntervalSince($0) <= Self.currentInterval } ?? false),
            lastCommunicationDate: latestDate,
            device: latestDevice ?? Self.defaultDevice
        )
    }

    static var onboardingImage: UIImage? {
        UIImage(systemName: "waveform.path.ecg")
    }

    var smallImage: UIImage? {
        UIImage(systemName: "waveform.path.ecg")
    }

    var cgmStatusHighlight: DeviceStatusHighlight? { nil }
    var cgmStatusBadge: DeviceStatusBadge? { nil }
    var cgmLifecycleProgress: DeviceLifecycleProgress? { nil }

    init() {
        self.onboarded = true
        self.trustedSourceName = nil
        self.trustedSourceBundleIdentifier = nil
        self.queryAnchor = nil
        self.directDatabaseFolderBookmark = nil
        self.directDatabaseFolderName = nil
        self.directDatabaseSelectedStream = nil
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        self.simulatorStreamEnabled = false
        self.simulatorLastSampleDate = nil
#endif
    }

    required init?(rawState: RawStateValue) {
        self.onboarded = rawState[Self.onboardedKey] as? Bool ?? true
        self.trustedSourceName = rawState[Self.trustedSourceNameKey] as? String
        self.trustedSourceBundleIdentifier = rawState[Self.trustedSourceBundleIdentifierKey] as? String
        self.queryAnchor = Self.decodedQueryAnchor(from: rawState)
        self.directDatabaseFolderBookmark = rawState[Self.directDatabaseFolderBookmarkKey] as? Data
        self.directDatabaseFolderName = rawState[Self.directDatabaseFolderNameKey] as? String
        self.directDatabaseSelectedStream = Self.decodedSelectedStream(from: rawState)
        let hasFolderState = rawState[Self.directDatabaseFolderBookmarkKey] != nil
            || rawState[Self.directDatabaseSelectedStreamKey] != nil || directDatabaseFolderName != nil
        guard !hasFolderState || directDatabaseFolderBookmark != nil else { return nil }
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        self.simulatorStreamEnabled = rawState[Self.simulatorStreamEnabledKey] as? Bool ?? false
        if let simulatorLastSampleDate = rawState[Self.simulatorLastSampleDateKey] as? TimeInterval {
            self.simulatorLastSampleDate = Date(timeIntervalSinceReferenceDate: simulatorLastSampleDate)
        } else {
            self.simulatorLastSampleDate = nil
        }
        if simulatorStreamEnabled {
            startSimulatedGlucoseTimer()
        }
#endif
    }

    deinit {
        stopDirectSignalQuery()
        if let observerQuery {
            healthStore.stop(observerQuery)
        }

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        cancelSimulatedGlucoseTimer()
#endif
    }

    static func setupViewController(
        bluetoothProvider: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool,
        prefersToSkipUserInteraction: Bool
    ) -> SetupUIResult<CGMManagerViewController, CGMManagerUI> {
        return .userInteractionRequired(LinxHealthCGMSetupViewController(cgmManager: LinxHealthCGMManager(), mode: .setup, allowDebugFeatures: allowDebugFeatures))
    }

    func settingsViewController(
        bluetoothProvider: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool
    ) -> CGMManagerViewController {
        LinxHealthCGMSetupViewController(cgmManager: self, mode: .settings, allowDebugFeatures: allowDebugFeatures)
    }

    func fetchNewDataIfNeeded(_ completion: @escaping (CGMReadingResult) -> Void) {
        fetchDirectIfNeeded(didRead: nil, completion: completion)
    }

    func fetchDirectIfNeeded(didRead: (() -> Void)?, completion: @escaping (CGMReadingResult) -> Void) {
        let fetch = { [weak self] in
            guard let self else { completion(.noData); return }
            self.delegate.notify { delegate in
                guard let delegate else { completion(.noData); return }
                let lastStored = delegate.startDateToFilterNewData(for: self)
                self.processQueue.async {
                    self.fetchSamples(after: lastStored, didRead: didRead, completion: completion)
                }
            }
        }
        processQueue.async {
            guard self.directDatabaseFolderBookmark != nil else { fetch(); return }
            let revision = self.sourceRevision
            guard let bridge = self.glucoseImport else { self.delegateQueue.async { completion(.noData) }; return }
            bridge.whenReady { ready in
                self.processQueue.async {
                    guard ready, self.onboarded, self.sourceRevision == revision, self.glucoseImport === bridge else {
                        self.delegateQueue.async { completion(.noData) }
                        return
                    }
                    fetch()
                }
            }
        }
    }

    private func fetchSamples(after lastStored: Date?, didRead: (() -> Void)?, completion: @escaping (CGMReadingResult) -> Void) {
        guard onboarded, !isFetching else {
            delegateQueue.async { completion(.noData) }
            return
        }
        isFetching = true
        let revision = sourceRevision
        let finish: (Result<[NewGlucoseSample], Error>) -> Void = { result in
            self.processQueue.async {
                self.isFetching = false
                guard revision == self.sourceRevision, self.onboarded else {
                    self.delegateQueue.async { completion(.noData) }
                    return
                }
                let reading: CGMReadingResult
                switch result {
                case .success(let samples):
                    let newSamples: [NewGlucoseSample]
                    if self.directDatabaseFolderBookmark != nil {
                        newSamples = LinxDirectDatabaseReader.pending(samples, stored: lastStored, seen: self.latestDate, date: { $0.date })
                    } else {
                        let cutoff = max(lastStored ?? .distantPast, self.latestDate ?? .distantPast)
                        newSamples = samples.filter { $0.date > cutoff }
                    }
                    if let latest = newSamples.last {
                        self.latestQuantity = latest.quantity
                        self.latestDate = latest.date
                        self.latestTrend = latest.trend
                        self.latestTrendRate = latest.trendRate
                        self.latestDevice = latest.device
                        self.notifyStatusUpdated()
                        reading = .newData(newSamples)
                    } else {
                        reading = .noData
                    }
                case .failure(let error):
                    reading = .error(error)
                }
                self.delegateQueue.async { completion(reading) }
            }
        }

        // A partially configured or inaccessible folder must not switch to Health.
        if directDatabaseFolderBookmark != nil {
            fetchDirectDatabaseSamples(didRead: didRead, completion: finish)
            return
        }
        guard HKHealthStore.isHealthDataAvailable() else {
            finish(.failure(LinxHealthCGMError.healthDataUnavailable))
            return
        }
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        if simulatorStreamEnabled {
            catchUpSimulatedLinxSamplesIfNeeded { result in
                switch result {
                case .success:
                    self.fetchHealthKitSamples(after: lastStored, completion: finish)
                case .failure(let error):
                    finish(.failure(error))
                }
            }
            return
        }
#endif
        fetchHealthKitSamples(after: lastStored, completion: finish)
    }

    func delete(completion: @escaping () -> Void) {
        processQueue.async {
            self.onboarded = false
            self.stopDirectSignalQuery()
            self.queryAnchor = nil
            if let query = self.observerQuery {
                self.healthStore.stop(query)
                self.observerQuery = nil
            }
            self.notifyDelegateOfDeletion(completion: completion)
        }
    }

    func acknowledgeAlert(alertIdentifier: Alert.AlertIdentifier, completion: @escaping (Error?) -> Void) {
        completion(nil)
    }

    func getSoundBaseURL() -> URL? { nil }
    func getSounds() -> [Alert.Sound] { [] }

    fileprivate func requestHealthKitAuthorization(completion: @escaping (Result<HKAuthorizationRequestStatus, Error>) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            completion(.failure(LinxHealthCGMError.healthDataUnavailable))
            return
        }

        healthStore.requestAuthorization(toShare: Self.healthShareTypes, read: Self.healthReadTypes) { [weak self] _, error in
            guard let self else {
                return
            }

            if let error {
                completion(.failure(error))
                return
            }

            self.startObservingIfNeeded()
            self.healthKitAuthorizationRequestStatus { status, statusError in
                if let statusError {
                    completion(.failure(statusError))
                } else {
                    completion(.success(status))
                }
            }
        }
    }

    fileprivate func refreshDiagnosticSnapshot(completion: @escaping (LinxHealthDiagnosticSnapshot) -> Void) {
        let generatedAt = Date()

        guard HKHealthStore.isHealthDataAvailable() else {
            completion(LinxHealthDiagnosticSnapshot(
                generatedAt: generatedAt,
                healthDataAvailable: false,
                healthAuthorizationRequestStatus: nil,
                rawSampleCount: 0,
                acceptedSampleCount: 0,
                rejectedSampleCount: 0,
                trustedSourceName: trustedSourceName,
                trustedSourceBundleIdentifier: trustedSourceBundleIdentifier,
                queryAnchorIsSet: queryAnchor != nil,
                latestObservedSample: nil,
                latestAcceptedSample: nil,
                latestRejectedSample: nil,
                errorDescription: nil
            ))
            return
        }

        healthKitAuthorizationRequestStatus { status, statusError in
            self.refreshDiagnosticSnapshot(
                generatedAt: generatedAt,
                healthAuthorizationRequestStatus: status,
                authorizationError: statusError,
                completion: completion
            )
        }
    }

    private func refreshDiagnosticSnapshot(
        generatedAt: Date,
        healthAuthorizationRequestStatus: HKAuthorizationRequestStatus,
        authorizationError: Error?,
        completion: @escaping (LinxHealthDiagnosticSnapshot) -> Void
    ) {
        let startDate = generatedAt.addingTimeInterval(-Self.lookbackInterval)
        let endDate = generatedAt
        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: endDate, options: [.strictEndDate])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)

        let query = HKSampleQuery(
            sampleType: HealthKitSampleStore.glucoseType,
            predicate: predicate,
            limit: 50,
            sortDescriptors: [sort]
        ) { _, samples, error in
            let diagnosticSamples = (samples as? [HKQuantitySample] ?? []).map(self.diagnosticSample)
            let acceptedSamples = diagnosticSamples.filter { $0.rejectionReason == nil }
            let rejectedSamples = diagnosticSamples.filter { $0.rejectionReason != nil }
            let errorDescription = [authorizationError, error]
                .compactMap { $0?.localizedDescription }
                .joined(separator: "\n")

            completion(LinxHealthDiagnosticSnapshot(
                generatedAt: generatedAt,
                healthDataAvailable: true,
                healthAuthorizationRequestStatus: healthAuthorizationRequestStatus,
                rawSampleCount: diagnosticSamples.count,
                acceptedSampleCount: acceptedSamples.count,
                rejectedSampleCount: rejectedSamples.count,
                trustedSourceName: self.trustedSourceName,
                trustedSourceBundleIdentifier: self.trustedSourceBundleIdentifier,
                queryAnchorIsSet: self.queryAnchor != nil,
                latestObservedSample: diagnosticSamples.first,
                latestAcceptedSample: acceptedSamples.first,
                latestRejectedSample: rejectedSamples.first,
                errorDescription: errorDescription.isEmpty ? nil : errorDescription
            ))
        }

        healthStore.execute(query)
    }

    fileprivate func trustSource(from sample: LinxHealthSampleDiagnostic) {
        processQueue.async {
            self.trustedSourceName = sample.sourceName
            self.trustedSourceBundleIdentifier = sample.sourceBundleIdentifier
            self.resetSource()
        }
    }

    private func resetSource() {
        stopDirectSignalQuery()
        fileSignals?.stop()
        sourceRevision = UUID()
        queryAnchor = nil
        latestDate = nil
        latestQuantity = nil
        latestTrend = nil
        latestTrendRate = nil
        latestDevice = nil
        notifyStatusUpdated()
    }

    fileprivate func setDirectDatabaseFolder(
        bookmark: Data,
        folderName: String,
        completion: @escaping () -> Void
    ) {
        processQueue.async {
            if let query = self.observerQuery {
                self.healthStore.stop(query)
                self.observerQuery = nil
            }
            self.directDatabaseFolderBookmark = bookmark
            self.directDatabaseFolderName = folderName
            self.directDatabaseSelectedStream = nil
            self.resetSource()
            completion()
        }
    }

    fileprivate func setSelectedDirectDatabaseStream(_ stream: LinxDirectStreamFingerprint, completion: @escaping () -> Void) {
        processQueue.async {
            self.directDatabaseSelectedStream = stream
            self.resetSource()
            completion()
        }
    }

    fileprivate func directDatabaseSetupReadiness(completion: @escaping (LinxDirectDatabaseSetupReadiness) -> Void) {
        processQueue.async {
            guard let bookmark = self.directDatabaseFolderBookmark else {
                completion(.unconfigured)
                return
            }
            guard let selectedStream = self.directDatabaseSelectedStream else {
                completion(.notReady(.requiresStreamSelection))
                return
            }

            var bookmarkIsStale = false

            do {
                let folderURL = try LinxDirectDatabaseFolderBookmark.resolve(
                    bookmark,
                    bookmarkDataIsStale: &bookmarkIsStale
                )

                guard !bookmarkIsStale else {
                    completion(.failed(LinxHealthCGMError.directDatabaseBookmarkStale.localizedDescription))
                    return
                }

                let didAccess = folderURL.startAccessingSecurityScopedResource()
                guard didAccess else {
                    completion(.failed(LinxHealthCGMError.directDatabaseAccessDenied.localizedDescription))
                    return
                }
                defer { folderURL.stopAccessingSecurityScopedResource() }

                let reader = LinxDirectDatabaseReader()
                let inspection = reader.inspect(rows: try reader.rows(inFolder: folderURL))
                let now = Date()
                let result = reader.acceptedReadings(from: inspection, selectedStream: selectedStream, now: now)
                let decision = result.decision

                switch decision {
                case .accepted:
                    guard let latest = result.readings.last, now.timeIntervalSince(latest.date) <= Self.currentInterval else {
                        completion(.failed("The selected stream has no recent readings. Check the LinX app and refresh diagnostics."))
                        return
                    }
                    completion(.ready)
                case .noData, .requiresStreamSelection, .ambiguousSource:
                    completion(.notReady(decision))
                }
            } catch {
                completion(.failed(error.localizedDescription))
            }
        }
    }

    fileprivate func refreshDirectDatabaseDiagnostics(completion: @escaping (LinxDirectDatabaseDiagnosticSnapshot) -> Void) {
        processQueue.async {
            self.refreshDirectDatabaseDiagnosticsOnProcessQueue(completion: completion)
        }
    }

    private func refreshDirectDatabaseDiagnosticsOnProcessQueue(completion: @escaping (LinxDirectDatabaseDiagnosticSnapshot) -> Void) {
        guard let bookmark = directDatabaseFolderBookmark else {
            completion(LinxDirectDatabaseDiagnosticSnapshot(
                folderName: directDatabaseFolderName,
                selectedStream: directDatabaseSelectedStream,
                streams: [],
                streamStatuses: [:],
                selectedStreamStatus: nil,
                streamSummaries: [:],
                selectedStreamSummary: nil,
                errorDescription: nil
            ))
            return
        }

        var bookmarkIsStale = false

        do {
            let folderURL = try LinxDirectDatabaseFolderBookmark.resolve(
                bookmark,
                bookmarkDataIsStale: &bookmarkIsStale
            )

            guard !bookmarkIsStale else {
                completion(LinxDirectDatabaseDiagnosticSnapshot(
                    folderName: directDatabaseFolderName,
                    selectedStream: directDatabaseSelectedStream,
                    streams: [],
                    streamStatuses: [:],
                    selectedStreamStatus: nil,
                    streamSummaries: [:],
                    selectedStreamSummary: nil,
                    errorDescription: LinxHealthCGMError.directDatabaseBookmarkStale.localizedDescription
                ))
                return
            }

            let didAccess = folderURL.startAccessingSecurityScopedResource()
            guard didAccess else {
                completion(LinxDirectDatabaseDiagnosticSnapshot(
                    folderName: directDatabaseFolderName,
                    selectedStream: directDatabaseSelectedStream,
                    streams: [],
                    streamStatuses: [:],
                    selectedStreamStatus: nil,
                    streamSummaries: [:],
                    selectedStreamSummary: nil,
                    errorDescription: LinxHealthCGMError.directDatabaseAccessDenied.localizedDescription
                ))
                return
            }
            defer { folderURL.stopAccessingSecurityScopedResource() }

            let reader = LinxDirectDatabaseReader()
            let inspection = reader.inspect(rows: try reader.rows(inFolder: folderURL))
            let now = Date()
            let streamSummaries = reader.rankedStreamSummaries(from: inspection, now: now)
            let streamStatuses = Dictionary(
                uniqueKeysWithValues: streamSummaries.map {
                    ($0.stream, $0.decision)
                }
            )
            let streamSummariesByStream = Dictionary(
                uniqueKeysWithValues: streamSummaries.map {
                    ($0.stream, $0)
                }
            )
            let selectedStreamSummary = directDatabaseSelectedStream.map {
                reader.streamSummary(from: inspection, selectedStream: $0, now: now)
            }
            let selectedStreamStatus = selectedStreamSummary?.decision
            completion(LinxDirectDatabaseDiagnosticSnapshot(
                folderName: directDatabaseFolderName ?? folderURL.lastPathComponent,
                selectedStream: directDatabaseSelectedStream,
                streams: streamSummaries.map(\.stream),
                streamStatuses: streamStatuses,
                selectedStreamStatus: selectedStreamStatus,
                streamSummaries: streamSummariesByStream,
                selectedStreamSummary: selectedStreamSummary,
                errorDescription: nil
            ))
        } catch {
            completion(LinxDirectDatabaseDiagnosticSnapshot(
                folderName: directDatabaseFolderName,
                selectedStream: directDatabaseSelectedStream,
                streams: [],
                streamStatuses: [:],
                selectedStreamStatus: nil,
                streamSummaries: [:],
                selectedStreamSummary: nil,
                errorDescription: error.localizedDescription
            ))
        }
    }

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    fileprivate var isSimulatingLinxGlucose: Bool {
        simulatorStreamEnabled
    }

    fileprivate func saveSimulatedLinxBackfill(completion: @escaping (Result<Int, Error>) -> Void) {
        requestSimulatorHealthKitAuthorization { [weak self] result in
            guard let self else {
                return
            }

            switch result {
            case .success:
                self.saveSimulatedLinxSamples(count: Self.simulatorBackfillSampleCount, endingAt: Date()) { result in
                    self.notifyDebugSimulatorStateUpdated()
                    completion(result)
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    fileprivate func startSimulatedLinxGlucose(completion: @escaping (Result<Void, Error>) -> Void) {
        requestSimulatorHealthKitAuthorization { [weak self] result in
            guard let self else {
                return
            }

            switch result {
            case .success:
                self.processQueue.async {
                    self.simulatorStreamEnabled = true
                    self.catchUpSimulatedLinxSamplesIfNeeded(minimumSampleCount: 1) { saveResult in
                        switch saveResult {
                        case .success:
                            self.startSimulatedGlucoseTimer()
                            self.notifyDebugSimulatorStateUpdated()
                            completion(.success(()))
                        case .failure(let error):
                            completion(.failure(error))
                        }
                    }
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    fileprivate func stopSimulatedLinxGlucose() {
        processQueue.async {
            self.simulatorStreamEnabled = false
            self.cancelSimulatedGlucoseTimer()
            self.notifyDebugSimulatorStateUpdated()
        }
    }

    fileprivate func deleteSimulatedLinxGlucose(completion: @escaping (Result<Int, Error>) -> Void) {
        requestSimulatorHealthKitAuthorization { [weak self] result in
            guard let self else {
                return
            }

            switch result {
            case .success:
                let metadataPredicate = HKQuery.predicateForObjects(withMetadataKey: Self.simulatorMetadataKey, allowedValues: [true])
                let datePredicate = HKQuery.predicateForSamples(
                    withStart: Date().addingTimeInterval(-7 * 24 * 60 * 60),
                    end: Date().addingTimeInterval(60),
                    options: [.strictEndDate]
                )
                let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [metadataPredicate, datePredicate])
                let query = HKSampleQuery(
                    sampleType: HealthKitSampleStore.glucoseType,
                    predicate: predicate,
                    limit: HKObjectQueryNoLimit,
                    sortDescriptors: nil
                ) { _, samples, error in
                    if let error {
                        completion(.failure(error))
                        return
                    }

                    guard let samples = samples, !samples.isEmpty else {
                        completion(.success(0))
                        return
                    }

                    self.healthStore.delete(samples) { _, deleteError in
                        if let deleteError {
                            completion(.failure(deleteError))
                        } else {
                            self.queryAnchor = nil
                            completion(.success(samples.count))
                        }
                    }
                }
                self.healthStore.execute(query)
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }
#endif

    private static func encodedQueryAnchor(_ anchor: HKQueryAnchor?) -> Data? {
        guard let anchor else {
            return nil
        }

        return try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
    }

    private static func decodedQueryAnchor(from rawState: RawStateValue) -> HKQueryAnchor? {
        guard let anchorData = rawState[Self.queryAnchorDataKey] as? Data else {
            return nil
        }

        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: anchorData)
    }

    private static func decodedSelectedStream(from rawState: RawStateValue) -> LinxDirectStreamFingerprint? {
        guard let streamData = rawState[Self.directDatabaseSelectedStreamKey] as? Data else {
            return nil
        }

        return try? JSONDecoder().decode(LinxDirectStreamFingerprint.self, from: streamData)
    }

    private func healthKitAuthorizationRequestStatus(completion: @escaping (HKAuthorizationRequestStatus, Error?) -> Void) {
        healthStore.getRequestStatusForAuthorization(toShare: Self.healthShareTypes, read: Self.healthReadTypes) { status, error in
            completion(status, error)
        }
    }

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    private func requestSimulatorHealthKitAuthorization(completion: @escaping (Result<Void, Error>) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            completion(.failure(LinxHealthCGMError.healthDataUnavailable))
            return
        }

        healthStore.requestAuthorization(toShare: [HealthKitSampleStore.glucoseType], read: Self.healthReadTypes) { [weak self] _, error in
            guard let self else {
                return
            }

            if let error {
                completion(.failure(error))
                return
            }

            guard self.healthStore.authorizationStatus(for: HealthKitSampleStore.glucoseType) == .sharingAuthorized else {
                completion(.failure(LinxHealthCGMError.healthKitWriteAuthorizationDenied))
                return
            }

            completion(.success(()))
        }
    }

    private func startSimulatedGlucoseTimer() {
        cancelSimulatedGlucoseTimer()

        let timer = DispatchSource.makeTimerSource(queue: processQueue)
        timer.schedule(deadline: .now() + Self.simulatorSampleInterval, repeating: Self.simulatorSampleInterval)
        timer.setEventHandler { [weak self] in
            self?.catchUpSimulatedLinxSamplesIfNeeded(minimumSampleCount: 1) { _ in }
        }
        simulatedGlucoseTimer = timer
        timer.resume()
    }

    private func cancelSimulatedGlucoseTimer() {
        simulatedGlucoseTimer?.cancel()
        simulatedGlucoseTimer = nil
    }

    private func catchUpSimulatedLinxSamplesIfNeeded(
        endingAt endDate: Date = Date(),
        minimumSampleCount: Int = 0,
        completion: @escaping (Result<Int, Error>) -> Void
    ) {
        guard simulatorStreamEnabled || minimumSampleCount > 0 else {
            completion(.success(0))
            return
        }

        let alignedEndDate = Self.alignedSimulatorSampleDate(for: endDate)
        let missedSampleCount: Int
        if let simulatorLastSampleDate {
            let elapsed = alignedEndDate.timeIntervalSince(simulatorLastSampleDate)
            missedSampleCount = max(0, Int(floor(elapsed / Self.simulatorSampleInterval)))
        } else {
            missedSampleCount = 1
        }

        let count = min(max(missedSampleCount, minimumSampleCount), Self.simulatorCatchUpMaxSampleCount)
        guard count > 0 else {
            completion(.success(0))
            return
        }

        saveSimulatedLinxSamples(count: count, endingAt: alignedEndDate) { result in
            self.notifyDebugSimulatorStateUpdated()
            completion(result)
        }
    }

    private func saveSimulatedLinxSamples(count: Int, endingAt endDate: Date, completion: @escaping (Result<Int, Error>) -> Void) {
        let samples = Self.simulatedLinxSamples(count: count, endingAt: endDate)

        healthStore.save(samples) { [weak self] _, error in
            guard let self else {
                return
            }

            if let error {
                completion(.failure(error))
                return
            }

            self.queryAnchor = nil
            self.simulatorLastSampleDate = samples.last?.endDate
            completion(.success(samples.count))
        }
    }

    private static func simulatedLinxSamples(count: Int, endingAt endDate: Date) -> [HKQuantitySample] {
        (0..<count).map { index in
            let sampleDate = endDate.addingTimeInterval(-Self.simulatorSampleInterval * Double(count - index - 1))
            let value = simulatedGlucoseValue(at: sampleDate)
            let quantity = HKQuantity(unit: .milligramsPerDeciliter, doubleValue: value)
            let roundedTime = Int(sampleDate.timeIntervalSince1970 / Self.simulatorSampleInterval)
            let metadata: [String: Any] = [
                Self.simulatorMetadataKey: true,
                Self.simulatorMetadataVersionKey: 1,
                HKMetadataKeySyncIdentifier: "\(Self.simulatorSyncIdentifierPrefix)-\(roundedTime)",
                HKMetadataKeySyncVersion: 1
            ]

            return HKQuantitySample(
                type: HealthKitSampleStore.glucoseType,
                quantity: quantity,
                start: sampleDate,
                end: sampleDate,
                device: Self.simulatedDevice,
                metadata: metadata
            )
        }
    }

    private static func alignedSimulatorSampleDate(for date: Date) -> Date {
        let roundedTime = floor(date.timeIntervalSince1970 / simulatorSampleInterval) * simulatorSampleInterval
        return Date(timeIntervalSince1970: roundedTime)
    }

    private static func simulatedGlucoseValue(at date: Date) -> Double {
        let minuteOfDay = Calendar.current.component(.hour, from: date) * 60 + Calendar.current.component(.minute, from: date)
        let absoluteMinute = Int(date.timeIntervalSince1970 / 60)
        let dayCycle = Double(minuteOfDay) / (24 * 60) * 2 * Double.pi

        let circadianBaseline = 104 + sin(dayCycle - Double.pi / 2) * 6
        let dawnRise = gaussian(minutes: Double(minuteOfDay), center: 7 * 60, width: 90, amplitude: 16)
        let breakfast = mealResponse(minutes: Double(minuteOfDay), start: 8 * 60, amplitude: 34)
        let lunch = mealResponse(minutes: Double(minuteOfDay), start: 13 * 60, amplitude: 28)
        let dinner = mealResponse(minutes: Double(minuteOfDay), start: 19 * 60, amplitude: 40)
        let activityDip = gaussian(minutes: Double(minuteOfDay), center: 17 * 60 + 30, width: 55, amplitude: -14)
        let sensorSmoothing = sin(Double(absoluteMinute) / 17 * 2 * Double.pi) * 1.4
        let sensorNoise = deterministicNoise(forMinute: absoluteMinute) * 0.9

        let value = circadianBaseline + dawnRise + breakfast + lunch + dinner + activityDip + sensorSmoothing + sensorNoise
        return min(max(value.rounded(), 65), 230)
    }

    private static func mealResponse(minutes: Double, start: Double, amplitude: Double) -> Double {
        let elapsed = minutes - start
        guard elapsed >= 0, elapsed <= 4 * 60 else {
            return 0
        }

        let rise = 1 - exp(-elapsed / 35)
        let decay = exp(-max(0, elapsed - 70) / 95)
        return amplitude * rise * decay
    }

    private static func gaussian(minutes: Double, center: Double, width: Double, amplitude: Double) -> Double {
        let normalized = (minutes - center) / width
        return amplitude * exp(-0.5 * normalized * normalized)
    }

    private static func deterministicNoise(forMinute minute: Int) -> Double {
        let value = sin(Double(minute) * 12.9898) * 43758.5453
        return (value - floor(value)) * 2 - 1
    }

    private func notifyDebugSimulatorStateUpdated() {
        delegate.notify { delegate in
            delegate?.cgmManagerDidUpdateState(self)
        }
    }

#endif

    private static func isDebugSimulatedSample(_ sample: HKQuantitySample) -> Bool {
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        return sample.metadata?[Self.simulatorMetadataKey] as? Bool == true
#else
        return false
#endif
    }

    // Wait until Loop attaches its delegate and queue before consuming any samples.
    func startObservingIfNeeded() {
        processQueue.async {
            guard self.cgmManagerDelegate != nil, self.directDatabaseFolderBookmark == nil else { return }
            self.startHealthKitObserver()
        }
    }

    private func startHealthKitObserver() {
        guard HKHealthStore.isHealthDataAvailable() else {
            return
        }

        if let observerQuery {
            healthStore.stop(observerQuery)
            self.observerQuery = nil
        }

        let glucoseType = HealthKitSampleStore.glucoseType
        let query = HKObserverQuery(sampleType: glucoseType, predicate: nil) { [weak self] _, completionHandler, error in
            guard let self else {
                completionHandler()
                return
            }

            if error != nil || self.cgmManagerDelegate == nil || self.directDatabaseFolderBookmark != nil {
                completionHandler()
                return
            }

            self.fetchNewDataIfNeeded { result in
                if case .newData = result {
                    self.delegate.notify { delegate in
                        delegate?.cgmManager(self, hasNew: result)
                    }
                }
                completionHandler()
            }
        }

        observerQuery = query
        healthStore.execute(query)
        healthStore.enableBackgroundDelivery(for: glucoseType, frequency: .immediate) { _, _ in }
    }

    private func fetchHealthKitSamples(after lastStored: Date?, completion: @escaping (Result<[NewGlucoseSample], Error>) -> Void) {
        let revision = sourceRevision
        let endDate = Date()
        let fallbackStartDate = Date().addingTimeInterval(-Self.lookbackInterval)
        let startDate = max(latestDate?.addingTimeInterval(0.001) ?? fallbackStartDate, fallbackStartDate)
        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: endDate, options: [.strictEndDate])

        let query = HKAnchoredObjectQuery(
            type: HealthKitSampleStore.glucoseType,
            predicate: predicate,
            anchor: queryAnchor,
            limit: Self.healthKitQueryLimit,
            resultsHandler: { query, samples, _, newAnchor, error in
            if let error {
                completion(.failure(error))
                return
            }

            guard let newAnchor else {
                completion(.failure(LinxHealthCGMError.healthKitQueryMissingResults))
                return
            }

            self.processQueue.async {
                guard self.sourceRevision == revision else {
                    completion(.success([]))
                    return
                }
                let glucoseSamples = (samples as? [HKQuantitySample] ?? [])
                    .filter { $0.endDate > (lastStored ?? .distantPast) && self.isTrustedLinxSample($0) }
                    .sorted { $0.endDate < $1.endDate }
                let sources = Set(glucoseSamples.map { $0.sourceRevision.source.bundleIdentifier })
                guard sources.count <= 1 else {
                    completion(.failure(LinxHealthCGMError.multipleHealthSources))
                    return
                }
                guard !glucoseSamples.isEmpty else {
                    self.queryAnchor = newAnchor
                    completion(.success([]))
                    return
                }
                guard let glucoseImport = self.glucoseImport else {
                    completion(.failure(LinxHealthCGMError.healthImportFailed))
                    return
                }
                glucoseImport.importValidated(glucoseSamples, from: query, anchor: newAnchor, manager: self) { success in
                    self.processQueue.async {
                        guard success, self.sourceRevision == revision else {
                            completion(.failure(LinxHealthCGMError.healthImportFailed))
                            return
                        }
                        self.queryAnchor = newAnchor
                        completion(.success(Self.newGlucoseSamples(from: glucoseSamples)))
                    }
                }
            }
        })

        healthStore.execute(query)
    }

    private func fetchDirectDatabaseSamples(didRead: (() -> Void)?, completion: @escaping (Result<[NewGlucoseSample], Error>) -> Void) {
        guard let bookmark = directDatabaseFolderBookmark, let selectedStream = directDatabaseSelectedStream else {
            completion(.failure(LinxHealthCGMError.directDatabaseStreamSelectionRequired))
            return
        }

        var bookmarkIsStale = false

        do {
            let folderURL = try LinxDirectDatabaseFolderBookmark.resolve(
                bookmark,
                bookmarkDataIsStale: &bookmarkIsStale
            )

            guard !bookmarkIsStale else {
                completion(.failure(LinxHealthCGMError.directDatabaseBookmarkStale))
                return
            }

            let didAccess = folderURL.startAccessingSecurityScopedResource()
            guard didAccess else {
                completion(.failure(LinxHealthCGMError.directDatabaseAccessDenied))
                return
            }

            defer {
                folderURL.stopAccessingSecurityScopedResource()
            }

            let reader = LinxDirectDatabaseReader()
            fileSignals?.observe(folder: folderURL, relativePath: selectedStream.databasePath)
            let rows = try reader.rows(inFolder: folderURL, selectedStream: selectedStream)
            guard !rows.isEmpty else {
                completion(.success([]))
                return
            }

            let inspection = reader.inspect(rows: rows)
            let acceptedReadings = reader.acceptedReadings(
                from: inspection,
                selectedStream: selectedStream,
                now: Date()
            )

            switch acceptedReadings.decision {
            case .accepted, .noData:
                // An isolated burst can leave no usable samples. A verified
                // stream was still checked. Retry normally at the next tick.
                if acceptedReadings.decision == .accepted || acceptedReadings.excludedTimestampCount > 0 { didRead?() }
                guard let latest = acceptedReadings.readings.last,
                      Date().timeIntervalSince(latest.date) <= Self.currentInterval else {
                    completion(.success([]))
                    return
                }
                let start = Date().addingTimeInterval(-Self.lookbackInterval)
                let recent = acceptedReadings.readings.filter { $0.date >= start }
                completion(.success(Self.newGlucoseSamples(fromDirectReadings: recent)))
            case .requiresStreamSelection:
                completion(.failure(LinxHealthCGMError.directDatabaseStreamSelectionRequired))
            case .ambiguousSource:
                completion(.failure(LinxHealthCGMError.directDatabaseAmbiguousSource))
            }
        } catch {
            completion(.failure(error))
        }
    }

    private func notifyStatusUpdated() {
        delegate.notify { delegate in
            delegate?.cgmManagerDidUpdateState(self)
            delegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
        }
    }

    private func isTrustedLinxSample(_ sample: HKQuantitySample) -> Bool {
        rejectionReason(for: sample) == nil
    }

    private func rejectionReason(for sample: HKQuantitySample) -> LinxHealthSampleRejection? {
        guard sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool != true else {
            return .userEntered
        }

        let value = sample.quantity.doubleValue(for: .milligramsPerDeciliter)

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        if Self.isDebugSimulatedSample(sample) {
            return (20...600).contains(value) ? nil : .outOfRange
        }
#endif

        guard sample.sourceRevision.source.bundleIdentifier != HKSource.default().bundleIdentifier,
              sourceMatchesTrustedSource(sample.sourceRevision.source) else {
            return .sourceMismatch(expectedSourceDescription)
        }

        return (20...600).contains(value) ? nil : .outOfRange
    }

    private func diagnosticSample(from sample: HKQuantitySample) -> LinxHealthSampleDiagnostic {
        let source = sample.sourceRevision.source

        return LinxHealthSampleDiagnostic(
            uuid: sample.uuid,
            date: sample.endDate,
            value: sample.quantity.doubleValue(for: .milligramsPerDeciliter),
            sourceName: source.name,
            sourceBundleIdentifier: source.bundleIdentifier,
            sourceVersion: sample.sourceRevision.version,
            deviceName: sample.device?.name,
            deviceManufacturer: sample.device?.manufacturer,
            deviceModel: sample.device?.model,
            isDebugSimulated: Self.isDebugSimulatedSample(sample),
            wasUserEntered: sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool == true,
            rejectionReason: rejectionReason(for: sample)
        )
    }

    private var expectedSourceDescription: String {
        sourceTrust.expectedSourceDescription
    }

    private func sourceMatchesTrustedSource(_ source: HKSource) -> Bool {
        sourceTrust.matches(sourceName: source.name, bundleIdentifier: source.bundleIdentifier)
    }

    static func alreadyImportedFromHealth(_ samples: [NewGlucoseSample]) -> Bool {
        !samples.isEmpty && samples.allSatisfy { $0.syncIdentifier.hasPrefix("linx-health-") }
    }

    private static func newGlucoseSamples(from samples: [HKQuantitySample]) -> [NewGlucoseSample] {
        samples.enumerated().map { index, sample in
            let previous = index > 0 ? samples[index - 1] : nil
            let trendRate = trendRate(for: sample, previous: previous)

            return NewGlucoseSample(
                date: sample.endDate,
                quantity: sample.quantity,
                condition: nil,
                trend: trend(for: trendRate),
                trendRate: trendRate.map { HKQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0) },
                isDisplayOnly: false,
                wasUserEntered: false,
                syncIdentifier: "linx-health-\(sample.uuid.uuidString)",
                device: sample.device ?? defaultDevice
            )
        }
    }

    private static func newGlucoseSamples(fromDirectReadings readings: [LinxDirectReading]) -> [NewGlucoseSample] {
        readings.enumerated().map { index, reading in
            let previous = index > 0 ? readings[index - 1] : nil
            let trendRate: Double?
            if let previous {
                let minutes = reading.date.timeIntervalSince(previous.date) / 60
                trendRate = minutes >= 1 ? Double(reading.mgdl - previous.mgdl) / minutes : nil
            } else {
                trendRate = nil
            }

            return NewGlucoseSample(
                date: reading.date,
                quantity: HKQuantity(unit: .milligramsPerDeciliter, doubleValue: Double(reading.mgdl)),
                condition: nil,
                trend: trend(for: trendRate),
                trendRate: trendRate.map { HKQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0) },
                isDisplayOnly: false,
                wasUserEntered: false,
                syncIdentifier: reading.syncIdentifier,
                device: directDatabaseDevice
            )
        }
    }

    private static func trendRate(for sample: HKQuantitySample, previous: HKQuantitySample?) -> Double? {
        guard let previous else {
            return nil
        }

        let minutes = sample.endDate.timeIntervalSince(previous.endDate) / 60
        guard minutes >= 1 else {
            return nil
        }

        let value = sample.quantity.doubleValue(for: .milligramsPerDeciliter)
        let previousValue = previous.quantity.doubleValue(for: .milligramsPerDeciliter)
        return (value - previousValue) / minutes
    }

    private static func trend(for rate: Double?) -> GlucoseTrend? {
        guard let rate else {
            return nil
        }

        switch rate {
        case 3...:
            return .upUpUp
        case 2..<3:
            return .upUp
        case 1..<2:
            return .up
        case -1...1:
            return .flat
        case -2..<(-1):
            return .down
        case -3..<(-2):
            return .downDown
        default:
            return .downDownDown
        }
    }

    private static let defaultDevice = HKDevice(
        name: "LinX CGM",
        manufacturer: "MicroTech Medical",
        model: "LinX CGM",
        hardwareVersion: nil,
        firmwareVersion: nil,
        softwareVersion: nil,
        localIdentifier: "linx-cgm",
        udiDeviceIdentifier: nil
    )

    private static let directDatabaseDevice = HKDevice(
        name: "LinX Direct Database",
        manufacturer: "MicroTech Medical",
        model: "LinX CGM",
        hardwareVersion: nil,
        firmwareVersion: nil,
        softwareVersion: nil,
        localIdentifier: "linx-direct-database",
        udiDeviceIdentifier: nil
    )

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    private static let simulatedDevice = HKDevice(
        name: "LinX Debug Simulator",
        manufacturer: "Loop",
        model: "LinX CGM Simulator",
        hardwareVersion: nil,
        firmwareVersion: nil,
        softwareVersion: nil,
        localIdentifier: "linx-debug-simulator",
        udiDeviceIdentifier: nil
    )
#endif
}

// MARK: - SQLite file signals
// Only watch the selected database and its WAL. O_EVTONLY does not read rows
// or hold a database transaction. Dispatch can defer delivery during suspension.
final class LinxFileSignals {
    private let queue: DispatchQueue
    private let changed: () -> Void
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var directory: DispatchSourceFileSystemObject?
    private var scopedFolder: URL?
    private var database: URL?

    init(queue: DispatchQueue, changed: @escaping () -> Void) {
        self.queue = queue
        self.changed = changed
    }

    func observe(folder: URL, relativePath: String) {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        let url = root.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.path + "/"), ["db","sqlite"].contains(url.pathExtension.lowercased()) else { return }
        if database != url {
            stop()
            #if os(iOS)
            guard folder.startAccessingSecurityScopedResource() else { return }
            scopedFolder = folder
            #endif
            database = url
        }
        if directory == nil {
            directory = watch(url.deletingLastPathComponent().path) { [weak self] events in
                guard let self else { return }
                if !events.intersection([.rename, .delete, .revoke]).isEmpty { self.stop(); return }
                if self.attachFiles() { self.changed() }
            }
        }
        _ = attachFiles()
    }

    private func attachFiles() -> Bool {
        guard let database else { return false }
        var found = false
        for path in [database.path, database.path + "-wal"] where sources[path] == nil {
            let source = watch(path) { [weak self] events in
                guard let self else { return }
                if !events.intersection([.delete, .rename, .revoke]).isEmpty {
                    self.sources.removeValue(forKey: path)?.cancel()
                    _ = self.attachFiles()
                }
                self.changed()
            }
            if let source { sources[path] = source; found = true }
        }
        return found
    }

    private func watch(_ path: String, onChange: @escaping (DispatchSource.FileSystemEvent) -> Void) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename, .revoke], queue: queue)
        source.setEventHandler { [weak source] in
            guard let source, !source.isCancelled else { return }
            onChange(source.data)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    func stop() {
        directory?.cancel()
        directory = nil
        sources.values.forEach { $0.cancel() }
        sources.removeAll()
        database = nil
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
    }
    deinit { stop() }
}

enum LinxDirectDatabaseFolderBookmark {
    static let creationOptions: URL.BookmarkCreationOptions = []
    static let resolutionOptions: URL.BookmarkResolutionOptions = [.withoutUI]

    static func bookmarkData(for folderURL: URL) throws -> Data {
        try folderURL.bookmarkData(
            options: creationOptions,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    static func resolve(_ bookmarkData: Data, bookmarkDataIsStale: inout Bool) throws -> URL {
        try URL(
            resolvingBookmarkData: bookmarkData,
            options: resolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &bookmarkDataIsStale
        )
    }
}

#if DEBUG
struct LinxDirectDatabaseConfigurationForTesting: Equatable {
    let folderBookmark: Data?
    let folderName: String?
    let selectedStream: LinxDirectStreamFingerprint?
}

extension LinxHealthCGMManager {
    var directDatabaseConfigurationForTesting: LinxDirectDatabaseConfigurationForTesting? {
        LinxDirectDatabaseConfigurationForTesting(
            folderBookmark: directDatabaseFolderBookmark,
            folderName: directDatabaseFolderName,
            selectedStream: directDatabaseSelectedStream
        )
    }

    func configureDirectDatabaseForTesting(
        folderBookmark: Data,
        folderName: String,
        selectedStream: LinxDirectStreamFingerprint
    ) {
        processQueue.sync {
            directDatabaseFolderBookmark = folderBookmark
            directDatabaseFolderName = folderName
            directDatabaseSelectedStream = selectedStream
        }
    }
}
#endif

struct LinxHealthSourceTrust {
    private static let sourceTokens = ["linx", "lin x"]

    let trustedSourceName: String?
    let trustedSourceBundleIdentifier: String?

    var expectedSourceDescription: String {
        if let trustedSourceBundleIdentifier, !trustedSourceBundleIdentifier.isEmpty {
            return trustedSourceBundleIdentifier
        }

        if let trustedSourceName, !trustedSourceName.isEmpty {
            return trustedSourceName
        }

        return "LinX-like HealthKit source"
    }

    func matches(sourceName: String, bundleIdentifier: String) -> Bool {
        if let trustedSourceBundleIdentifier, !trustedSourceBundleIdentifier.isEmpty {
            return bundleIdentifier == trustedSourceBundleIdentifier
        }

        if let trustedSourceName, !trustedSourceName.isEmpty {
            return sourceName == trustedSourceName
        }

        return Self.sourceLooksLikeLinx(sourceName: sourceName, bundleIdentifier: bundleIdentifier)
    }

    private static func sourceLooksLikeLinx(sourceName: String, bundleIdentifier: String) -> Bool {
        let name = sourceName.lowercased()
        let normalizedBundleIdentifier = bundleIdentifier.lowercased()

        return sourceTokens.contains { token in
            name.contains(token) || normalizedBundleIdentifier.contains(token.replacingOccurrences(of: " ", with: ""))
        }
    }
}

struct LinxHealthDiagnosticButtonState: Equatable {
    let canChooseDirectDatabaseFolder: Bool
    let canSelectDirectDatabaseStream: Bool
    let canRequestHealthAuthorization: Bool
    let canRefreshDiagnostics: Bool
    let canCopyDiagnostics: Bool
    let canTrustLatestHealthSource: Bool

    static func refreshed(
        hasLatestObservedHealthSample: Bool,
        directDatabaseStreamCount: Int
    ) -> LinxHealthDiagnosticButtonState {
        LinxHealthDiagnosticButtonState(
            canChooseDirectDatabaseFolder: true,
            canSelectDirectDatabaseStream: directDatabaseStreamCount > 0,
            canRequestHealthAuthorization: true,
            canRefreshDiagnostics: true,
            canCopyDiagnostics: true,
            canTrustLatestHealthSource: hasLatestObservedHealthSample
        )
    }
}

private struct LinxHealthGlucoseDisplay: GlucoseDisplayable {
    let isStateValid: Bool
    let trendType: GlucoseTrend?
    let trendRate: HKQuantity?
    let currentGlucose: HKQuantity
    let isLocal = true
    let glucoseRangeCategory: GlucoseRangeCategory? = nil
}

private struct LinxHealthDiagnosticSnapshot {
    let generatedAt: Date
    let healthDataAvailable: Bool
    let healthAuthorizationRequestStatus: HKAuthorizationRequestStatus?
    let rawSampleCount: Int
    let acceptedSampleCount: Int
    let rejectedSampleCount: Int
    let trustedSourceName: String?
    let trustedSourceBundleIdentifier: String?
    let queryAnchorIsSet: Bool
    let latestObservedSample: LinxHealthSampleDiagnostic?
    let latestAcceptedSample: LinxHealthSampleDiagnostic?
    let latestRejectedSample: LinxHealthSampleDiagnostic?
    let errorDescription: String?

    var formattedDescription: String {
        var lines = [
            "Refreshed: \(Self.formatDate(generatedAt))",
            "Health data available: \(healthDataAvailable ? "yes" : "no")",
            "Health authorization: \(healthAuthorizationDescription)",
            "Readable samples, last 12h: \(rawSampleCount)",
            "Accepted LinX samples: \(acceptedSampleCount)",
            "Ignored samples: \(rejectedSampleCount)",
            "Trusted source: \(trustedSourceDescription)",
            "HealthKit anchor: \(queryAnchorIsSet ? "set" : "not set")"
        ]

        if let errorDescription {
            lines.append("Query error: \(errorDescription)")
        }

        if rawSampleCount == 0 && errorDescription == nil {
            lines.append("No readable Blood Glucose samples found. Check Health permissions and LinX Apple Health sync.")
        }

        lines.append("")
        lines.append("Latest Health sample:")
        if let latestObservedSample {
            lines.append(contentsOf: latestObservedSample.formattedLines(includeDecision: true))
        } else {
            lines.append("none")
        }

        lines.append("")
        lines.append("Latest accepted sample:")
        if let latestAcceptedSample {
            lines.append(contentsOf: latestAcceptedSample.formattedLines(includeDecision: false))
        } else {
            lines.append("none")
        }

        if let latestRejectedSample {
            lines.append("")
            lines.append("Newest ignored sample:")
            lines.append(contentsOf: latestRejectedSample.formattedLines(includeDecision: true))
        }

        return lines.joined(separator: "\n")
    }

    private static func formatDate(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .medium)
    }

    private var healthAuthorizationDescription: String {
        guard let healthAuthorizationRequestStatus else {
            return "unavailable"
        }

        switch healthAuthorizationRequestStatus {
        case .shouldRequest:
            return "needs Blood Glucose read permission"
        case .unnecessary:
            return "permission request not needed"
        case .unknown:
            return "unknown"
        @unknown default:
            return "unknown"
        }
    }

    private var trustedSourceDescription: String {
        switch (trustedSourceName, trustedSourceBundleIdentifier) {
        case let (name?, bundle?):
            return "\(name) (\(bundle))"
        case let (name?, nil):
            return name
        case let (nil, bundle?):
            return bundle
        case (nil, nil):
            return "not set; using temporary LinX text matching"
        }
    }
}

private struct LinxDirectDatabaseDiagnosticSnapshot {
    let folderName: String?
    let selectedStream: LinxDirectStreamFingerprint?
    let streams: [LinxDirectStreamFingerprint]
    let streamStatuses: [LinxDirectStreamFingerprint: LinxDirectReadDecision]
    let selectedStreamStatus: LinxDirectReadDecision?
    let streamSummaries: [LinxDirectStreamFingerprint: LinxDirectStreamSummary]
    let selectedStreamSummary: LinxDirectStreamSummary?
    let errorDescription: String?

    var formattedDescription: String {
        var lines = [
            "Direct database folder: \(folderName ?? "not selected")",
            "Direct database streams: \(streams.count)",
            "Selected LinX stream: \(selectedStreamDescription)"
        ]

        if let errorDescription {
            lines.append("Direct database error: \(errorDescription)")
        }

        if let selectedStreamStatus, selectedStreamStatus != .accepted, selectedStreamStatus != .noData {
            lines.append("Selected stream status: \(formatLinxDirectReadDecision(selectedStreamStatus))")
        }

        if let selectedStreamWarning {
            lines.append("Selected stream warning: \(selectedStreamWarning)")
        }

        if !streams.isEmpty {
            lines.append("")
            lines.append("Available LinX streams:")
            lines.append(contentsOf: streams.map { stream in
                Self.formatStream(stream, summary: streamSummaries[stream])
            })
        }

        return lines.joined(separator: "\n")
    }

    private var recommendedStreamSummary: LinxDirectStreamSummary? {
        streams
            .compactMap { streamSummaries[$0] }
            .first { summary in
                summary.decision == .accepted && summary.latestReading != nil && Self.isCGMTable(summary.stream.tableName)
            }
    }

    private var selectedStreamWarning: String? {
        guard
            let selectedStream,
            let selectedStreamSummary,
            let selectedLatestDate = selectedStreamSummary.latestReading?.date,
            let recommendedStreamSummary,
            let recommendedLatestDate = recommendedStreamSummary.latestReading?.date,
            selectedStream != recommendedStreamSummary.stream,
            recommendedLatestDate.timeIntervalSince(selectedLatestDate) > 10 * 60
        else {
            return nil
        }

        return "newer current CGM stream available: \(Self.formatStream(recommendedStreamSummary.stream, summary: recommendedStreamSummary))"
    }

    private var selectedStreamDescription: String {
        guard let selectedStream else {
            return "not selected"
        }

        return Self.formatStream(selectedStream, summary: selectedStreamSummary)
    }

    func pickerTitle(for stream: LinxDirectStreamFingerprint) -> String {
        let title = Self.formatStream(stream, summary: streamSummaries[stream])

        if recommendedStreamSummary?.stream == stream {
            return "Recommended current CGM - \(title)"
        }

        if selectedStream == stream {
            return "Currently selected - \(title)"
        }

        return title
    }

    private static func formatStream(
        _ stream: LinxDirectStreamFingerprint,
        summary: LinxDirectStreamSummary?
    ) -> String {
        var parts = [
            stream.identityValue ?? "unknown identity",
            stream.databasePath,
            stream.tableName,
            stream.identityColumn ?? "no identity column"
        ]

        if let sensor = stream.sensorIdentifierValue {
            parts.append("sensor " + sensor)
        }
        if let summary {
            parts.append(formatSummary(summary))
        }

        return parts.joined(separator: " | ")
    }

    private static func formatSummary(_ summary: LinxDirectStreamSummary) -> String {
        let skipped = summary.excludedTimestampCount > 0
            ? " · ore excluse: \(summary.excludedTimestampCount)" : ""
        guard let latestReading = summary.latestReading else {
            return "latest: \(formatLinxDirectReadDecision(summary.decision))\(skipped)"
        }

        let readingLabel = summary.readingCount == 1 ? "reading" : "readings"
        let date = DateFormatter.localizedString(from: latestReading.date, dateStyle: .short, timeStyle: .medium)
        return "latest: \(latestReading.mgdl) mg/dL at \(date) (\(summary.readingCount) \(readingLabel))\(skipped)"
    }

    private static func isCGMTable(_ tableName: String) -> Bool {
        tableName.lowercased().contains("cgm")
    }
}

private enum LinxDirectDatabaseSetupReadiness {
    case unconfigured
    case ready
    case notReady(LinxDirectReadDecision)
    case failed(String)
}

private func formatLinxDirectReadDecision(_ decision: LinxDirectReadDecision) -> String {
    switch decision {
    case .accepted:
        return "accepted"
    case .noData:
        return "no data"
    case .requiresStreamSelection:
        return "stream selection required"
    case .ambiguousSource:
        return "ambiguous source"
    }
}

private struct LinxHealthSampleDiagnostic {
    let uuid: UUID
    let date: Date
    let value: Double
    let sourceName: String
    let sourceBundleIdentifier: String
    let sourceVersion: String?
    let deviceName: String?
    let deviceManufacturer: String?
    let deviceModel: String?
    let isDebugSimulated: Bool
    let wasUserEntered: Bool
    let rejectionReason: LinxHealthSampleRejection?

    var canTrustSource: Bool {
        !wasUserEntered && !isDebugSimulated && sourceBundleIdentifier != HKSource.default().bundleIdentifier
            && LinxHealthSourceTrust(trustedSourceName: nil, trustedSourceBundleIdentifier: nil)
                .matches(sourceName: sourceName, bundleIdentifier: sourceBundleIdentifier)
    }

    func formattedLines(includeDecision: Bool) -> [String] {
        var lines = [
            "time: \(DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .medium))",
            "value: \(String(format: "%.0f", value)) mg/dL",
            "source: \(sourceName)",
            "bundle: \(sourceBundleIdentifier)",
            "user-entered: \(wasUserEntered ? "yes" : "no")"
        ]

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        lines.append("debug simulated: \(isDebugSimulated ? "yes" : "no")")
#endif

        if let sourceVersion {
            lines.append("source version: \(sourceVersion)")
        }

        let deviceDescription = [deviceManufacturer, deviceModel, deviceName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !deviceDescription.isEmpty {
            lines.append("device: \(deviceDescription)")
        }

        if includeDecision {
            lines.append("decision: \(rejectionReason?.description ?? "accepted")")
        }

        return lines
    }
}

private enum LinxHealthSampleRejection {
    case userEntered
    case sourceMismatch(String)
    case outOfRange

    var description: String {
        switch self {
        case .userEntered:
            return "ignored - user-entered sample"
        case .sourceMismatch(let expectedSource):
            return "ignored - expected \(expectedSource)"
        case .outOfRange:
            return "ignored - value outside 20-600 mg/dL"
        }
    }
}

private enum LinxHealthCGMError: LocalizedError {
    case healthDataUnavailable
    case multipleHealthSources
    case healthImportFailed
    case healthKitQueryMissingResults
    case directDatabaseBookmarkStale
    case directDatabaseAccessDenied
    case directDatabaseStreamSelectionRequired
    case directDatabaseAmbiguousSource
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    case healthKitWriteAuthorizationDenied
#endif

    var errorDescription: String? {
        switch self {
        case .healthDataUnavailable:
            return "Health data is not available on this device."
        case .multipleHealthSources:
            return "Multiple LinX apps supplied readings. Choose the trusted Health source in LinX settings."
        case .healthImportFailed:
            return "Loop could not store the LinX readings from Apple Health."
        case .healthKitQueryMissingResults:
            return "HealthKit returned an incomplete glucose query result."
        case .directDatabaseBookmarkStale:
            return "The saved LinX folder permission expired. Re-select the LinX folder."
        case .directDatabaseAccessDenied:
            return "Loop could not access the saved LinX folder. Re-select the LinX folder."
        case .directDatabaseStreamSelectionRequired:
            return "Select your own LinX stream before using direct database readings."
        case .directDatabaseAmbiguousSource:
            return "Loop found more than one possible LinX source. Re-select your own LinX stream."
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        case .healthKitWriteAuthorizationDenied:
            return "Loop does not have permission to write debug Blood Glucose samples to Health."
#endif
        }
    }
}

private final class LinxHealthCGMSetupViewController: CGMManagerSettingsNavigationViewController {
    enum Mode {
        case setup
        case settings
    }

    private let cgmManager: LinxHealthCGMManager
    private let mode: Mode
    private var isCompletingSetup = false

    init(cgmManager: LinxHealthCGMManager, mode: Mode, allowDebugFeatures: Bool) {
        self.cgmManager = cgmManager
        self.mode = mode

        let rootViewController = LinxHealthCGMInfoViewController(cgmManager: cgmManager, mode: mode, allowDebugFeatures: allowDebugFeatures)
        super.init(rootViewController: rootViewController)
        rootViewController.onContinue = { [weak self] in
            self?.completeSetup()
        }
        rootViewController.onDelete = { [weak self] in
            self?.deleteCGM()
        }
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        switch mode {
        case .setup:
            topViewController?.navigationItem.leftBarButtonItem = UIBarButtonItem(
                barButtonSystemItem: .cancel,
                target: self,
                action: #selector(cancel)
            )
            topViewController?.navigationItem.rightBarButtonItem = UIBarButtonItem(
                title: "Use LinX",
                style: .done,
                target: self,
                action: #selector(continueSetup)
            )
        case .settings:
            topViewController?.navigationItem.rightBarButtonItem = UIBarButtonItem(
                barButtonSystemItem: .done,
                target: self,
                action: #selector(done)
            )
        }
    }

    @objc private func cancel() {
        notifyComplete()
    }

    @objc private func done() {
        notifyComplete()
    }

    @objc private func continueSetup() {
        completeSetup()
    }

    private func completeSetup() {
        guard !isCompletingSetup else {
            return
        }

        isCompletingSetup = true
        topViewController?.navigationItem.rightBarButtonItem?.isEnabled = false

        cgmManager.directDatabaseSetupReadiness { [weak self] readiness in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                switch readiness {
                case .ready:
                    self.finishSetup()
                case .unconfigured:
                    self.requestHealthKitForSetup()
                case .notReady(let decision):
                    self.cancelSetupCompletion()
                    self.presentStatusAlert(
                        title: "LinX Stream Not Ready",
                        message: "The selected stream is \(formatLinxDirectReadDecision(decision)). Refresh diagnostics, then choose your own LinX stream again."
                    )
                case .failed(let message):
                    self.cancelSetupCompletion()
                    self.presentStatusAlert(title: "LinX Folder Not Ready", message: message)
                }
            }
        }
    }

    private func cancelSetupCompletion() {
        isCompletingSetup = false
        topViewController?.navigationItem.rightBarButtonItem?.isEnabled = true
    }

    private func finishSetup() {
        isCompletingSetup = false
        topViewController?.navigationItem.rightBarButtonItem?.isEnabled = true
        cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didCreateCGMManager: cgmManager)
        cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didOnboardCGMManager: cgmManager)
        notifyComplete()
    }

    private func requestHealthKitForSetup() {
        cgmManager.requestHealthKitAuthorization { [weak self] result in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                self.isCompletingSetup = false
                self.topViewController?.navigationItem.rightBarButtonItem?.isEnabled = true

                switch result {
                case .success:
                    self.finishSetup()
                case .failure(let error):
                    self.presentHealthKitError(error)
                }
            }
        }
    }

    private func presentHealthKitError(_ error: Error) {
        let alert = UIAlertController(
            title: "Health Access Needed",
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func presentStatusAlert(title: String, message: String) {
        let alert = UIAlertController(
            title: title,
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func deleteCGM() {
        let alert = UIAlertController(
            title: "Remove LinX CGM?",
            message: "Loop will stop reading LinX glucose samples.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
            guard let self else {
                return
            }

            self.cgmManager.delete {
                DispatchQueue.main.async {
                    self.notifyComplete()
                }
            }
        })
        present(alert, animated: true)
    }
}

private final class LinxHealthCGMInfoViewController: UIViewController, UIDocumentPickerDelegate {
    var onContinue: (() -> Void)?
    var onDelete: (() -> Void)?

    private let cgmManager: LinxHealthCGMManager
    private let mode: LinxHealthCGMSetupViewController.Mode
    private let allowDebugFeatures: Bool
    private let diagnosticsLabel = UILabel()
    private let requestHealthAuthorizationButton = UIButton(type: .system)
    private let refreshDiagnosticsButton = UIButton(type: .system)
    private let copyDiagnosticsButton = UIButton(type: .system)
    private let trustLatestSourceButton = UIButton(type: .system)
    private let chooseDirectDatabaseFolderButton = UIButton(type: .system)
    private let selectDirectDatabaseStreamButton = UIButton(type: .system)
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    private let saveSimulatedBackfillButton = UIButton(type: .system)
    private let toggleSimulatedStreamButton = UIButton(type: .system)
    private let deleteSimulatedSamplesButton = UIButton(type: .system)
#endif
    private var latestDiagnosticSnapshot: LinxHealthDiagnosticSnapshot?
    private var latestDirectDatabaseSnapshot: LinxDirectDatabaseDiagnosticSnapshot?

    init(cgmManager: LinxHealthCGMManager, mode: LinxHealthCGMSetupViewController.Mode, allowDebugFeatures: Bool) {
        self.cgmManager = cgmManager
        self.mode = mode
        self.allowDebugFeatures = allowDebugFeatures
        super.init(nibName: nil, bundle: nil)
        title = LinxHealthCGMManager.localizedTitle
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refreshDiagnostics()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.spacing = 18
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = UILabel()
        titleLabel.text = "Offline LinX readings"
        titleLabel.font = .preferredFont(forTextStyle: .title2)
        titleLabel.adjustsFontForContentSizeCategory = true

        let bodyLabel = UILabel()
        bodyLabel.text = [
            "Loop can read LinX glucose from the LinX Files folder on this iPhone.",
            "Choose the LinX folder, then select your own stream before using direct database readings.",
            "To use Apple Health instead, allow Health access and continue without selecting a folder. LinX Direct does not connect to the sensor over Bluetooth."
        ].joined(separator: "\n\n")
        bodyLabel.font = .preferredFont(forTextStyle: .body)
        bodyLabel.adjustsFontForContentSizeCategory = true
        bodyLabel.numberOfLines = 0

        stackView.addArrangedSubview(titleLabel)
        stackView.addArrangedSubview(bodyLabel)

        let diagnosticsTitleLabel = UILabel()
        diagnosticsTitleLabel.text = "HealthKit diagnostics"
        diagnosticsTitleLabel.font = .preferredFont(forTextStyle: .headline)
        diagnosticsTitleLabel.adjustsFontForContentSizeCategory = true

        diagnosticsLabel.text = "Loading recent Blood Glucose samples..."
        diagnosticsLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        diagnosticsLabel.adjustsFontForContentSizeCategory = true
        diagnosticsLabel.numberOfLines = 0
        diagnosticsLabel.lineBreakMode = .byWordWrapping

        requestHealthAuthorizationButton.setTitle("Allow Health Access", for: .normal)
        requestHealthAuthorizationButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        requestHealthAuthorizationButton.addTarget(self, action: #selector(requestHealthAuthorizationTapped), for: .touchUpInside)

        refreshDiagnosticsButton.setTitle("Refresh Diagnostics", for: .normal)
        refreshDiagnosticsButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        refreshDiagnosticsButton.addTarget(self, action: #selector(refreshDiagnosticsTapped), for: .touchUpInside)

        copyDiagnosticsButton.setTitle("Copy Diagnostics", for: .normal)
        copyDiagnosticsButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        copyDiagnosticsButton.isEnabled = false
        copyDiagnosticsButton.addTarget(self, action: #selector(copyDiagnosticsTapped), for: .touchUpInside)

        trustLatestSourceButton.setTitle("Trust Latest Health Source", for: .normal)
        trustLatestSourceButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        trustLatestSourceButton.isEnabled = false
        trustLatestSourceButton.addTarget(self, action: #selector(trustLatestSourceTapped), for: .touchUpInside)

        chooseDirectDatabaseFolderButton.setTitle("Choose LinX Folder", for: .normal)
        chooseDirectDatabaseFolderButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        chooseDirectDatabaseFolderButton.addTarget(self, action: #selector(chooseDirectDatabaseFolderTapped), for: .touchUpInside)

        selectDirectDatabaseStreamButton.setTitle("Select My LinX Stream", for: .normal)
        selectDirectDatabaseStreamButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        selectDirectDatabaseStreamButton.isEnabled = false
        selectDirectDatabaseStreamButton.addTarget(self, action: #selector(selectDirectDatabaseStreamTapped), for: .touchUpInside)

        stackView.addArrangedSubview(diagnosticsTitleLabel)
        stackView.addArrangedSubview(diagnosticsLabel)
        stackView.addArrangedSubview(chooseDirectDatabaseFolderButton)
        stackView.addArrangedSubview(selectDirectDatabaseStreamButton)
        stackView.addArrangedSubview(requestHealthAuthorizationButton)
        stackView.addArrangedSubview(refreshDiagnosticsButton)
        stackView.addArrangedSubview(copyDiagnosticsButton)
        stackView.addArrangedSubview(trustLatestSourceButton)

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        if allowDebugFeatures {
            let simulatorTitleLabel = UILabel()
            simulatorTitleLabel.text = "Debug simulator"
            simulatorTitleLabel.font = .preferredFont(forTextStyle: .headline)
            simulatorTitleLabel.adjustsFontForContentSizeCategory = true

            let simulatorBodyLabel = UILabel()
            simulatorBodyLabel.text = [
                "Writes fake LinX-like Blood Glucose samples into Apple Health from this Loop build.",
                "These samples are accepted only because they carry Loop debug simulator metadata."
            ].joined(separator: "\n\n")
            simulatorBodyLabel.font = .preferredFont(forTextStyle: .footnote)
            simulatorBodyLabel.adjustsFontForContentSizeCategory = true
            simulatorBodyLabel.numberOfLines = 0

            saveSimulatedBackfillButton.setTitle("Seed 1 Hour of LinX Data", for: .normal)
            saveSimulatedBackfillButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            saveSimulatedBackfillButton.addTarget(self, action: #selector(saveSimulatedBackfillTapped), for: .touchUpInside)

            toggleSimulatedStreamButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            toggleSimulatedStreamButton.addTarget(self, action: #selector(toggleSimulatedStreamTapped), for: .touchUpInside)
            updateSimulatedStreamButtonTitle()

            deleteSimulatedSamplesButton.setTitle("Delete Simulated LinX Data", for: .normal)
            deleteSimulatedSamplesButton.setTitleColor(.systemRed, for: .normal)
            deleteSimulatedSamplesButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            deleteSimulatedSamplesButton.addTarget(self, action: #selector(deleteSimulatedSamplesTapped), for: .touchUpInside)

            stackView.addArrangedSubview(simulatorTitleLabel)
            stackView.addArrangedSubview(simulatorBodyLabel)
            stackView.addArrangedSubview(saveSimulatedBackfillButton)
            stackView.addArrangedSubview(toggleSimulatedStreamButton)
            stackView.addArrangedSubview(deleteSimulatedSamplesButton)
        }
#endif

        if mode == .setup {
            let button = UIButton(type: .system)
            button.setTitle("Use LinX", for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            button.addTarget(self, action: #selector(continueTapped), for: .touchUpInside)
            stackView.addArrangedSubview(button)
        } else {
            let deleteButton = UIButton(type: .system)
            deleteButton.setTitle("Remove CGM", for: .normal)
            deleteButton.setTitleColor(.systemRed, for: .normal)
            deleteButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            deleteButton.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
            stackView.addArrangedSubview(deleteButton)
        }

        view.addSubview(scrollView)
        scrollView.addSubview(stackView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 24),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -24),
            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 24),
            stackView.bottomAnchor.constraint(lessThanOrEqualTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            stackView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -48)
        ])
    }

    @objc private func continueTapped() {
        onContinue?()
    }

    @objc private func refreshDiagnosticsTapped() {
        refreshDiagnostics()
    }

    @objc private func requestHealthAuthorizationTapped() {
        requestHealthAuthorization()
    }

    @objc private func chooseDirectDatabaseFolderTapped() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    @objc private func selectDirectDatabaseStreamTapped() {
        let snapshot = latestDirectDatabaseSnapshot
        let streams = snapshot?.streams ?? []
        guard !streams.isEmpty else {
            presentStatusAlert(
                title: "No LinX Streams Found",
                message: "Choose the LinX folder and refresh diagnostics before selecting a stream."
            )
            return
        }

        let selectableStreams = streams.filter { snapshot?.streamStatuses[$0] == .accepted }
        guard !selectableStreams.isEmpty else {
            presentStatusAlert(
                title: "No Usable LinX Streams Found",
                message: "Refresh diagnostics after LinX writes a current reading. If the database has no person identity column, choose the stream that matches your own current LinX reading."
            )
            return
        }

        let alert = UIAlertController(
            title: "Select My LinX Stream",
            message: "Choose only your own LinX readings. For streams shown as unknown identity, match the database stream to your current LinX value before continuing.",
            preferredStyle: .actionSheet
        )

        selectableStreams.forEach { stream in
            let title = snapshot?.pickerTitle(for: stream) ?? [
                stream.identityValue ?? "unknown identity",
                stream.databasePath,
                stream.tableName
            ].joined(separator: " | ")
            alert.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                guard let self else {
                    return
                }

                self.cgmManager.setSelectedDirectDatabaseStream(stream) {
                    DispatchQueue.main.async {
                        self.refreshDiagnostics()
                    }
                }
            })
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.popoverPresentationController?.sourceView = selectDirectDatabaseStreamButton
        alert.popoverPresentationController?.sourceRect = selectDirectDatabaseStreamButton.bounds
        present(alert, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let folderURL = urls.first else {
            return
        }

        do {
            guard folderURL.startAccessingSecurityScopedResource() else {
                throw LinxHealthCGMError.directDatabaseAccessDenied
            }
            defer {
                folderURL.stopAccessingSecurityScopedResource()
            }

            let bookmark = try LinxDirectDatabaseFolderBookmark.bookmarkData(for: folderURL)
            cgmManager.setDirectDatabaseFolder(bookmark: bookmark, folderName: folderURL.lastPathComponent) { [weak self] in
                DispatchQueue.main.async {
                    self?.refreshDiagnostics()
                }
            }
        } catch {
            presentStatusAlert(title: "LinX Folder Not Saved", message: error.localizedDescription)
        }
    }

    @objc private func copyDiagnosticsTapped() {
        let diagnosticsText = [
            latestDiagnosticSnapshot?.formattedDescription,
            latestDirectDatabaseSnapshot?.formattedDescription
        ].compactMap { $0 }.joined(separator: "\n\n")

        UIPasteboard.general.string = diagnosticsText
        let alert = UIAlertController(
            title: "Diagnostics Copied",
            message: "The latest LinX diagnostics were copied to the clipboard.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    @objc private func trustLatestSourceTapped() {
        guard let latestObservedSample = latestDiagnosticSnapshot?.latestObservedSample,
              latestObservedSample.canTrustSource else {
            return
        }

        let alert = UIAlertController(
            title: "Trust this Health source?",
            message: [
                "Only continue if this latest Blood Glucose sample came from the LinX app.",
                "",
                "Source: \(latestObservedSample.sourceName)",
                "Bundle: \(latestObservedSample.sourceBundleIdentifier)"
            ].joined(separator: "\n"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Trust Source", style: .default) { [weak self] _ in
            guard let self else {
                return
            }

            self.cgmManager.trustSource(from: latestObservedSample)
            self.refreshDiagnostics()
        })
        present(alert, animated: true)
    }

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    @objc private func saveSimulatedBackfillTapped() {
        setDiagnosticButtonsEnabled(false)
        setSimulationButtonsEnabled(false)
        diagnosticsLabel.text = "Writing simulated LinX Blood Glucose samples to Health..."

        cgmManager.saveSimulatedLinxBackfill { [weak self] result in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                switch result {
                case .success(let count):
                    self.presentStatusAlert(title: "Simulated LinX Data Saved", message: "Wrote \(count) debug Blood Glucose samples to Health.")
                case .failure(let error):
                    self.presentHealthKitError(error)
                }

                self.refreshDiagnostics()
            }
        }
    }

    @objc private func toggleSimulatedStreamTapped() {
        if cgmManager.isSimulatingLinxGlucose {
            cgmManager.stopSimulatedLinxGlucose()
            updateSimulatedStreamButtonTitle()
            return
        }

        setDiagnosticButtonsEnabled(false)
        setSimulationButtonsEnabled(false)
        diagnosticsLabel.text = "Starting simulated LinX stream..."

        cgmManager.startSimulatedLinxGlucose { [weak self] result in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                switch result {
                case .success:
                    self.presentStatusAlert(title: "LinX Simulator Started", message: "Loop will write a simulated Blood Glucose sample every minute while this app process remains running.")
                case .failure(let error):
                    self.presentHealthKitError(error)
                }

                self.updateSimulatedStreamButtonTitle()
                self.refreshDiagnostics()
            }
        }
    }

    @objc private func deleteSimulatedSamplesTapped() {
        let alert = UIAlertController(
            title: "Delete Simulated LinX Data?",
            message: "This removes debug Blood Glucose samples written by this Loop simulator during the last 7 days.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            self?.deleteSimulatedSamples()
        })
        present(alert, animated: true)
    }

    private func deleteSimulatedSamples() {
        cgmManager.stopSimulatedLinxGlucose()
        setDiagnosticButtonsEnabled(false)
        setSimulationButtonsEnabled(false)
        diagnosticsLabel.text = "Deleting simulated LinX Blood Glucose samples..."

        cgmManager.deleteSimulatedLinxGlucose { [weak self] result in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                switch result {
                case .success(let count):
                    self.presentStatusAlert(title: "Simulated LinX Data Deleted", message: "Deleted \(count) debug Blood Glucose samples.")
                case .failure(let error):
                    self.presentHealthKitError(error)
                }

                self.updateSimulatedStreamButtonTitle()
                self.refreshDiagnostics()
            }
        }
    }
#endif

    @objc private func deleteTapped() {
        onDelete?()
    }

    private func requestHealthAuthorization() {
        setDiagnosticButtonsEnabled(false)
        diagnosticsLabel.text = "Requesting Blood Glucose read permission..."

        cgmManager.requestHealthKitAuthorization { [weak self] result in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                if case .failure(let error) = result {
                    self.presentHealthKitError(error)
                }

                self.refreshDiagnostics()
            }
        }
    }

    private func refreshDiagnostics() {
        setDiagnosticButtonsEnabled(false)
        diagnosticsLabel.text = "Loading recent Blood Glucose samples..."

        cgmManager.refreshDiagnosticSnapshot { [weak self] snapshot in
            guard let self else {
                return
            }

            self.cgmManager.refreshDirectDatabaseDiagnostics { directSnapshot in
                DispatchQueue.main.async {
                    self.latestDiagnosticSnapshot = snapshot
                    self.latestDirectDatabaseSnapshot = directSnapshot
                    self.diagnosticsLabel.text = [
                        directSnapshot.formattedDescription,
                        snapshot.formattedDescription
                    ].joined(separator: "\n\n")
                    self.applyDiagnosticButtonState(
                        .refreshed(
                            hasLatestObservedHealthSample: snapshot.latestObservedSample?.canTrustSource == true && directSnapshot.folderName == nil,
                            directDatabaseStreamCount: directSnapshot.streams.count
                        )
                    )
#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
                    self.setSimulationButtonsEnabled(true)
                    self.updateSimulatedStreamButtonTitle()
#endif
                }
            }
        }
    }

    private func applyDiagnosticButtonState(_ state: LinxHealthDiagnosticButtonState) {
        chooseDirectDatabaseFolderButton.isEnabled = state.canChooseDirectDatabaseFolder
        selectDirectDatabaseStreamButton.isEnabled = state.canSelectDirectDatabaseStream
        requestHealthAuthorizationButton.isEnabled = state.canRequestHealthAuthorization
        refreshDiagnosticsButton.isEnabled = state.canRefreshDiagnostics
        copyDiagnosticsButton.isEnabled = state.canCopyDiagnostics
        trustLatestSourceButton.isEnabled = state.canTrustLatestHealthSource
    }

    private func setDiagnosticButtonsEnabled(_ isEnabled: Bool) {
        requestHealthAuthorizationButton.isEnabled = isEnabled
        refreshDiagnosticsButton.isEnabled = isEnabled
        copyDiagnosticsButton.isEnabled = isEnabled && latestDiagnosticSnapshot != nil
        trustLatestSourceButton.isEnabled = isEnabled && latestDiagnosticSnapshot?.latestObservedSample != nil
        chooseDirectDatabaseFolderButton.isEnabled = isEnabled
        selectDirectDatabaseStreamButton.isEnabled = isEnabled && !(latestDirectDatabaseSnapshot?.streams.isEmpty ?? true)

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
        setSimulationButtonsEnabled(isEnabled)
#endif
    }

#if DEBUG && DEBUG_FEATURES_ENABLED && targetEnvironment(simulator)
    private func setSimulationButtonsEnabled(_ isEnabled: Bool) {
        guard allowDebugFeatures else {
            return
        }

        saveSimulatedBackfillButton.isEnabled = isEnabled
        toggleSimulatedStreamButton.isEnabled = isEnabled
        deleteSimulatedSamplesButton.isEnabled = isEnabled
    }

    private func updateSimulatedStreamButtonTitle() {
        toggleSimulatedStreamButton.setTitle(cgmManager.isSimulatingLinxGlucose ? "Stop LinX Simulator" : "Start LinX Simulator", for: .normal)
    }
#endif

    private func presentStatusAlert(title: String, message: String) {
        let alert = UIAlertController(
            title: title,
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func presentHealthKitError(_ error: Error) {
        let alert = UIAlertController(
            title: "Health Access Needed",
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}
