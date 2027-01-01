//
//  DeviceDataManager.swift
//  Naterade
//
//  Created by Nathan Racklyeft on 8/30/15.
//  Copyright © 2015 Nathan Racklyeft. All rights reserved.
//

import BackgroundTasks
import CoreBluetooth
import ActivityKit
import HealthKit
import LoopKit
import LoopKitUI
import LoopCore
import LoopTestingKit
import class MockKit.MockPumpManager
import UserNotifications
import Combine

final class DeviceDataManager {

    private let queue = DispatchQueue(label: "com.loopkit.DeviceManagerQueue", qos: .utility)
    
    private let log = DiagnosticLog(category: "DeviceDataManager")

    let pluginManager: PluginManager
    weak var alertManager: AlertManager!
    let bluetoothProvider: BluetoothProvider
    weak var onboardingManager: OnboardingManager?

    /// Remember the launch date of the app for diagnostic reporting
    private let launchDate = Date()

    /// The last error recorded by a device manager
    /// Should be accessed only on the main queue
    private(set) var lastError: (date: Date, error: Error)?

    private var deviceLog: PersistentDeviceLog

    // MARK: - App-level responsibilities

    private var alertPresenter: AlertPresenter
    
    private var deliveryUncertaintyAlertManager: DeliveryUncertaintyAlertManager?
    
    @Published var cgmHasValidSensorSession: Bool

    private var cgmDeviceModel: String?

    @Published var pumpIsAllowingAutomation: Bool

    private let linxGlucoseImport: LinxGlucoseImport
    private var lastCGMLoopTrigger: Date = .distantPast
    // Serialized on main with CGM and pump selection.
    private var linxMockTrigger: Date = .distantPast
    private var linxMinuteWake: LinxMinuteWake?
    private var linxForegroundTimer: Timer?

    private let automaticDosingStatus: AutomaticDosingStatus

    var closedLoopDisallowedLocalizedDescription: String? {
        if !cgmHasValidSensorSession {
            return NSLocalizedString("Closed Loop requires an active CGM Sensor Session", comment: "The description text for the looping enabled switch cell when closed loop is not allowed because the sensor is inactive")
        } else if !pumpIsAllowingAutomation {
            return NSLocalizedString("Your pump is delivering a manual temporary basal rate.", comment: "The description text for the looping enabled switch cell when closed loop is not allowed because the pump is delivering a manual temp basal.")
        } else {
            return nil
        }
    }

    lazy private var cancellables = Set<AnyCancellable>()
    
    lazy var allowedInsulinTypes: [InsulinType] = {
        var allowed = InsulinType.allCases
        if !FeatureFlags.fiaspInsulinModelEnabled {
            allowed.remove(.fiasp)
        }
        if !FeatureFlags.lyumjevInsulinModelEnabled {
            allowed.remove(.lyumjev)
        }
        if !FeatureFlags.afrezzaInsulinModelEnabled {
            allowed.remove(.afrezza)
        }

        for insulinType in InsulinType.allCases {
            if !insulinType.pumpAdministerable {
                allowed.remove(insulinType)
            }
        }

        return allowed
    }()

    private var cgmStalenessMonitor: CGMStalenessMonitor

    private var displayGlucoseUnitObservers = WeakSynchronizedSet<DisplayGlucoseUnitObserver>()

    public private(set) var displayGlucosePreference: DisplayGlucosePreference
    
    var deviceWhitelist = DeviceWhitelist()

    // MARK: - CGM

