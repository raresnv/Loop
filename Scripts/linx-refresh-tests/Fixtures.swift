import Foundation

extension TimeInterval {
    static func minutes(_ n: Double) -> Double { n * 60 }
}
enum LoopCoreConstants { static let inputDataRecencyInterval: Double = 900 }
struct Sample {
    let date: Date
    var startDate: Date { date }
    let wasUserEntered = false, isDisplayOnly = false
    var quantity: Sample { self }
    enum Unit { case milligramsPerDeciliter }
    func doubleValue(for unit: Unit) -> Double { 0 }
}
struct StubError: Error {}
final class Locked<T> { var value: T; init(_ initial: T) { value = initial } }
enum CGMReadingResult { case newData([Sample]), noData, error(Error), unreliableData }
class CGMManager {}
final class LinxHealthCGMManager: CGMManager {
    var directDatabaseBackgroundRefreshEnabled = true
    var fetches = 0
    var result = CGMReadingResult.newData([Sample(date: Date())])
    static func alreadyImportedFromHealth(_ values: [Sample]) -> Bool { false }
    func fetchDirectIfNeeded(didRead: (() -> Void)?, completion: (CGMReadingResult) -> Void) {
        if case .error = result {} else { didRead?() }
        fetchNewDataIfNeeded(completion)
    }
    func fetchNewDataIfNeeded(_ f: (CGMReadingResult) -> Void) { fetches += 1; f(result) }
}
class Pump {
    var isOnboarded = true
    var syncs = 0
    var beforeSync: (() -> Void)?
    func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        syncs += 1
        beforeSync?()
        completion?(Date())
    }
}
final class MockPumpManager: Pump {}
final class Engine {
    var lastLoopCompleted: Date?
    var runs = 0
    var duplicate = false, failed = false
    func loop(completion: (() -> Void)? = nil) { runs += 1; completion?() }
    func addGlucoseSamples(_ v: [Sample], completion: (Result<[Sample],Error>) -> Void) {
        completion(failed ? .failure(StubError()) : .success(duplicate ? [] : v))
    }
    func receivedUnreliableCGMReading() {}
}
struct UrgentLowGlucoseNotifier {
    static let shared = Self()
    func update(milligramsPerDeciliter: Double, date: Date, muted: Bool) {}
}
final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    var applicationState = State.active
}
typealias UIBackgroundTaskIdentifier = Int
extension Int { static let invalid = -1 }
protocol CBCentralManagerDelegate: AnyObject {}
let CBCentralManagerOptionShowPowerAlertKey = "alert", CBCentralManagerScanOptionAllowDuplicatesKey = "duplicates"
struct GlucoseActivityAttributes {}
struct Activity<T> {
    enum State { case active }
    var activityState: State { .active }
    static var activities: [Activity<T>] { UIApplication.live ? [Activity<T>()] : [] }
}
enum CBConnectionEvent { case peerConnected, peerDisconnected }
enum CBConnectionEventMatchingOption { case serviceUUIDs }
let CBAdvertisementDataServiceUUIDsKey = "services", CBAdvertisementDataServiceDataKey = "serviceData"
let CBAdvertisementDataLocalNameKey = "name", CBAdvertisementDataManufacturerDataKey = "manufacturer"
struct CBUUID: Hashable { let string: String }
protocol CBPeripheralDelegate: AnyObject {}
final class CBCharacteristic {
    let uuid: CBUUID
    enum Property { case notify, write }
    let properties: Set<Property>
    var isNotifying = false
    init(_ uuid: String, _ property: Property = .notify) { self.uuid = CBUUID(string: uuid); properties = [property] }
}
final class CBService {
    let uuid = CBUUID(string: "181F")
    var characteristics: [CBCharacteristic]?
}
final class CBPeripheral {
    let name: String?
    weak var delegate: CBPeripheralDelegate?
    var services: [CBService]?
    var enabled: [CBCharacteristic] = []
    var requested: [CBUUID] = []
    init(_ name: String? = nil) { self.name = name }
    func discoverServices(_ services: [CBUUID]) { requested = services }
    func discoverCharacteristics(_ characteristics: [CBUUID], for service: CBService) { requested = characteristics }
    func setNotifyValue(_ value: Bool, for characteristic: CBCharacteristic) { if value { enabled.append(characteristic) } }
}
final class CBCentralManager {
    static weak var current: CBCentralManager?
    weak var delegate: CBCentralManagerDelegate?
    enum State { case poweredOn, poweredOff }
    var state = State.poweredOn
    var isScanning = false, scans = 0
    var services: [String] = []
    init(delegate: CBCentralManagerDelegate, queue: DispatchQueue, options: [String:Bool]) {
        self.delegate = delegate
        Self.current = self
    }
    func registerForConnectionEvents(options: [CBConnectionEventMatchingOption: Any]) {}
    var peers: [CBPeripheral] = []
    var requests: [CBPeripheral] = []
    var releases = 0
    func connect(_ p: CBPeripheral, options: [String:Any]?) { requests.append(p) }
    func cancelPeripheralConnection(_ p: CBPeripheral) { releases += 1 }
    var connected = false
    func retrieveConnectedPeripherals(withServices: [CBUUID]) -> [CBPeripheral] { connected ? [CBPeripheral()] : peers }
    func scanForPeripherals(withServices: [CBUUID]?, options: [String:Bool]) {
        services = (withServices ?? []).map { $0.string }
        isScanning = options["duplicates"] == true
        scans += 1
    }
    func stopScan() { isScanning = false }
}
extension UIApplication {
    static var live = false
    static let didBecomeActiveNotification = Notification.Name("active")
    static let didEnterBackgroundNotification = Notification.Name("background")
    static var opened = 0, closed = 0
    static var expire: (() -> Void)?
    func beginBackgroundTask(withName: String, expirationHandler: @escaping () -> Void) -> Int {
        Self.opened += 1
        Self.expire = expirationHandler
        return Self.opened
    }
    func endBackgroundTask(_ id: Int) { Self.closed += 1 }
}
final class ImportStub { var directWake: (() -> Void)? }