    var cgmManager: CGMManager? {
        didSet {
            dispatchPrecondition(condition: .onQueue(.main))
            if let previous = oldValue as? LinxHealthCGMManager, previous !== cgmManager {
                previous.observeDirectFiles(nil)
                previous.cgmManagerDelegate = nil
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.linxRefreshIdentifier)
            }
            setupCGM()

            if cgmManager?.pluginIdentifier != oldValue?.pluginIdentifier {
                if let cgmManager = cgmManager {
                    analyticsServicesManager.cgmWasAdded(identifier: cgmManager.pluginIdentifier)
                } else {
                    analyticsServicesManager.cgmWasRemoved()
                }
            }

            NotificationCenter.default.post(name: .CGMManagerChanged, object: self, userInfo: nil)
            rawCGMManager = cgmManager?.rawValue
            UserDefaults.appGroup?.clearLegacyCGMManagerRawValue()
        }
    }

    @PersistedProperty(key: "CGMManagerState")
    var rawCGMManager: CGMManager.RawValue?

    // MARK: - Pump

    var pumpManager: PumpManagerUI? {
        didSet {
            dispatchPrecondition(condition: .onQueue(.main))

            // If the current CGMManager is a PumpManager, we clear it out.
            if cgmManager is PumpManagerUI {
                cgmManager = nil
            }

            if pumpManager?.pluginIdentifier != oldValue?.pluginIdentifier {
                if let pumpManager = pumpManager {
                    analyticsServicesManager.pumpWasAdded(identifier: pumpManager.pluginIdentifier)
                } else {
                    analyticsServicesManager.pumpWasRemoved()
                }
            }

            setupPump()

            NotificationCenter.default.post(name: .PumpManagerChanged, object: self, userInfo: nil)

            rawPumpManager = pumpManager?.rawValue
            UserDefaults.appGroup?.clearLegacyPumpManagerRawValue()
        }
    }

    @PersistedProperty(key: "PumpManagerState")
    var rawPumpManager: PumpManager.RawValue?

    
    var doseEnactor = DoseEnactor()
    
    // MARK: Stores
    let healthStore: HKHealthStore
    
    let carbStore: CarbStore
    
    let doseStore: DoseStore
    
    let glucoseStore: GlucoseStore

    let cgmEventStore: CgmEventStore

    private let cacheStore: PersistenceController

    let dosingDecisionStore: DosingDecisionStore
    
    /// All the HealthKit types to be read by stores
    private var readTypes: Set<HKSampleType> {
        var readTypes: Set<HKSampleType> = []

        if FeatureFlags.observeHealthKitCarbSamplesFromOtherApps {
            readTypes.insert(HealthKitSampleStore.carbType)
        }
        if FeatureFlags.observeHealthKitDoseSamplesFromOtherApps {
            readTypes.insert(HealthKitSampleStore.insulinQuantityType)
        }
        if FeatureFlags.observeHealthKitGlucoseSamplesFromOtherApps {
            readTypes.insert(HealthKitSampleStore.glucoseType)
        }

        readTypes.insert(HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier.sleepAnalysis)!)

        return readTypes
    }
    
    /// All the HealthKit types to be shared by stores
    private var shareTypes: Set<HKSampleType> {
        return Set([
            HealthKitSampleStore.glucoseType,
            HealthKitSampleStore.carbType,
            HealthKitSampleStore.insulinQuantityType,
        ])
    }

    var sleepDataAuthorizationRequired: Bool {
        return healthStore.authorizationStatus(for: HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier.sleepAnalysis)!) == .notDetermined
    }
    
    var sleepDataSharingDenied: Bool {
        return healthStore.authorizationStatus(for: HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier.sleepAnalysis)!) == .sharingDenied
    }

    /// True if any stores require HealthKit authorization
    var authorizationRequired: Bool {
        return healthStore.authorizationStatus(for: HealthKitSampleStore.glucoseType) == .notDetermined ||
               healthStore.authorizationStatus(for: HealthKitSampleStore.carbType) == .notDetermined ||
               healthStore.authorizationStatus(for: HealthKitSampleStore.insulinQuantityType) == .notDetermined ||
               sleepDataAuthorizationRequired
    }

    private(set) var statefulPluginManager: StatefulPluginManager!
    
    // MARK: Services

    private(set) var servicesManager: ServicesManager!

    var analyticsServicesManager: AnalyticsServicesManager

    var settingsManager: SettingsManager

    var remoteDataServicesManager: RemoteDataServicesManager { return servicesManager.remoteDataServicesManager }

    var criticalEventLogExportManager: CriticalEventLogExportManager!

    var crashRecoveryManager: CrashRecoveryManager

    private(set) var pumpManagerHUDProvider: HUDProvider?

    private var trustedTimeChecker: TrustedTimeChecker

    // MARK: - WatchKit

    private var watchManager: WatchDataManager!

    // MARK: - Status Extension

    private var statusExtensionManager: ExtensionDataManager!

    // MARK: - Initialization

    private(set) var loopManager: LoopDataManager!

    init(pluginManager: PluginManager,
         alertManager: AlertManager,
         settingsManager: SettingsManager,
         loggingServicesManager: LoggingServicesManager,
         analyticsServicesManager: AnalyticsServicesManager,
         bluetoothProvider: BluetoothProvider,
         alertPresenter: AlertPresenter,
         automaticDosingStatus: AutomaticDosingStatus,
         cacheStore: PersistenceController,
         localCacheDuration: TimeInterval,
         overrideHistory: TemporaryScheduleOverrideHistory,
         trustedTimeChecker: TrustedTimeChecker)
    {

        let fileManager = FileManager.default
        let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let deviceLogDirectory = documentsDirectory.appendingPathComponent("DeviceLog")
        if !fileManager.fileExists(atPath: deviceLogDirectory.path) {
            do {
                try fileManager.createDirectory(at: deviceLogDirectory, withIntermediateDirectories: false)
            } catch let error {
                preconditionFailure("Could not create DeviceLog directory: \(error)")
            }
        }
        deviceLog = PersistentDeviceLog(storageFile: deviceLogDirectory.appendingPathComponent("Storage.sqlite"), maxEntryAge: localCacheDuration)

        self.pluginManager = pluginManager
        self.alertManager = alertManager
        self.bluetoothProvider = bluetoothProvider
        self.alertPresenter = alertPresenter
        
        self.healthStore = HKHealthStore()
        self.cacheStore = cacheStore
        self.settingsManager = settingsManager

        let absorptionTimes = LoopCoreConstants.defaultCarbAbsorptionTimes
        let sensitivitySchedule = settingsManager.latestSettings.insulinSensitivitySchedule

        let carbHealthStore = HealthKitSampleStore(
            healthStore: healthStore,
            observeHealthKitSamplesFromOtherApps: FeatureFlags.observeHealthKitCarbSamplesFromOtherApps, // At some point we should let the user decide which apps they would like to import from.
            type: HealthKitSampleStore.carbType,
            observationStart: Date().addingTimeInterval(-absorptionTimes.slow * 2)
        )
        
        self.carbStore = CarbStore(
            healthKitSampleStore: carbHealthStore,
            cacheStore: cacheStore,
            cacheLength: localCacheDuration,
            defaultAbsorptionTimes: absorptionTimes,
            carbRatioSchedule: settingsManager.latestSettings.carbRatioSchedule,
            insulinSensitivitySchedule: sensitivitySchedule,
            overrideHistory: overrideHistory,
            carbAbsorptionModel: FeatureFlags.nonlinearCarbModelEnabled ? .nonlinear : .linear,
            provenanceIdentifier: HKSource.default().bundleIdentifier
        )

        let insulinModelProvider: InsulinModelProvider
        if FeatureFlags.adultChildInsulinModelSelectionEnabled {
            insulinModelProvider = PresetInsulinModelProvider(defaultRapidActingModel: settingsManager.latestSettings.defaultRapidActingModel?.presetForRapidActingInsulin)
        } else {
            insulinModelProvider = PresetInsulinModelProvider(defaultRapidActingModel: nil)
        }

        self.analyticsServicesManager = analyticsServicesManager

        let insulinHealthStore = HealthKitSampleStore(
            healthStore: healthStore,
            observeHealthKitSamplesFromOtherApps: FeatureFlags.observeHealthKitDoseSamplesFromOtherApps,
            type: HealthKitSampleStore.insulinQuantityType,
            observationStart: Date().addingTimeInterval(-absorptionTimes.slow * 2)
        )

        self.doseStore = DoseStore(
            healthKitSampleStore: insulinHealthStore,
            cacheStore: cacheStore,
            cacheLength: localCacheDuration,
            insulinModelProvider: insulinModelProvider,
            longestEffectDuration: ExponentialInsulinModelPreset.rapidActingAdult.effectDuration,
            basalProfile: settingsManager.latestSettings.basalRateSchedule,
            insulinSensitivitySchedule: sensitivitySchedule,
            overrideHistory: overrideHistory,
            lastPumpEventsReconciliation: nil, // PumpManager is nil at this point. Will update this via addPumpEvents below
            provenanceIdentifier: HKSource.default().bundleIdentifier
        )

        let glucoseHealthStore = HealthKitSampleStore(
            healthStore: healthStore,
            observeHealthKitSamplesFromOtherApps:  FeatureFlags.observeHealthKitGlucoseSamplesFromOtherApps,
            type: HealthKitSampleStore.glucoseType,
            observationStart: Date().addingTimeInterval(-.hours(24))
        )
        
        self.glucoseStore = GlucoseStore(
            healthKitSampleStore: glucoseHealthStore,
            cacheStore: cacheStore,
            cacheLength: localCacheDuration,
            provenanceIdentifier: HKSource.default().bundleIdentifier
        )
        
        linxGlucoseImport = LinxGlucoseImport(store: glucoseStore)
        glucoseHealthStore.delegate = linxGlucoseImport

        cgmStalenessMonitor = CGMStalenessMonitor()
        cgmStalenessMonitor.delegate = glucoseStore

        cgmEventStore = CgmEventStore(cacheStore: cacheStore, cacheLength: localCacheDuration)

        dosingDecisionStore = DosingDecisionStore(store: cacheStore, expireAfter: localCacheDuration)
        
        cgmHasValidSensorSession = false
        pumpIsAllowingAutomation = true
        self.automaticDosingStatus = automaticDosingStatus

        // HealthStorePreferredGlucoseUnitDidChange will be notified once the user completes the health access form. Set to .milligramsPerDeciliter until then
        displayGlucosePreference = DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter)

        self.trustedTimeChecker = trustedTimeChecker

        crashRecoveryManager = CrashRecoveryManager(alertIssuer: alertManager)
        alertManager.addAlertResponder(managerIdentifier: crashRecoveryManager.managerIdentifier, alertResponder: crashRecoveryManager)

        if let pumpManagerRawValue = rawPumpManager ?? UserDefaults.appGroup?.legacyPumpManagerRawValue {
            pumpManager = pumpManagerFromRawValue(pumpManagerRawValue)
            // Update lastPumpEventsReconciliation on DoseStore
            if let lastSync = pumpManager?.lastSync {
                doseStore.addPumpEvents([], lastReconciliation: lastSync) { _ in }
            }
            if let status = pumpManager?.status {
                updatePumpIsAllowingAutomation(status: status)
            }
        } else {
            pumpManager = nil
        }

        if let cgmManagerRawValue = rawCGMManager ?? UserDefaults.appGroup?.legacyCGMManagerRawValue {
            cgmManager = cgmManagerFromRawValue(cgmManagerRawValue)

            // Handle case of PumpManager providing CGM
            if cgmManager == nil && pumpManagerTypeFromRawValue(cgmManagerRawValue) != nil {
                cgmManager = pumpManager as? CGMManager
            }
        }

        //TODO The instantiation of these non-device related managers should be moved to LoopAppManager, and then LoopAppManager can wire up the connections between them.
        statusExtensionManager = ExtensionDataManager(deviceDataManager: self, automaticDosingStatus: automaticDosingStatus)

        // Create the CGM central before LoopDataManager starts its Live Activity.
        // Radio callbacks are dispatched on main after initialization returns.
        updateLinxForegroundTimer()
        loopManager = LoopDataManager(
            lastLoopCompleted: ExtensionDataManager.lastLoopCompleted,
            basalDeliveryState: pumpManager?.status.basalDeliveryState,
            settings: settingsManager.loopSettings,
            overrideHistory: overrideHistory,
            analyticsServicesManager: analyticsServicesManager,
            localCacheDuration: localCacheDuration,
            doseStore: doseStore,
            glucoseStore: glucoseStore,
            carbStore: carbStore,
            dosingDecisionStore: dosingDecisionStore,
            latestStoredSettingsProvider: settingsManager,
            pumpInsulinType: pumpManager?.status.insulinType,
            automaticDosingStatus: automaticDosingStatus,
            trustedTimeOffset: { trustedTimeChecker.detectedSystemTimeOffset }
        )
        cacheStore.delegate = loopManager
        loopManager.presetActivationObservers.append(alertManager)
        loopManager.presetActivationObservers.append(analyticsServicesManager)

        watchManager = WatchDataManager(deviceManager: self, healthStore: healthStore)

        let remoteDataServicesManager = RemoteDataServicesManager(
            alertStore: alertManager.alertStore,
            carbStore: carbStore,
            doseStore: doseStore,
            dosingDecisionStore: dosingDecisionStore,
            glucoseStore: glucoseStore,
            cgmEventStore: cgmEventStore,
            settingsStore: settingsManager.settingsStore,
            overrideHistory: overrideHistory,
            insulinDeliveryStore: doseStore.insulinDeliveryStore
        )

        settingsManager.remoteDataServicesManager = remoteDataServicesManager
        
        servicesManager = ServicesManager(
            pluginManager: pluginManager,
            alertManager: alertManager,
            analyticsServicesManager: analyticsServicesManager,
            loggingServicesManager: loggingServicesManager,
            remoteDataServicesManager: remoteDataServicesManager,
            settingsManager: settingsManager,
            servicesManagerDelegate: loopManager,
            servicesManagerDosingDelegate: self
        )
        
        statefulPluginManager = StatefulPluginManager(pluginManager: pluginManager, servicesManager: servicesManager)
        
        let criticalEventLogs: [CriticalEventLog] = [settingsManager.settingsStore, glucoseStore, carbStore, dosingDecisionStore, doseStore, deviceLog, alertManager.alertStore]
        criticalEventLogExportManager = CriticalEventLogExportManager(logs: criticalEventLogs,
                                                                      directory: FileManager.default.exportsDirectoryURL,
                                                                      historicalDuration: Bundle.main.localCacheDuration)

        loopManager.delegate = self

        alertManager.alertStore.delegate = self
        carbStore.delegate = self
        doseStore.delegate = self
        dosingDecisionStore.delegate = self
        glucoseStore.delegate = self
        cgmEventStore.delegate = self
        doseStore.insulinDeliveryStore.delegate = self
        remoteDataServicesManager.delegate = self
        
        setupPump()
        setupCGM()
                
        cgmStalenessMonitor.$cgmDataIsStale
            .combineLatest($cgmHasValidSensorSession)
            .map { $0 == false || $1 }
            .combineLatest($pumpIsAllowingAutomation)
            .map { $0 && $1 }
            .receive(on: RunLoop.main)
            .removeDuplicates()
            .assign(to: \.automaticDosingStatus.isAutomaticDosingAllowed, on: self)
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(forName: .HealthStorePreferredGlucoseUnitDidChange, object: healthStore, queue: nil) { [weak self] _ in
            guard let self else {
                return
            }

            Task { @MainActor in
                if let unit = await self.healthStore.cachedPreferredUnits(for: .bloodGlucose) {
                    self.displayGlucosePreference.unitDidChange(to: unit)
                    self.notifyObserversOfDisplayGlucoseUnitChange(to: unit)
                }
            }
        }
    }

    var availablePumpManagers: [PumpManagerDescriptor] {
        var pumpManagers = pluginManager.availablePumpManagers + availableStaticPumpManagers
        
        pumpManagers = pumpManagers.filter({ pumpManager in
            guard !deviceWhitelist.pumpDevices.isEmpty else {
                return true
            }
            
            return deviceWhitelist.pumpDevices.contains(pumpManager.identifier)
        })
        
        return pumpManagers
    }

    func setupPumpManager(withIdentifier identifier: String, initialSettings settings: PumpManagerSetupSettings, prefersToSkipUserInteraction: Bool) -> Swift.Result<SetupUIResult<PumpManagerViewController, PumpManager>, Error> {
        switch setupPumpManagerUI(withIdentifier: identifier, initialSettings: settings, prefersToSkipUserInteraction: prefersToSkipUserInteraction) {
        case .failure(let error):
            return .failure(error)
        case .success(let success):
            switch success {
            case .userInteractionRequired(let viewController):
                return .success(.userInteractionRequired(viewController))
            case .createdAndOnboarded(let pumpManagerUI):
                return .success(.createdAndOnboarded(pumpManagerUI))
            }
        }
    }

    struct UnknownPumpManagerIdentifierError: Error {}

    func setupPumpManagerUI(withIdentifier identifier: String, initialSettings settings: PumpManagerSetupSettings, prefersToSkipUserInteraction: Bool = false) -> Swift.Result<SetupUIResult<PumpManagerViewController, PumpManagerUI>, Error> {
        guard let pumpManagerUIType = pumpManagerTypeByIdentifier(identifier) else {
            return .failure(UnknownPumpManagerIdentifierError())
        }

        let result = pumpManagerUIType.setupViewController(initialSettings: settings, bluetoothProvider: bluetoothProvider, colorPalette: .default, allowDebugFeatures: FeatureFlags.allowDebugFeatures, prefersToSkipUserInteraction: prefersToSkipUserInteraction, allowedInsulinTypes: allowedInsulinTypes)
        
        if case .createdAndOnboarded(let pumpManagerUI) = result {
            pumpManagerOnboarding(didCreatePumpManager: pumpManagerUI)
            pumpManagerOnboarding(didOnboardPumpManager: pumpManagerUI)
        }

        return .success(result)
    }
    
    public func saveUpdatedBasalRateSchedule(_ basalRateSchedule: BasalRateSchedule) {
        var therapySettings = self.loopManager.therapySettings
        therapySettings.basalRateSchedule = basalRateSchedule
        self.saveCompletion(therapySettings: therapySettings)
    }

    public func pumpManagerTypeByIdentifier(_ identifier: String) -> PumpManagerUI.Type? {
        return pluginManager.getPumpManagerTypeByIdentifier(identifier) ?? staticPumpManagersByIdentifier[identifier]
    }

    private func pumpManagerTypeFromRawValue(_ rawValue: [String: Any]) -> PumpManager.Type? {
        guard let managerIdentifier = rawValue["managerIdentifier"] as? String else {
            return nil
        }

        if let pumpManager = pumpManagerTypeByIdentifier(managerIdentifier) {
            return pumpManager
        }

        /// The pumpManager was not found for managerIdentifier. If this was for an "Omnipod" (OmniKit) or
        /// "Omnipod-DASH" (OmniBLE), have the universal "Omni" pumpManager (OmnipodKit) handle instead.
        let OmniStr = "Omni"
        if managerIdentifier.hasPrefix(OmniStr) {
            return pumpManagerTypeByIdentifier(OmniStr)
        }

        return nil
    }

    func pumpManagerFromRawValue(_ rawValue: [String: Any]) -> PumpManagerUI? {
        guard let rawState = rawValue["state"] as? PumpManager.RawStateValue,
            let Manager = pumpManagerTypeFromRawValue(rawValue)
            else {
                return nil
        }

        return Manager.init(rawState: rawState) as? PumpManagerUI
    }
    
    private func checkPumpDataAndLoop() {
        guard !crashRecoveryManager.pendingCrashRecovery else {
            self.log.default("Loop paused pending crash recovery acknowledgement.")
            return
        }

        self.log.default("Asserting current pump data")
        guard let pumpManager = pumpManager else {
            // Run loop, even if pump is missing, to ensure stored dosing decision
            self.loopManager.loop()
            return
        }

        // The launch refresh and the direct reader may finish together.
        if let mock = pumpManager as? MockPumpManager,
           let linx = cgmManager as? LinxHealthCGMManager, linx.directDatabaseBackgroundRefreshEnabled {
            refreshLinxMockPump(linx, pump: mock, storedDate: nil) { _ in }
            return
        }

        pumpManager.ensureCurrentPumpData() { (lastSync) in
            self.loopManager.loop()
        }
    }

    private func processCGMReadingResult(_ manager: CGMManager, readingResult: CGMReadingResult, completion: @escaping (Date?) -> Void) {
        switch readingResult {
        case .newData(let values):
            // Use the newest sample only: never alarm on an older low from a
            // backfill when a newer reading has already recovered.
            if let latest = values.max(by: { $0.date < $1.date }),
               !latest.wasUserEntered, !latest.isDisplayOnly {
                let glucose = latest.quantity.doubleValue(for: .milligramsPerDeciliter)
                DispatchQueue.main.async {
                    UrgentLowGlucoseNotifier.shared.update(
                        milligramsPerDeciliter: glucose, date: latest.date,
                        muted: self.alertManager.alertMuter.shouldMuteAlert())
                }
            }
            if manager is LinxHealthCGMManager, LinxHealthCGMManager.alreadyImportedFromHealth(values) {
                DispatchQueue.main.async {
                    self.cgmStalenessMonitor.cgmGlucoseSamplesAvailable(values)
                }
                completion(nil)
                break
            }
            loopManager.addGlucoseSamples(values) { result in
                if case .success(let samples) = result {
                    self.analyticsServicesManager.didStoreGlucose(samples)
                }
                if !values.isEmpty {
                    DispatchQueue.main.async {
                        self.cgmStalenessMonitor.cgmGlucoseSamplesAvailable(values)
                    }
                }
                // Only newly persisted samples can trigger a direct-reader refresh.
                let stored = try? result.get()
                completion(stored?.map(\.startDate).max())
            }
        case .unreliableData:
            loopManager.receivedUnreliableCGMReading()
            completion(nil)
        case .noData:
            completion(nil)
        case .error(let error):
            self.setLastError(error: error)
            completion(nil)
        }
        updatePumpManagerBLEHeartbeatPreference()
    }

    var availableCGMManagers: [CGMManagerDescriptor] {
        var availableCGMManagers = pluginManager.availableCGMManagers + availableStaticCGMManagers
        if let pumpManagerAsCGMManager = pumpManager as? CGMManager {
            availableCGMManagers.append(CGMManagerDescriptor(identifier: pumpManagerAsCGMManager.pluginIdentifier, localizedTitle: pumpManagerAsCGMManager.localizedTitle))
        }
        
        availableCGMManagers = availableCGMManagers.filter({ cgmManager in
            guard !deviceWhitelist.cgmDevices.isEmpty else {
                return true
            }
            
            return deviceWhitelist.cgmDevices.contains(cgmManager.identifier)
        })

        return availableCGMManagers
    }

    func setupCGMManager(withIdentifier identifier: String, prefersToSkipUserInteraction: Bool = false) -> Swift.Result<SetupUIResult<CGMManagerViewController, CGMManager>, Error> {
        if let cgmManager = setupCGMManagerFromPumpManager(withIdentifier: identifier) {
            return .success(.createdAndOnboarded(cgmManager))
        }

        switch setupCGMManagerUI(withIdentifier: identifier, prefersToSkipUserInteraction: prefersToSkipUserInteraction) {
        case .failure(let error):
            return .failure(error)
        case .success(let success):
            switch success {
            case .userInteractionRequired(let viewController):
                return .success(.userInteractionRequired(viewController))
            case .createdAndOnboarded(let cgmManagerUI):
                return .success(.createdAndOnboarded(cgmManagerUI))
            }
        }
    }

    struct UnknownCGMManagerIdentifierError: Error {}

    fileprivate func setupCGMManagerUI(withIdentifier identifier: String, prefersToSkipUserInteraction: Bool) -> Swift.Result<SetupUIResult<CGMManagerViewController, CGMManagerUI>, Error> {
        guard let cgmManagerUIType = cgmManagerTypeByIdentifier(identifier) else {
            return .failure(UnknownCGMManagerIdentifierError())
        }

        let result = cgmManagerUIType.setupViewController(bluetoothProvider: bluetoothProvider, displayGlucosePreference: displayGlucosePreference, colorPalette: .default, allowDebugFeatures: FeatureFlags.allowDebugFeatures, prefersToSkipUserInteraction: prefersToSkipUserInteraction)
        if case .createdAndOnboarded(let cgmManagerUI) = result {
            cgmManagerOnboarding(didCreateCGMManager: cgmManagerUI)
            cgmManagerOnboarding(didOnboardCGMManager: cgmManagerUI)
        }

        return .success(result)
    }

    public func cgmManagerTypeByIdentifier(_ identifier: String) -> CGMManagerUI.Type? {
        return pluginManager.getCGMManagerTypeByIdentifier(identifier) ?? staticCGMManagersByIdentifier[identifier] as? CGMManagerUI.Type
    }
    
    public func setupCGMManagerFromPumpManager(withIdentifier identifier: String) -> CGMManager? {
        guard identifier == pumpManager?.pluginIdentifier, let cgmManager = pumpManager as? CGMManager else {
            return nil
        }

        // We have a pump that is a CGM!
        self.cgmManager = cgmManager
        return cgmManager
    }
    
    private func cgmManagerTypeFromRawValue(_ rawValue: [String: Any]) -> CGMManager.Type? {
        guard let managerIdentifier = rawValue["managerIdentifier"] as? String else {
            return nil
        }

        return cgmManagerTypeByIdentifier(managerIdentifier)
    }

    func cgmManagerFromRawValue(_ rawValue: [String: Any]) -> CGMManagerUI? {
        guard let rawState = rawValue["state"] as? CGMManager.RawStateValue,
            let Manager = cgmManagerTypeFromRawValue(rawValue)
            else {
                return nil
        }

        return Manager.init(rawState: rawState) as? CGMManagerUI
    }
    
    func checkDeliveryUncertaintyState() {
        if let pumpManager = pumpManager, pumpManager.status.deliveryIsUncertain {
            DispatchQueue.main.async {
                self.deliveryUncertaintyAlertManager?.showAlert()
            }
        }
    }

    func getHealthStoreAuthorization(_ completion: @escaping (HKAuthorizationRequestStatus) -> Void) {
        healthStore.getRequestStatusForAuthorization(toShare: shareTypes, read: readTypes) { (authorizationRequestStatus, _) in
            completion(authorizationRequestStatus)
        }
    }
    
    // Get HealthKit authorization for all of the stores
    func authorizeHealthStore(_ completion: @escaping (HKAuthorizationRequestStatus) -> Void) {
        // Authorize all types at once for simplicity
        healthStore.requestAuthorization(toShare: shareTypes, read: readTypes) { (success, error) in
            if success {
                // Call the individual authorization methods to trigger query creation
                self.carbStore.hkSampleStore?.authorizationIsDetermined()
                self.doseStore.hkSampleStore?.authorizationIsDetermined()
                self.glucoseStore.hkSampleStore?.authorizationIsDetermined()
            }

            self.getHealthStoreAuthorization(completion)
        }
    }
}

private extension DeviceDataManager {
    func setupCGM() {
        dispatchPrecondition(condition: .onQueue(.main))

        cgmManager?.cgmManagerDelegate = self
        cgmManager?.delegateQueue = queue
        linxGlucoseImport.select(cgmManager as? LinxHealthCGMManager)
        updateLinxForegroundTimer()
        reportPluginInitializationComplete()

        glucoseStore.managedDataInterval = cgmManager?.managedDataInterval
        glucoseStore.healthKitStorageDelay = cgmManager.map{ type(of: $0).healthKitStorageDelay } ?? 0

        updatePumpManagerBLEHeartbeatPreference()
        if let cgmManager = cgmManager {
            alertManager?.addAlertResponder(managerIdentifier: cgmManager.pluginIdentifier,
                                            alertResponder: cgmManager)
            alertManager?.addAlertSoundVendor(managerIdentifier: cgmManager.pluginIdentifier,
                                              soundVendor: cgmManager)            
            cgmHasValidSensorSession = cgmManager.cgmManagerStatus.hasValidSensorSession

            analyticsServicesManager.identifyCGMType(cgmManager.pluginIdentifier)
            cgmDeviceModel = cgmManager.cgmManagerStatus.device?.model
            analyticsServicesManager.identifyCGMModel(cgmDeviceModel)
        }

        if let cgmManagerUI = cgmManager as? CGMManagerUI {
            addDisplayGlucoseUnitObserver(cgmManagerUI)
        }
        if let linx = cgmManager as? LinxHealthCGMManager {
            linx.glucoseImport = linxGlucoseImport
            linx.startObservingIfNeeded()
            updateLinxRefreshSchedule()
            refreshLinxData()
        }
    }

    func setupPump() {
        dispatchPrecondition(condition: .onQueue(.main))

        updateLinxForegroundTimer()
        pumpManager?.pumpManagerDelegate = self
        pumpManager?.delegateQueue = queue
        reportPluginInitializationComplete()

        doseStore.device = pumpManager?.status.device
        pumpManagerHUDProvider = pumpManager?.hudProvider(bluetoothProvider: bluetoothProvider, colorPalette: .default, allowedInsulinTypes: allowedInsulinTypes)

        // Proliferate PumpModel preferences to DoseStore
        if let pumpRecordsBasalProfileStartEvents = pumpManager?.pumpRecordsBasalProfileStartEvents {
            doseStore.pumpRecordsBasalProfileStartEvents = pumpRecordsBasalProfileStartEvents
        }
        if let pumpManager = pumpManager {
            alertManager?.addAlertResponder(managerIdentifier: pumpManager.pluginIdentifier,
                                                  alertResponder: pumpManager)
            alertManager?.addAlertSoundVendor(managerIdentifier: pumpManager.pluginIdentifier,
                                                    soundVendor: pumpManager)
            
            deliveryUncertaintyAlertManager = DeliveryUncertaintyAlertManager(pumpManager: pumpManager, alertPresenter: alertPresenter)

            analyticsServicesManager.identifyPumpType(pumpManager.pluginIdentifier)
            analyticsServicesManager.identifyPumpModel(pumpManager.status.device.model)

            updatePumpManagerBLEHeartbeatPreference()
        }
    }

    func setLastError(error: Error) {
        DispatchQueue.main.async {
            self.lastError = (date: Date(), error: error)
        }
    }
}

// MARK: - Plugins
extension DeviceDataManager {
    func reportPluginInitializationComplete() {
        let allActivePlugins = self.allActivePlugins
        
        for plugin in servicesManager.activeServices {
            plugin.initializationComplete(for: allActivePlugins)
        }
        
        for plugin in statefulPluginManager.activeStatefulPlugins {
            plugin.initializationComplete(for: allActivePlugins)
        }
        
        for plugin in availableSupports {
            plugin.initializationComplete(for: allActivePlugins)
        }
        
        cgmManager?.initializationComplete(for: allActivePlugins)
        pumpManager?.initializationComplete(for: allActivePlugins)
    }
    