extension LinxHealthCGMManager {
    func observeDirectFiles(_ wake: (() -> Void)?) {}
}
final class DeviceDataManager {
    let linxGlucoseImport = ImportStub()
    private var linxMinuteWake: LinxMinuteWake?
    var remoteDataServicesManager: DeviceDataManager { self }
    var glucoseStore: DeviceDataManager { self }
    var latestGlucose: Sample?
    let uploadGroup = DispatchGroup()
    func radio() { linxMinuteWake?.signal(.bluetooth) }
    var linxForegroundTimer: Timer?
    func setUpTimer() { updateLinxForegroundTimer() }
    let linx = LinxHealthCGMManager(), mock = MockPumpManager()
    lazy var cgmManager: CGMManager? = linx
    lazy var pumpManager: Pump? = mock
    var pendingCrashRecovery = false
    let loopManager = Engine()
    var crashRecoveryManager: DeviceDataManager { self }
    var log: DeviceDataManager { self }
    func `default`(_ s: String) {}
    var analyticsServicesManager: DeviceDataManager { self }
    var alertManager: DeviceDataManager { self }
    var alertMuter: DeviceDataManager { self }
    var cgmStalenessMonitor: DeviceDataManager { self }
    func shouldMuteAlert() -> Bool { false }
    func cgmGlucoseSamplesAvailable(_ values: [Sample]) {}
    func didStoreGlucose(_ values: [Sample]) {}
    func setLastError(error: Error) {}
    func updatePumpManagerBLEHeartbeatPreference() {}
    var finishes = 0
    func refresh() { refreshLinxData(completion: { _ in self.finishes += 1 }) }
    func normalRefresh() { checkPumpDataAndLoop() }