    var allActivePlugins: [Pluggable] {
        var allActivePlugins: [Pluggable] = servicesManager.activeServices
        
        for plugin in statefulPluginManager.activeStatefulPlugins {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == plugin.pluginIdentifier }) {
                allActivePlugins.append(plugin)
            }
        }
        
        for plugin in availableSupports {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == plugin.pluginIdentifier }) {
                allActivePlugins.append(plugin)
            }
        }
        
        if let cgmManager = cgmManager {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == cgmManager.pluginIdentifier }) {
                allActivePlugins.append(cgmManager)
            }
        }
        
        if let pumpManager = pumpManager {
            if !allActivePlugins.contains(where: { $0.pluginIdentifier == pumpManager.pluginIdentifier }) {
                allActivePlugins.append(pumpManager)
            }
        }
        
        return allActivePlugins
    }
}

// MARK: - Client API
extension DeviceDataManager {
    func enactBolus(units: Double, activationType: BolusActivationType, completion: @escaping (_ error: Error?) -> Void = { _ in }) {
        guard let pumpManager = pumpManager else {
            completion(LoopError.configurationError(.pumpManager))
            return
        }

        self.loopManager.addRequestedBolus(DoseEntry(type: .bolus, startDate: Date(), value: units, unit: .units, isMutable: true)) {
            pumpManager.enactBolus(units: units, activationType: activationType) { (error) in
                if let error = error {
                    self.log.error("%{public}@", String(describing: error))
                    switch error {
                    case .uncertainDelivery:
                        // Do not generate notification on uncertain delivery error
                        break
                    default:
                        // Do not generate notifications for automatic boluses that fail.
                        if !activationType.isAutomatic {
                            NotificationManager.sendBolusFailureNotification(for: error, units: units, at: Date(), activationType: activationType)
                        }
                    }
                    
                    self.loopManager.bolusRequestFailed(error) {
                        completion(error)
                    }
                } else {
                    self.loopManager.bolusConfirmed() {
                        completion(nil)
                    }
                }
            }
            // Trigger forecast/recommendation update for remote clients
            self.loopManager.updateRemoteRecommendation()
        }
    }
    
    func enactBolus(units: Double, activationType: BolusActivationType) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            enactBolus(units: units, activationType: activationType) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume()
            }
        }
    }

    var pumpManagerStatus: PumpManagerStatus? {
        return pumpManager?.status
    }

    var cgmManagerStatus: CGMManagerStatus? {
        return cgmManager?.cgmManagerStatus
    }

    func glucoseDisplay(for glucose: GlucoseSampleValue?) -> GlucoseDisplayable? {
        guard let glucose = glucose else {
            return cgmManager?.glucoseDisplay
        }
        
        guard FeatureFlags.cgmManagerCategorizeManualGlucoseRangeEnabled else {
            // Using Dexcom default glucose thresholds to categorize a glucose range
            let urgentLowGlucoseThreshold = HKQuantity(unit: .milligramsPerDeciliter, doubleValue: 55)
            let lowGlucoseThreshold = HKQuantity(unit: .milligramsPerDeciliter, doubleValue: 80)
            let highGlucoseThreshold = HKQuantity(unit: .milligramsPerDeciliter, doubleValue: 200)
            
            let glucoseRangeCategory: GlucoseRangeCategory
            switch glucose.quantity {
            case ...urgentLowGlucoseThreshold:
                glucoseRangeCategory = .urgentLow
            case urgentLowGlucoseThreshold..<lowGlucoseThreshold:
                glucoseRangeCategory = .low
            case lowGlucoseThreshold..<highGlucoseThreshold:
                glucoseRangeCategory = .normal
            default:
                glucoseRangeCategory = .high
            }
            
            if glucose.wasUserEntered {
                return ManualGlucoseDisplay(glucoseRangeCategory: glucoseRangeCategory)
            } else {
                var glucoseDisplay = GlucoseDisplay(cgmManager?.glucoseDisplay)
                glucoseDisplay?.glucoseRangeCategory = glucoseRangeCategory
                return glucoseDisplay
            }
        }
        
        if glucose.wasUserEntered {
            // the CGM manager needs to determine the glucose range category for a manual glucose based on its managed glucose thresholds
            let glucoseRangeCategory = (cgmManager as? CGMManagerUI)?.glucoseRangeCategory(for: glucose)
            return ManualGlucoseDisplay(glucoseRangeCategory: glucoseRangeCategory)
        } else {
            return cgmManager?.glucoseDisplay
        }
    }

    func didBecomeActive() {
        updatePumpManagerBLEHeartbeatPreference()
        refreshLinxData()
    }

    func updatePumpManagerBLEHeartbeatPreference() {
        guard pumpManagerMustProvideBLEHeartbeat else {
            pumpManager?.setBLEHeartbeatRequest(nil)
            return
        }
        // Tell the pump when the last CGM reading landed and how often readings are expected, so it can
        // schedule its next heartbeat to arrive just after the next reading is due (the pump adds its own
        // buffer for the remote CGM value to be fetched and stored).
        let request = PumpHeartbeatRequest(
            lastCGMReadingDate: glucoseStore.latestGlucose?.startDate,
            expectedCGMReadingInterval: cgmManager?.expectedGlucoseSampleInterval ?? .minutes(5))
        pumpManager?.setBLEHeartbeatRequest(request)
    }
}

// MARK: - DeviceManagerDelegate
extension DeviceDataManager: DeviceManagerDelegate {

    func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType, message: String, completion: ((Error?) -> Void)?) {
        deviceLog.log(managerIdentifier: manager.pluginIdentifier, deviceIdentifier: deviceIdentifier, type: type, message: message, completion: completion)
    }

    func deviceManager(_ manager: DeviceManager, recordAnalyticsEvent name: String, properties: [AnyHashable: Any]?) {
        analyticsServicesManager.deviceManagerDidRecordEvent(name, properties: properties)
    }

    var allowDebugFeatures: Bool {
        FeatureFlags.allowDebugFeatures // NOTE: DEBUG FEATURES - DEBUG AND TEST ONLY
    }
}

// MARK: - AlertIssuer
extension DeviceDataManager: AlertIssuer {
    static let managerIdentifier = "DeviceDataManager"

    func issueAlert(_ alert: Alert) {
        alertManager?.issueAlert(alert)
    }

    func retractAlert(identifier: Alert.Identifier) {
        alertManager?.retractAlert(identifier: identifier)
    }
}

// MARK: - PersistedAlertStore
extension DeviceDataManager: PersistedAlertStore {
    func doesIssuedAlertExist(identifier: Alert.Identifier, completion: @escaping (Swift.Result<Bool, Error>) -> Void) {
        precondition(alertManager != nil)
        alertManager.doesIssuedAlertExist(identifier: identifier, completion: completion)
    }
    func lookupAllUnretracted(managerIdentifier: String, completion: @escaping (Swift.Result<[PersistedAlert], Error>) -> Void) {
        precondition(alertManager != nil)
        alertManager.lookupAllUnretracted(managerIdentifier: managerIdentifier, completion: completion)
    }
    
    func lookupAllUnacknowledgedUnretracted(managerIdentifier: String, completion: @escaping (Swift.Result<[PersistedAlert], Error>) -> Void) {
        precondition(alertManager != nil)
        alertManager.lookupAllUnacknowledgedUnretracted(managerIdentifier: managerIdentifier, completion: completion)
    }

    func recordRetractedAlert(_ alert: Alert, at date: Date) {
        precondition(alertManager != nil)
        alertManager.recordRetractedAlert(alert, at: date)
    }
}

// MARK: - CGMManagerDelegate
extension DeviceDataManager: CGMManagerDelegate {
    func cgmManagerWantsDeletion(_ manager: CGMManager) {
        dispatchPrecondition(condition: .onQueue(queue))

        log.default("CGM manager with identifier '%{public}@' wants deletion", manager.pluginIdentifier)

        DispatchQueue.main.async {
            guard self.cgmManager === manager else { return }
            if let cgmManagerUI = self.cgmManager as? CGMManagerUI {
                self.removeDisplayGlucoseUnitObserver(cgmManagerUI)
            }
            self.cgmManager = nil
            self.displayGlucoseUnitObservers.cleanupDeallocatedElements()
            self.settingsManager.storeSettings()
        }
    }

    func cgmManager(_ manager: CGMManager, hasNew readingResult: CGMReadingResult) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard manager === cgmManager else { return }
        log.default("CGMManager:%{public}@ did update with %{public}@", String(describing: type(of: manager)), String(describing: readingResult))
        processCGMReadingResult(manager, readingResult: readingResult) { _ in
            let now = Date()
            if case .newData = readingResult, now.timeIntervalSince(self.lastCGMLoopTrigger) > .minutes(4.2) {
                self.log.default("Triggering loop from new CGM data at %{public}@", String(describing: now))
                self.lastCGMLoopTrigger = now
                self.checkPumpDataAndLoop()
            }
        }
    }

    func cgmManager(_ manager: LoopKit.CGMManager, hasNew events: [PersistedCgmEvent]) {
        Task {
            do {
                try await cgmEventStore.add(events: events)
            } catch {
                self.log.error("Error storing cgm events: %{public}@", error.localizedDescription)
            }
        }
    }

    func startDateToFilterNewData(for manager: CGMManager) -> Date? {
        dispatchPrecondition(condition: .onQueue(queue))
        return glucoseStore.latestGlucose?.startDate
    }

    func cgmManagerDidUpdateState(_ manager: CGMManager) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard manager === cgmManager else { return }
        if manager is LinxHealthCGMManager {
            DispatchQueue.main.async {
                guard self.cgmManager === manager else { return }
                self.rawCGMManager = manager.rawValue
                self.updateLinxRefreshSchedule()
            }
            return
        }
        rawCGMManager = manager.rawValue
    }

    func credentialStoragePrefix(for manager: CGMManager) -> String {
        // return string unique to this instance of the CGMManager
        return UUID().uuidString
    }
    
    func cgmManager(_ manager: CGMManager, didUpdate status: CGMManagerStatus) {
        DispatchQueue.main.async {
            guard manager === self.cgmManager else { return }
            if self.cgmHasValidSensorSession != status.hasValidSensorSession {
                self.cgmHasValidSensorSession = status.hasValidSensorSession
            }
            if self.cgmDeviceModel != status.device?.model {
                self.cgmDeviceModel = status.device?.model
                self.analyticsServicesManager.identifyCGMModel(self.cgmDeviceModel)
            }
        }
    }
}

// MARK: - CGMManagerOnboardingDelegate

extension DeviceDataManager: CGMManagerOnboardingDelegate {
    func cgmManagerOnboarding(didCreateCGMManager cgmManager: CGMManagerUI) {
        log.default("CGM manager with identifier '%{public}@' created", cgmManager.pluginIdentifier)
        self.cgmManager = cgmManager
    }

    func cgmManagerOnboarding(didOnboardCGMManager cgmManager: CGMManagerUI) {
        precondition(cgmManager.isOnboarded)
        log.default("CGM manager with identifier '%{public}@' onboarded", cgmManager.pluginIdentifier)

        DispatchQueue.main.async {
            self.refreshDeviceData()
            self.settingsManager.storeSettings()
        }
    }
}

// MARK: - PumpManagerDelegate
extension DeviceDataManager: PumpManagerDelegate {
    func pumpManager(_ pumpManager: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(queue))
        log.default("PumpManager:%{public}@ did adjust pump clock by %fs", String(describing: type(of: pumpManager)), adjustment)

        analyticsServicesManager.pumpTimeDidDrift(adjustment)
    }

    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) {
        dispatchPrecondition(condition: .onQueue(queue))
        log.default("PumpManager:%{public}@ did update state", String(describing: type(of: pumpManager)))

        rawPumpManager = pumpManager.rawValue
    }
    
    func pumpManager(_ pumpManager: PumpManager, didRequestBasalRateScheduleChange basalRateSchedule: BasalRateSchedule, completion: @escaping (Error?) -> Void) {
        saveUpdatedBasalRateSchedule(basalRateSchedule)
        completion(nil)
    }

    func pumpManagerBLEHeartbeatDidFire(_ pumpManager: PumpManager) {
        dispatchPrecondition(condition: .onQueue(queue))
        log.default("PumpManager:%{public}@ did fire heartbeat", String(describing: type(of: pumpManager)))
        refreshCGM()
    }
    
    private func refreshCGM(_ completion: (() -> Void)? = nil) {        
        guard let cgmManager = cgmManager else {
            completion?()
            return
        }

        cgmManager.fetchNewDataIfNeeded { (result) in
            self.queue.async {
                guard self.cgmManager === cgmManager else {
                    completion?()
                    return
                }
                self.processCGMReadingResult(cgmManager, readingResult: result) { _ in
                    if self.loopManager.lastLoopCompleted == nil || self.loopManager.lastLoopCompleted!.timeIntervalSinceNow < -.minutes(4.2) {
                        self.log.default("Triggering Loop from refreshCGM()")
                        self.checkPumpDataAndLoop()
                    }
                    completion?()
                }
            }
        }
    }
    
    func refreshDeviceData() {
        refreshCGM() {
            self.queue.async {
                guard let pumpManager = self.pumpManager, pumpManager.isOnboarded else {
                    return
                }
                pumpManager.ensureCurrentPumpData(completion: nil)
            }
        }
    }

    func pumpManagerMustProvideBLEHeartbeat(_ pumpManager: PumpManager) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return pumpManagerMustProvideBLEHeartbeat
    }

    private var pumpManagerMustProvideBLEHeartbeat: Bool {
        /// Controls the management of the RileyLink timer tick, which is a reliably-changing BLE
        /// characteristic which can cause the app to wake. For most users, the G5 Transmitter and
        /// G4 Receiver are reliable as hearbeats, but users who find their resources extremely constrained
        /// due to greedy apps or older devices may choose to always enable the timer by always setting `true`
        return !(cgmManager?.providesBLEHeartbeat == true)
    }

    func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        dispatchPrecondition(condition: .onQueue(queue))
        log.default("PumpManager:%{public}@ did update status: %{public}@", String(describing: type(of: pumpManager)), String(describing: status))

        doseStore.device = status.device

        if status.device.model != oldStatus.device.model {
            analyticsServicesManager.identifyPumpModel(status.device.model)
        }
        
        if let newBatteryValue = status.pumpBatteryChargeRemaining,
           let oldBatteryValue = oldStatus.pumpBatteryChargeRemaining,
           newBatteryValue - oldBatteryValue >= LoopConstants.batteryReplacementDetectionThreshold {
            analyticsServicesManager.pumpBatteryWasReplaced()
        }

        if status.basalDeliveryState != oldStatus.basalDeliveryState {
            loopManager.basalDeliveryState = status.basalDeliveryState
        }

        updatePumpIsAllowingAutomation(status: status)

        // Update the pump-schedule based settings
        loopManager.setScheduleTimeZone(status.timeZone)
        
        if status.insulinType != oldStatus.insulinType {
            loopManager.pumpInsulinType = status.insulinType
        }
        
        if status.deliveryIsUncertain != oldStatus.deliveryIsUncertain {
            DispatchQueue.main.async {
                if status.deliveryIsUncertain {
                    self.deliveryUncertaintyAlertManager?.showAlert()
                } else {
                    self.deliveryUncertaintyAlertManager?.clearAlert()
                }
            }
        }
    }

    func updatePumpIsAllowingAutomation(status: PumpManagerStatus) {
        if case .tempBasal(let dose) = status.basalDeliveryState, !(dose.automatic ?? true), dose.endDate > Date() {
            pumpIsAllowingAutomation = false
        } else {
            pumpIsAllowingAutomation = true
        }
    }

    func pumpManagerPumpWasReplaced(_ pumpManager: PumpManager) {
    }
    
    func pumpManagerWillDeactivate(_ pumpManager: PumpManager) {
        dispatchPrecondition(condition: .onQueue(queue))

        log.default("Pump manager with identifier '%{public}@' will deactivate", pumpManager.pluginIdentifier)

        DispatchQueue.main.async {
            self.pumpManager = nil
            self.deliveryUncertaintyAlertManager = nil
            self.settingsManager.storeSettings()
        }
    }

    func pumpManager(_ pumpManager: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents pumpRecordsBasalProfileStartEvents: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        log.default("PumpManager:%{public}@ did update pumpRecordsBasalProfileStartEvents to %{public}@", String(describing: type(of: pumpManager)), String(describing: pumpRecordsBasalProfileStartEvents))

        doseStore.pumpRecordsBasalProfileStartEvents = pumpRecordsBasalProfileStartEvents
    }

    func pumpManager(_ pumpManager: PumpManager, didError error: PumpManagerError) {
        dispatchPrecondition(condition: .onQueue(queue))
        log.error("PumpManager:%{public}@ did error: %{public}@", String(describing: type(of: pumpManager)), String(describing: error))

        setLastError(error: error)
    }

    func pumpManager(
        _ pumpManager: PumpManager,
        hasNewPumpEvents events: [NewPumpEvent],
        lastReconciliation: Date?,
        replacePendingEvents: Bool,
        completion: @escaping (_ error: Error?) -> Void)
    {
        dispatchPrecondition(condition: .onQueue(queue))
        log.default("PumpManager:%{public}@ hasNewPumpEvents (lastReconciliation = %{public}@)", String(describing: type(of: pumpManager)), String(describing: lastReconciliation))

        doseStore.addPumpEvents(events, lastReconciliation: lastReconciliation, replacePendingEvents: replacePendingEvents) { (error) in
            if let error = error {
                self.log.error("Failed to addPumpEvents to DoseStore: %{public}@", String(describing: error))
            }

            completion(error)

            if error == nil {
                NotificationCenter.default.post(name: .PumpEventsAdded, object: self, userInfo: nil)
            }
        }
    }

    func pumpManager(_ pumpManager: PumpManager, didReadReservoirValue units: Double, at date: Date, completion: @escaping (_ result: Swift.Result<(newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool), Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        log.default("PumpManager:%{public}@ did read reservoir value", String(describing: type(of: pumpManager)))

        loopManager.addReservoirValue(units, at: date) { (result) in
            switch result {
            case .failure(let error):
                self.log.error("Failed to addReservoirValue: %{public}@", String(describing: error))
                completion(.failure(error))
            case .success(let (newValue, lastValue, areStoredValuesContinuous)):
                completion(.success((newValue: newValue, lastValue: lastValue, areStoredValuesContinuous: areStoredValuesContinuous)))
            }
        }
    }

    func startDateToFilterNewPumpEvents(for manager: PumpManager) -> Date {
        dispatchPrecondition(condition: .onQueue(queue))
        return doseStore.pumpEventQueryAfterDate
    }

    var automaticDosingEnabled: Bool {
        automaticDosingStatus.automaticDosingEnabled
    }
}

// MARK: - PumpManagerOnboardingDelegate

extension DeviceDataManager: PumpManagerOnboardingDelegate {
    func pumpManagerOnboarding(didCreatePumpManager pumpManager: PumpManagerUI) {
        log.default("Pump manager with identifier '%{public}@' created", pumpManager.pluginIdentifier)
        self.pumpManager = pumpManager
    }

    func pumpManagerOnboarding(didOnboardPumpManager pumpManager: PumpManagerUI) {
        precondition(pumpManager.isOnboarded)
        log.default("Pump manager with identifier '%{public}@' onboarded", pumpManager.pluginIdentifier)

        DispatchQueue.main.async {
            self.refreshDeviceData()
            self.settingsManager.storeSettings()
        }
    }

    func pumpManagerOnboarding(didPauseOnboarding pumpManager: PumpManagerUI) {
        
    }
}

// MARK: - AlertStoreDelegate
extension DeviceDataManager: AlertStoreDelegate {
    func alertStoreHasUpdatedAlertData(_ alertStore: AlertStore) {
        remoteDataServicesManager.triggerUpload(for: .alert)
    }
}

// MARK: - CarbStoreDelegate
extension DeviceDataManager: CarbStoreDelegate {
    func carbStoreHasUpdatedCarbData(_ carbStore: CarbStore) {
        remoteDataServicesManager.triggerUpload(for: .carb)
    }

    func carbStore(_ carbStore: CarbStore, didError error: CarbStore.CarbStoreError) {}
}

// MARK: - DoseStoreDelegate
extension DeviceDataManager: DoseStoreDelegate {
    func doseStoreHasUpdatedPumpEventData(_ doseStore: DoseStore) {
        remoteDataServicesManager.triggerUpload(for: .pumpEvent)
    }
}

// MARK: - DosingDecisionStoreDelegate
extension DeviceDataManager: DosingDecisionStoreDelegate {
    func dosingDecisionStoreHasUpdatedDosingDecisionData(_ dosingDecisionStore: DosingDecisionStore) {
        remoteDataServicesManager.triggerUpload(for: .dosingDecision)
    }
}

// MARK: - GlucoseStoreDelegate
extension DeviceDataManager: GlucoseStoreDelegate {
    func glucoseStoreHasUpdatedGlucoseData(_ glucoseStore: GlucoseStore) {
        remoteDataServicesManager.triggerUpload(for: .glucose)
    }
}

// MARK: - InsulinDeliveryStoreDelegate
extension DeviceDataManager: InsulinDeliveryStoreDelegate {
    func insulinDeliveryStoreHasUpdatedDoseData(_ insulinDeliveryStore: InsulinDeliveryStore) {
        remoteDataServicesManager.triggerUpload(for: .dose)
    }
}

// MARK: - CgmEventStoreDelegate
extension DeviceDataManager: CgmEventStoreDelegate {
    func cgmEventStoreHasUpdatedData(_ cgmEventStore: LoopKit.CgmEventStore) {
        remoteDataServicesManager.triggerUpload(for: .cgmEvent)
    }
}


// MARK: - TestingPumpManager
extension DeviceDataManager {
    func deleteTestingPumpData(completion: ((Error?) -> Void)? = nil) {
        guard let testingPumpManager = pumpManager as? TestingPumpManager else {
            completion?(nil)
            return
        }

        let devicePredicate = HKQuery.predicateForObjects(from: [testingPumpManager.testingDevice])
        let insulinDeliveryStore = doseStore.insulinDeliveryStore
        
        doseStore.resetPumpData { doseStoreError in
            guard doseStoreError == nil else {
                completion?(doseStoreError!)
                return
            }

            let insulinSharingDenied = self.healthStore.authorizationStatus(for: HealthKitSampleStore.insulinQuantityType) == .sharingDenied
            guard !insulinSharingDenied else {
                // only clear cache since access to health kit is denied
                insulinDeliveryStore.purgeCachedInsulinDeliveryObjects() { error in
                    completion?(error)
                }
                return
            }
            
            insulinDeliveryStore.purgeAllDoseEntries(healthKitPredicate: devicePredicate) { error in
                completion?(error)
            }
        }
    }

    func deleteTestingCGMData(completion: ((Error?) -> Void)? = nil) {
        guard let testingCGMManager = cgmManager as? TestingCGMManager else {
            completion?(nil)
            return
        }
        
        let glucoseSharingDenied = self.healthStore.authorizationStatus(for: HealthKitSampleStore.glucoseType) == .sharingDenied
        guard !glucoseSharingDenied else {
            // only clear cache since access to health kit is denied
            glucoseStore.purgeCachedGlucoseObjects() { error in
                completion?(error)
            }
            return
        }

        let predicate = HKQuery.predicateForObjects(from: [testingCGMManager.testingDevice])
        glucoseStore.purgeAllGlucoseSamples(healthKitPredicate: predicate) { error in
            completion?(error)
        }
    }
}

// MARK: - LoopDataManagerDelegate
extension DeviceDataManager: LoopDataManagerDelegate {
    func roundBasalRate(unitsPerHour: Double) -> Double {
        guard let pumpManager = pumpManager else {
            return unitsPerHour
        }

        return pumpManager.roundToSupportedBasalRate(unitsPerHour: unitsPerHour)
    }

    func roundBolusVolume(units: Double) -> Double {
        guard let pumpManager = pumpManager else {
            return units
        }

        let rounded = pumpManager.roundToSupportedBolusVolume(units: units)
        self.log.default("Rounded %{public}@ to %{public}@", String(describing: units), String(describing: rounded))

        return rounded
    }
    
    func loopDataManager(_ manager: LoopDataManager, estimateBolusDuration units: Double) -> TimeInterval? {
        pumpManager?.estimatedDuration(toBolus: units)
    }

    func loopDataManager(
        _ manager: LoopDataManager,
        didRecommend automaticDose: (recommendation: AutomaticDoseRecommendation, date: Date),
        completion: @escaping (LoopError?) -> Void
    ) {
        guard let pumpManager = pumpManager else {
            completion(LoopError.configurationError(.pumpManager))
            return
        }
        
        guard !pumpManager.status.deliveryIsUncertain else {
            completion(LoopError.connectionError)
            return
        }

        log.default("LoopManager did recommend dose: %{public}@", String(describing: automaticDose.recommendation))

        crashRecoveryManager.dosingStarted(dose: automaticDose.recommendation)
        doseEnactor.enact(recommendation: automaticDose.recommendation, with: pumpManager) { pumpManagerError in
            completion(pumpManagerError.map { .pumpManagerError($0) })
            self.crashRecoveryManager.dosingFinished()
        }
    }

}

extension Notification.Name {
    static let PumpManagerChanged = Notification.Name(rawValue:  "com.loopKit.notification.PumpManagerChanged")
    static let CGMManagerChanged = Notification.Name(rawValue:  "com.loopKit.notification.CGMManagerChanged")
    static let PumpEventsAdded = Notification.Name(rawValue:  "com.loopKit.notification.PumpEventsAdded")
}

// MARK: - ServicesManagerDosingDelegate

extension DeviceDataManager: ServicesManagerDosingDelegate {
    
    func deliverBolus(amountInUnits: Double) async throws {
        try await enactBolus(units: amountInUnits, activationType: .manualNoRecommendation)
    }
    
}

// MARK: - LinX minute signal

// Only the selected database supplies glucose. The local LINX_F003_WAKE
// experiment uses the notification callback without inspecting its payload.
private final class LinxMinuteWake: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager?
    private let read: (@escaping (Bool) -> Void) -> Void
    private var job: UIBackgroundTaskIdentifier = .invalid
    private var ticket: UUID?
    private var lastStart: [Signal: TimeInterval] = [:]
    private var lastSuccess: TimeInterval = -.infinity
    private var pendingFile = false
    private var waitingForRetry = false
    private var pendingRadio = false
    private var pendingMinute = false
    private var signals: [String: Int] = [:]

    // Bounded, local diagnostics only. No glucose, device IDs or packet contents.
    private func count(_ event: String) {
        signals[event, default: 0] += 1
        let snapshot = signals
        Self.diagnostics.async {
            guard let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            try? JSONEncoder().encode(snapshot).write(to: url.appendingPathComponent("LinxMinuteWake.json"), options: .atomic)
        }
    }
    private static let diagnostics = DispatchQueue(label: "com.loopkit.LinxMinuteWake.diagnostics", qos: .utility)
    private var stopped = false

    init(read: @escaping (@escaping (Bool) -> Void) -> Void) {
        self.read = read
        super.init()
        observeAppState()
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    private static let service = CBUUID(string: "181F")
    private var extended = false
    private var nextCheck = Date().addingTimeInterval(60)

    // Keep a wall-clock deadline as well as a run-loop timer. When iOS resumes
    // discovery after suspension, the main run loop may not have fired its timer.
    func scheduleCheck(at date: Date) {
        nextCheck = date
    }

    private func checkDeadline() {
        guard extended, UIApplication.shared.applicationState == .background,
              ticket == nil, Date() >= nextCheck else { return }
        // A due read uses the selected database even when LinX doesn't expose
        // a connected standard CGM service. No advertisement is used as data.
        signal(.timer)
    }
    private var observers: [NSObjectProtocol] = []

    private func observeAppState() {
        for event in [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                self?.configureScan()
                if event == UIApplication.didEnterBackgroundNotification {
                    self?.signal(.timer)
                }
            })
        }
    }

    // Opt-in local test. Share only a system-connected LinX link. Never
    // initiate a connection from a scan result, read packet contents or write
    // to the CGM control point. Only the selected SQLite stream supplies data.
    private static let measurement = CBUUID(string: "F003")
    private var peer: CBPeripheral?
    private var measurementService: CBService?
    private var characteristic: CBCharacteristic?
    private var subscribed = false
    private var disabled = false
    private var connectionAttempt: UUID?
    private var subscription: UUID?
    private var progressTime: TimeInterval = 0
    private var pulseTime: TimeInterval = 0

    // A notification alone is not evidence that the official app still
    // receives data. Only fresh selected-folder saves extend the lease.
    func recordedSample(_ date: Date) {
        guard subscribed, (0...120).contains(Date().timeIntervalSince(date)) else { return }
        progressTime = ProcessInfo.processInfo.systemUptime
    }

    func checkSensorProgress(at uptime: TimeInterval) {
        guard subscribed else { return }
        if uptime - progressTime >= 150 { rejectSensor("noProgress") }
        else if uptime - pulseTime >= 150 { rejectSensor("noPulse") }
    }

    private func monitorSubscription(_ id: UUID) {
        guard subscription == id, subscribed, !stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        checkSensorProgress(at: now)
        guard subscription == id else { return }
        let remaining = 150 - (now - min(progressTime, pulseTime))
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1, remaining)) { [weak self] in
            self?.monitorSubscription(id)
        }
    }


    private func observeConnectedSensor(_ central: CBCentralManager) {
        #if LINX_F003_WAKE
        guard !disabled, !stopped, central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.service])
        guard connected.count == 1, let sensor = connected.first else {
            if connected.count > 1 { count("multipleCGM") }
            if peer != nil { releaseSensor() }
            return
        }
        let name = (sensor.name ?? "").lowercased()
        guard name.hasPrefix("linx") || name.hasPrefix("aidex") else {
            count(name.isEmpty ? "unnamedCGM" : "otherCGM")
            if peer != nil { releaseSensor() }
            return
        }
        guard peer == nil else {
            if peer !== sensor { releaseSensor() }
            return
        }
        let attempt = UUID()
        connectionAttempt = attempt
        peer = sensor
        sensor.delegate = self
        count("attach")
        central.connect(sensor, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.connectionAttempt == attempt else { return }
            self.rejectSensor("attachTimeout")
        }
        #endif
    }

    private func releaseSensor(cancel: Bool = true) {
        connectionAttempt = nil
        subscription = nil
        subscribed = false
        characteristic = nil
        measurementService = nil
        guard let sensor = peer else { return }
        peer = nil
        sensor.delegate = nil
        if cancel, central?.state == .poweredOn { central?.cancelPeripheralConnection(sensor) }
    }

    private func rejectSensor(_ event: String) {
        count(event)
        disabled = true
        releaseSensor()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === peer, !stopped else { return }
        count("attached")
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === peer else { return }
        rejectSensor("attachError")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === peer else { return }
        count("lostLink")
        releaseSensor(cancel: false)
        // Wait for the vendor app to reconnect. Never auto-reconnect to a sensor.
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === peer, !stopped else { return }
        guard error == nil, let services = peripheral.services?.filter({ $0.uuid == Self.service }),
              services.count == 1, let service = services.first else { return rejectSensor("noService") }
        measurementService = service
        peripheral.discoverCharacteristics([Self.measurement], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === peer, service === measurementService, !stopped else { return }
        guard error == nil, let matches = service.characteristics?.filter({ $0.uuid == Self.measurement }),
              matches.count == 1, let value = matches.first, value.properties.contains(.notify) else {
            return rejectSensor("noMeasurement")
        }
        characteristic = value
        peripheral.setNotifyValue(true, for: value)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor value: CBCharacteristic, error: Error?) {
        guard peripheral === peer, value === characteristic, !stopped else { return }
        guard error == nil, value.isNotifying else { return rejectSensor("notifyError") }
        connectionAttempt = nil
        guard !subscribed else { return }
        subscribed = true
        progressTime = ProcessInfo.processInfo.systemUptime
        pulseTime = progressTime
        let id = UUID()
        subscription = id
        monitorSubscription(id)
        count("subscribed")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor value: CBCharacteristic, error: Error?) {
        guard peripheral === peer, value === characteristic, subscribed, !stopped, error == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        checkSensorProgress(at: now)
        guard subscribed else { return }
        pulseTime = now
        count("pulse")
        signal(.measurement)
    }


    private func configureScan() {
        guard !stopped, let central, central.state == .poweredOn else { return }
        observeConnectedSensor(central)
        let live: Bool
        if #available(iOS 26.0, *) {
            live = Activity<GlucoseActivityAttributes>.activities.contains { $0.activityState == .active }
        } else {
            live = false
        }
        guard !central.isScanning || extended != live else { return }
        if central.isScanning { central.stopScan() }
        extended = live
        count(live ? "liveScan" : "scan")
        let services = [Self.service]
        central.registerForConnectionEvents(options: [.serviceUUIDs: services])
        if !central.retrieveConnectedPeripherals(withServices: services).isEmpty { count("connectedCGM") }
        // Some broadcasts carry manufacturer data but omit the service list.
        // iOS 26 permits this discovery mode during an active Live Activity.
        central.scanForPeripherals(withServices: live ? nil : services,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn { releaseSensor(cancel: false) }
        configureScan()
    }

    func centralManager(_ central: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent,
                        for peripheral: CBPeripheral) {
        guard event == .peerConnected else { return }
        observeConnectedSensor(central)
        signal(.bluetooth)
    }

    static func matchesCGM(_ data: [String: Any]) -> Bool {
        if let services = data[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID], services.contains(service) { return true }
        if let values = data[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data], values[service] != nil { return true }
        let name = (data[CBAdvertisementDataLocalNameKey] as? String)?.lowercased() ?? ""
        if name.hasPrefix("linx") || name.hasPrefix("aidex") { return true }
        // The vendor prefix alone is not a sensor identity. It may prompt a
        // read but the selected database stream is the only source of samples.
        guard let manufacturer = data[CBAdvertisementDataManufacturerDataKey] as? Data else { return false }
        return manufacturer.count >= 10 && manufacturer.starts(with: [0x59, 0x00])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !stopped else { return }
        // Service the existing timer first if the main run loop was suspended.
        // Only a matching CGM advertisement may trigger an early radio read.
        checkDeadline()
        guard !extended || Self.matchesCGM(advertisementData) else { return }
        if signals["seenCGM"] == nil { count("seenCGM") }
        signal(.bluetooth)
    }

    enum Signal: String { case bluetooth, timer, health, watch, file, measurement }
    func signal(_ source: Signal) {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = ProcessInfo.processInfo.systemUptime
        let pulse = source == .measurement
        guard !stopped, pulse || source == .timer || source == .file || source == .health || UIApplication.shared.applicationState != .active else { return }
        // One signal per burst. Never suppress the next minute after a late import.
        if pulse, now - (lastStart[.measurement] ?? -.infinity) < 5 { return }
        // A check at lock time, or a late backfill, must not suppress the next
        // scheduled minute. Suppress bursts of opportunistic signals as before.
        let due = source == .timer && Date() >= nextCheck
        // A commit is a concrete change. A nearby stale read or upload must
        // not swallow it. Collapse changes that precede the same SQLite read.
        guard pulse || source == .file || due || (now - lastSuccess >= 25 && now - (lastStart[source] ?? -.infinity) >= 30) else { return }
        if let current = ticket {
            // A real change can land between the first empty read and the
            // scheduled retry. Consume the same retry without extending the grant.
            if pulse || source == .file || source == .health {
                pendingFile = true
                if waitingForRetry { expediteRetry(current) }
            }
            if due { pendingMinute = true }
            if source == .bluetooth { pendingRadio = true }
            return
        }
        if due { nextCheck = Date().addingTimeInterval(60) }
        lastStart[source] = now
        count(source.rawValue)
        let token = UUID()
        ticket = token
        job = UIApplication.shared.beginBackgroundTask(withName: "LinX selected stream refresh") { [weak self] in
            self?.finish(token, expired: true)
        }
        // The LinX app needs a moment to commit its row after the broadcast.
        let delay: TimeInterval = source == .bluetooth ? 2 : (pulse ? 1 : (source == .file ? 0.1 : 0))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.attempt(token, retry: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 18) { [weak self] in self?.finish(token, expired: true) }
    }

    private func expediteRetry(_ token: UUID) {
        guard token == ticket, waitingForRetry else { return }
        waitingForRetry = false
        // Coalesce WAL writes in the same transaction.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.attempt(token, retry: false)
        }
    }

    private func attempt(_ token: UUID, retry: Bool) {
        guard ticket == token else { return }
        pendingFile = false
        read { [weak self] updated in
            DispatchQueue.main.async {
                guard let self, self.ticket == token else { return }
                if updated {
                    self.lastSuccess = ProcessInfo.processInfo.systemUptime
                    self.count("stored")
                }
                if !updated { self.count("noNewRow") }
                // Timer, Health and watch callbacks can also precede the SQLite
                // commit. Retry once inside the original bounded execution grant.
                if retry && !updated {
                    self.waitingForRetry = true
                    if self.pendingFile {
                        self.expediteRetry(token)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                            guard let self, self.ticket == token, self.waitingForRetry else { return }
                            self.waitingForRetry = false
                            self.attempt(token, retry: false)
                        }
                    }
                } else {
                    self.finish(token)
                }
            }
        }
    }

    private func finish(_ token: UUID, expired: Bool = false) {
        guard ticket == token else { return }
        ticket = nil
        waitingForRetry = false
        let id = job
        job = .invalid
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        // An upload can span the next deadline. Drain at most one missed
        // minute, unless the completed read already advanced the deadline.
        let minute = pendingMinute && Date() >= nextCheck
        let file = pendingFile
        pendingFile = false
        let radio = pendingRadio
        pendingMinute = false
        pendingRadio = false
        guard !expired, !stopped else { return }
        if minute { signal(.timer) }
        else if file { signal(.file) }
        else if radio { signal(.bluetooth) }
    }

    deinit { stop() }

    func stop() {
        stopped = true
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        releaseSensor()
        central?.delegate = nil
        if central?.isScanning == true { central?.stopScan() }
        central = nil
        if let ticket { finish(ticket) }
    }
}

// MARK: - LinX Direct background refresh

extension DeviceDataManager {
    static let linxRefreshIdentifier = "com.loopkit.background-task.linx-direct.app-refresh"

    static func scheduleLinxRefresh(virtualPump: Bool = false) {
        let request = BGAppRefreshTaskRequest(identifier: linxRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: virtualPump ? 60 : .minutes(5))
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            DiagnosticLog(category: "DeviceDataManager").error("LinX refresh scheduling failed: %{public}@", error.localizedDescription)
        }
    }

    // Activation alone misses readings when the graph stays on screen.
    private func updateLinxForegroundTimer() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard pumpManager is MockPumpManager,
              let linx = cgmManager as? LinxHealthCGMManager, linx.directDatabaseBackgroundRefreshEnabled else {
            (cgmManager as? LinxHealthCGMManager)?.observeDirectFiles(nil)
            linxMinuteWake?.stop()
            linxMinuteWake = nil
            linxGlucoseImport.directWake = nil
            linxForegroundTimer?.invalidate()
            linxForegroundTimer = nil
            return
        }
        if linxMinuteWake == nil {
            let wake = LinxMinuteWake { [weak self] done in
                guard let self, let pump = self.pumpManager as? MockPumpManager, pump.isOnboarded,
                      let selected = self.cgmManager as? LinxHealthCGMManager,
                      selected.directDatabaseBackgroundRefreshEnabled else { return done(false) }
                let cycle = DispatchGroup()
                cycle.enter()
                self.refreshLinxData(requirePump: pump, onStored: { stored in
                    // GlucoseStore has already enqueued the regular upload. Do not send twice.
                    cycle.notify(queue: .main) {
                        self.remoteDataServicesManager.uploadGroup.notify(queue: .main) { done(stored) }
                    }
                }, completion: { _ in cycle.leave() })
            }
            linxMinuteWake = wake
            linxGlucoseImport.directWake = { [weak wake] in wake?.signal(.health) }
        }
        linx.observeDirectFiles { [weak wake = linxMinuteWake] in wake?.signal(.file) }
        guard linxForegroundTimer == nil else { return }
        // Use the same bounded retry for late SQLite commits on screen and
        // while locked. The timer itself cannot wake a suspended process.
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            guard self.pumpManager is MockPumpManager else { return }
            self.linxMinuteWake?.signal(.timer)
        }
        timer.fireDate = Date(timeIntervalSinceNow: 60)
        timer.tolerance = 1
        linxForegroundTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        if let latest = glucoseStore.latestGlucose?.startDate {
            alignLinxTimer(after: latest)
        }
    }

    func refreshLinxForWatchIfNeeded() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let wake = linxMinuteWake, pumpManager is MockPumpManager,
              let linx = cgmManager as? LinxHealthCGMManager, linx.directDatabaseBackgroundRefreshEnabled,
              Date().timeIntervalSince(glucoseStore.latestGlucose?.startDate ?? .distantPast) >= 60 else { return }
        wake.signal(.watch)
    }

    private func alignLinxTimer(after reading: Date) {
        // Aim just after the next database commit, rather than a minute after launch.
        let age = Date().timeIntervalSince(reading)
        guard age >= 0 else { return }
        // Backfills may already be more than one period old. Modulo would
        // incorrectly delay the first overdue check by another full period.
        let wait = max(1, 64 - age)
        let next = Date(timeIntervalSinceNow: wait)
        linxForegroundTimer?.fireDate = next
        linxMinuteWake?.scheduleCheck(at: next)
    }

    private func updateLinxRefreshSchedule() {
        updateLinxForegroundTimer()
        guard let linx = cgmManager as? LinxHealthCGMManager, linx.directDatabaseBackgroundRefreshEnabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.linxRefreshIdentifier)
            return
        }
        Self.scheduleLinxRefresh(virtualPump: pumpManager is MockPumpManager)
    }

    func handleLinxRefresh(_ task: BGTask) {
        dispatchPrecondition(condition: .onQueue(.main))
        updateLinxRefreshSchedule()
        // Serialize expiration and completion so the scheduler is notified once.
        var finished = false
        let finish: (Bool) -> Void = { success in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                task.expirationHandler = nil
                task.setTaskCompleted(success: success)
            }
        }
        task.expirationHandler = { finish(false) }
        refreshLinxData(completion: { [weak self] success in
            guard let self, self.pumpManager is MockPumpManager else { return finish(success) }
            self.remoteDataServicesManager.uploadGroup.notify(queue: .main) { finish(success) }
        })
    }

    // MockPumpManager has no Bluetooth heartbeat. Reuse Loop's regular cycle
    // and its CGM cadence, only for the selected direct reader and virtual pump.
    private func refreshLinxMockPump(_ linx: LinxHealthCGMManager, pump: MockPumpManager,
                                     storedDate: Date?, completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            guard self.cgmManager === linx, self.pumpManager === pump, pump.isOnboarded,
                  linx.directDatabaseBackgroundRefreshEnabled,
                  !self.crashRecoveryManager.pendingCrashRecovery else { return completion(false) }
            let now = Date()
            if let storedDate {
                let age = now.timeIntervalSince(storedDate)
                guard age >= 0, age <= LoopCoreConstants.inputDataRecencyInterval else { return completion(true) }
            }
            let last = max(self.linxMockTrigger, self.loopManager.lastLoopCompleted ?? .distantPast)
            guard now.timeIntervalSince(last) > .minutes(4.2) else { return completion(true) }
            self.linxMockTrigger = now
            pump.ensureCurrentPumpData { sync in
                DispatchQueue.main.async {
                    guard sync != nil, self.cgmManager === linx, self.pumpManager === pump,
                          linx.directDatabaseBackgroundRefreshEnabled,
                          !self.crashRecoveryManager.pendingCrashRecovery else { return completion(false) }
                    self.loopManager.loop { completion(true) }
                }
            }
        }
    }

    private func refreshLinxData(requirePump: MockPumpManager? = nil,
                                 didRead: (() -> Void)? = nil,
                                 onStored: ((Bool) -> Void)? = nil,
                                 completion: @escaping (Bool) -> Void = { _ in }) {
        guard let linx = cgmManager as? LinxHealthCGMManager, linx.directDatabaseBackgroundRefreshEnabled else {
            onStored?(false)
            completion(true)
            return
        }
        linx.fetchDirectIfNeeded(didRead: didRead) { [weak self] result in
            guard let self, self.cgmManager === linx,
                  requirePump == nil || self.pumpManager === requirePump else {
                onStored?(false)
                completion(false)
                return
            }
            let mock = self.pumpManager as? MockPumpManager
            self.processCGMReadingResult(linx, readingResult: result) { storedDate in
                if let storedDate, let mock {
                    DispatchQueue.main.async {
                        guard self.cgmManager === linx, self.pumpManager === mock else { return }
                        self.linxMinuteWake?.recordedSample(storedDate)
                        self.alignLinxTimer(after: storedDate)
                    }
                }
                onStored?(storedDate != nil)
                if case .error = result { return completion(false) }
                guard let mock, let storedDate else { return completion(true) }
                self.refreshLinxMockPump(linx, pump: mock, storedDate: storedDate, completion: completion)
            }
        }
    }

}

// MARK: - Critical Event Log Export

extension DeviceDataManager {
    private static var criticalEventLogHistoricalExportBackgroundTaskIdentifier: String { "com.loopkit.background-task.critical-event-log.historical-export" }

    public static func registerCriticalEventLogHistoricalExportBackgroundTask(_ handler: @escaping (BGProcessingTask) -> Void) -> Bool {
        return BGTaskScheduler.shared.register(forTaskWithIdentifier: criticalEventLogHistoricalExportBackgroundTaskIdentifier, using: nil) { handler($0 as! BGProcessingTask) }
    }

    public func handleCriticalEventLogHistoricalExportBackgroundTask(_ task: BGProcessingTask) {
        dispatchPrecondition(condition: .notOnQueue(.main))

        scheduleCriticalEventLogHistoricalExportBackgroundTask(isRetry: true)

        let exporter = criticalEventLogExportManager.createHistoricalExporter()

        task.expirationHandler = {
            self.log.default("Invoked critical event log historical export background task expiration handler - cancelling exporter")
            exporter.cancel()
        }

        DispatchQueue.global(qos: .background).async {
            exporter.export() { error in
                if let error = error {
                    self.log.error("Critical event log historical export errored: %{public}@", String(describing: error))
                }

                self.scheduleCriticalEventLogHistoricalExportBackgroundTask(isRetry: error != nil && !exporter.isCancelled)
                task.setTaskCompleted(success: error == nil)

                self.log.default("Completed critical event log historical export background task")
            }
        }
    }

    public func scheduleCriticalEventLogHistoricalExportBackgroundTask(isRetry: Bool = false) {
        do {
            let earliestBeginDate = isRetry ? criticalEventLogExportManager.retryExportHistoricalDate() : criticalEventLogExportManager.nextExportHistoricalDate()
            let request = BGProcessingTaskRequest(identifier: Self.criticalEventLogHistoricalExportBackgroundTaskIdentifier)
            request.earliestBeginDate = earliestBeginDate
            request.requiresExternalPower = true

            try BGTaskScheduler.shared.submit(request)

            log.default("Scheduled critical event log historical export background task: %{public}@", ISO8601DateFormatter().string(from: earliestBeginDate))
        } catch let error {
            #if IOS_SIMULATOR
            log.debug("Failed to schedule critical event log export background task due to running on simulator")
            #else
            log.error("Failed to schedule critical event log export background task: %{public}@", String(describing: error))
            #endif
        }
    }

    public func removeExportsDirectory() -> Error? {
        let fileManager = FileManager.default
        let exportsDirectoryURL = fileManager.exportsDirectoryURL

        guard fileManager.fileExists(atPath: exportsDirectoryURL.path) else {
            return nil
        }

        do {
            try fileManager.removeItem(at: exportsDirectoryURL)
        } catch let error {
            return error
        }

        return nil
    }
}

// MARK: - Simulated Core Data

extension DeviceDataManager {
    func generateSimulatedHistoricalCoreData(completion: @escaping (Error?) -> Void) {
        guard FeatureFlags.simulatedCoreDataEnabled else {
            fatalError("\(#function) should be invoked only when simulated core data is enabled")
        }

        settingsManager.settingsStore.generateSimulatedHistoricalSettingsObjects() { error in
            guard error == nil else {
                completion(error)
                return
            }
            self.loopManager.generateSimulatedHistoricalCoreData() { error in
                guard error == nil else {
                    completion(error)
                    return
                }
                self.deviceLog.generateSimulatedHistoricalDeviceLogEntries() { error in
                    guard error == nil else {
                        completion(error)
                        return
                    }
                    self.alertManager.alertStore.generateSimulatedHistoricalStoredAlerts(completion: completion)
                }
            }
        }
    }

    func purgeHistoricalCoreData(completion: @escaping (Error?) -> Void) {
        guard FeatureFlags.simulatedCoreDataEnabled else {
            fatalError("\(#function) should be invoked only when simulated core data is enabled")
        }

        alertManager.alertStore.purgeHistoricalStoredAlerts() { error in
            guard error == nil else {
                completion(error)
                return
            }
            self.deviceLog.purgeHistoricalDeviceLogEntries() { error in
                guard error == nil else {
                    completion(error)
                    return
                }
                self.loopManager.purgeHistoricalCoreData { error in
                    guard error == nil else {
                        completion(error)
                        return
                    }
                    self.settingsManager.purgeHistoricalSettingsObjects(completion: completion)
                }
            }
        }
    }
}

fileprivate extension FileManager {
    var exportsDirectoryURL: URL {
        let applicationSupportDirectory = try! url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return applicationSupportDirectory.appendingPathComponent(Bundle.main.bundleIdentifier!).appendingPathComponent("Exports")
    }
}

//MARK: - CGMStalenessMonitorDelegate protocol conformance

extension GlucoseStore : CGMStalenessMonitorDelegate { }


//MARK: TherapySettingsViewModelDelegate
struct CancelTempBasalFailedError: LocalizedError {
    let reason: Error?
    
    var errorDescription: String? {
        return String(format: NSLocalizedString("%@%@ was unable to cancel your current temporary basal rate, which is higher than the new Max Basal limit you have set. This may result in higher insulin delivery than desired.\n\nConsider suspending insulin delivery manually and then immediately resuming to enact basal delivery with the new limit in place.",
                                                comment: "Alert text for failing to cancel temp basal (1: reason description, 2: app name)"),
                      reasonString, Bundle.main.bundleDisplayName)
    }
    
    private var reasonString: String {
        let paragraphEnd = ".\n\n"
        if let localizedError = reason as? LocalizedError {
            let errors = [localizedError.errorDescription, localizedError.failureReason, localizedError.recoverySuggestion].compactMap { $0 }
            if !errors.isEmpty {
                return errors.joined(separator: ". ") + paragraphEnd
            }
        }
        return reason.map { $0.localizedDescription + paragraphEnd } ?? ""
    }
}

//MARK: - RemoteDataServicesManagerDelegate protocol conformance

extension DeviceDataManager : RemoteDataServicesManagerDelegate {
    var shouldSyncToRemoteService: Bool {
        guard let cgmManager = cgmManager else {
            return true
        }
        return cgmManager.shouldSyncToRemoteService
    }
}

extension DeviceDataManager: TherapySettingsViewModelDelegate {
    
    func syncBasalRateSchedule(items: [RepeatingScheduleValue<Double>], completion: @escaping (Swift.Result<BasalRateSchedule, Error>) -> Void) {
        pumpManager?.syncBasalRateSchedule(items: items, completion: completion)
    }
    
    func syncDeliveryLimits(deliveryLimits: DeliveryLimits, completion: @escaping (Swift.Result<DeliveryLimits, Error>) -> Void) {
        // FIRST we need to check to make sure if we have to cancel temp basal first
        loopManager.maxTempBasalSavePreflight(unitsPerHour: deliveryLimits.maximumBasalRate?.doubleValue(for: .internationalUnitsPerHour)) { [weak self] error in
            if let error = error {
                completion(.failure(CancelTempBasalFailedError(reason: error)))
            } else if let pumpManager = self?.pumpManager {
                pumpManager.syncDeliveryLimits(limits: deliveryLimits, completion: completion)
            } else {
                completion(.success(deliveryLimits))
            }
        }
    }
    
    func saveCompletion(therapySettings: TherapySettings) {

        loopManager.mutateSettings { settings in
            settings.glucoseTargetRangeSchedule = therapySettings.glucoseTargetRangeSchedule
            settings.preMealTargetRange = therapySettings.correctionRangeOverrides?.preMeal
            settings.legacyWorkoutTargetRange = therapySettings.correctionRangeOverrides?.workout
            settings.suspendThreshold = therapySettings.suspendThreshold
            settings.basalRateSchedule = therapySettings.basalRateSchedule
            settings.maximumBasalRatePerHour = therapySettings.maximumBasalRatePerHour
            settings.maximumBolus = therapySettings.maximumBolus
            settings.defaultRapidActingModel = therapySettings.defaultRapidActingModel
            settings.carbRatioSchedule = therapySettings.carbRatioSchedule
            settings.insulinSensitivitySchedule = therapySettings.insulinSensitivitySchedule
        }
    }
    
    func pumpSupportedIncrements() -> PumpSupportedIncrements? {
        return pumpManager.map {
            PumpSupportedIncrements(basalRates: $0.supportedBasalRates,
                                    bolusVolumes: $0.supportedBolusVolumes,
                                    maximumBolusVolumes: $0.supportedMaximumBolusVolumes,
                                    maximumBasalScheduleEntryCount: $0.maximumBasalScheduleEntryCount)
        }
    }
}

extension DeviceDataManager {
    func addDisplayGlucoseUnitObserver(_ observer: DisplayGlucoseUnitObserver) {
        let queue = DispatchQueue.main
        displayGlucoseUnitObservers.insert(observer, queue: queue)
        queue.async {
            observer.unitDidChange(to: self.displayGlucosePreference.unit)
        }
    }

    func removeDisplayGlucoseUnitObserver(_ observer: DisplayGlucoseUnitObserver) {
        displayGlucoseUnitObservers.removeElement(observer)
    }

    func notifyObserversOfDisplayGlucoseUnitChange(to displayGlucoseUnit: HKUnit) {
        self.displayGlucoseUnitObservers.forEach {
            $0.unitDidChange(to: displayGlucoseUnit)
        }
    }
}

extension DeviceDataManager: DeviceSupportDelegate {
    var availableSupports: [SupportUI] { [cgmManager, pumpManager].compactMap { $0 as? SupportUI } }

    func generateDiagnosticReport(_ completion: @escaping (_ report: String) -> Void) {
        self.loopManager.generateDiagnosticReport { (loopReport) in

            let logDurationHours = 84.0

            self.alertManager.getStoredEntries(startDate: Date() - .hours(logDurationHours)) { (alertReport) in
                self.deviceLog.getLogEntries(startDate: Date() - .hours(logDurationHours)) { (result) in
                    let deviceLogReport: String
                    switch result {
                    case .failure(let error):
                        deviceLogReport = "Error fetching entries: \(error)"
                    case .success(let entries):
                        deviceLogReport = entries.map { "* \($0.timestamp) \($0.managerIdentifier) \($0.deviceIdentifier ?? "") \($0.type) \($0.message)" }.joined(separator: "\n")
                    }

                    let submodulesInfo = BuildDetails.default.submodules
                        .sorted(by: { $0.key < $1.key })
                        .map { key, value in
                            "*   \(key): \(value.branch), \(value.commitSHA)"
                        }
                        .joined(separator: "\n")

                    let report = [
                        "## Build Details",
                        "* appNameAndVersion: \(Bundle.main.localizedNameAndVersion)",
                        "* profileExpiration: \(BuildDetails.default.profileExpirationString)",
                        "* sourceRoot: \(BuildDetails.default.sourceRoot ?? "N/A")",
                        "* buildDateString: \(BuildDetails.default.buildDateString ?? "N/A")",
                        "* xcodeVersion: \(BuildDetails.default.xcodeVersion ?? "N/A")",
                        "* Workspace branch: \(BuildDetails.default.workspaceGitBranch ?? "N/A")",
                        "* Workspace SHA: \(BuildDetails.default.workspaceGitRevision ?? "N/A")",
                        "* Customizations: \(BuildDetails.default.customizations.isEmpty ? "None" : BuildDetails.default.customizations.joined(separator: ", "))",
                        "* Submodule name: branch, SHA",
                        "\(submodulesInfo)",
                        "",
                        "## FeatureFlags",
                        "\(FeatureFlags)",
                        "",
                        alertReport,
                        "",
                        "## DeviceDataManager",
                        "* launchDate: \(self.launchDate)",
                        "* lastError: \(String(describing: self.lastError))",
                        "",
                        "cacheStore: \(String(reflecting: self.cacheStore))",
                        "",
                        self.cgmManager != nil ? String(reflecting: self.cgmManager!) : "cgmManager: nil",
                        "",
                        self.pumpManager != nil ? String(reflecting: self.pumpManager!) : "pumpManager: nil",
                        "",
                        "## Device Communication Log",
                        deviceLogReport,
                        "",
                        String(reflecting: self.watchManager!),
                        "",
                        String(reflecting: self.statusExtensionManager!),
                        "",
                        loopReport,
                        ].joined(separator: "\n")

                    completion(report)
                }
            }
        }
    }
}

extension DeviceDataManager: DeviceStatusProvider {}

extension DeviceDataManager {
    var detectedSystemTimeOffset: TimeInterval { trustedTimeChecker.detectedSystemTimeOffset }
}
