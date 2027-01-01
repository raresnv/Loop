import SQLite3
var failed = 0
func check(_ name: String, expected: Int = 0, times: Int = 1, _ configure: (DeviceDataManager) -> Void) {
    let sut = DeviceDataManager()
    configure(sut)
    for _ in 0..<times { sut.refresh() }
    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    let pass = sut.loopManager.runs == expected && sut.finishes == times
    print(pass ? "PASS" : "FAIL", name, "runs", sut.loopManager.runs, "finishes", sut.finishes)
    if !pass { failed += 1 }
}
check("new LinX reading with virtual pump", expected: 1) { _ in }
check("several samples, one refresh", expected: 1) {
    $0.linx.result = .newData([Sample(date: Date()), Sample(date: Date(timeIntervalSinceNow: -1800))])
}
check("no readings") { $0.linx.result = .noData }
check("empty batch") { $0.linx.result = .newData([]) }
check("reader error") { $0.linx.result = .error(StubError()) }
check("duplicate at store") { $0.loopManager.duplicate = true }
check("failed store") { $0.loopManager.failed = true }
check("stale") { $0.linx.result = .newData([Sample(date: Date(timeIntervalSinceNow: -901))]) }
check("future") { $0.linx.result = .newData([Sample(date: Date(timeIntervalSinceNow: 60))]) }
check("physical pump") { $0.pumpManager = Pump() }
check("no pump") { $0.pumpManager = nil }
check("not onboarded") { $0.mock.isOnboarded = false }
check("Health mode") { $0.linx.directDatabaseBackgroundRefreshEnabled = false }
check("different CGM") { $0.cgmManager = CGMManager() }
check("crash recovery") { $0.pendingCrashRecovery = true }
check("recent completion") { $0.loopManager.lastLoopCompleted = Date(timeIntervalSinceNow: -240) }
check("after cadence", expected: 1) { $0.loopManager.lastLoopCompleted = Date(timeIntervalSinceNow: -300) }
check("overlapping refreshes", expected: 1, times: 3) { _ in }
check("startup and importer", expected: 1) { $0.normalRefresh() }
check("pump replaced during sync") { sut in sut.mock.beforeSync = { [weak sut] in sut?.pumpManager = Pump() } }
check("CGM replaced during sync") { sut in sut.mock.beforeSync = { [weak sut] in sut?.cgmManager = CGMManager() } }

// Fire the production foreground timer explicitly. No wall-clock waits for its 60s interval.
func timerCheck(_ name: String, active: Bool, physical: Bool, expected: Int) {
    let sut = DeviceDataManager()
    UIApplication.shared.applicationState = active ? .active : .background
    if physical { sut.pumpManager = Pump() }
    sut.setUpTimer()
    let timer = sut.linxForegroundTimer
    sut.setUpTimer()
    let sameTimer = timer === sut.linxForegroundTimer
    timer?.fire()
    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    let pass = sameTimer && (physical ? timer == nil : timer?.timeInterval == 60)
        && sut.linx.fetches == expected && sut.loopManager.runs == expected
    sut.pumpManager = nil
    sut.setUpTimer()
    let stopped = sut.linxForegroundTimer == nil && timer?.isValid != true
    print(pass && stopped ? "PASS" : "FAIL", name)
    if !pass || !stopped { failed += 1 }
}
timerCheck("single active foreground timer and cleanup", active: true, physical: false, expected: 1)
timerCheck("timer uses granted execution in background", active: false, physical: false, expected: 1)
timerCheck("no timer for physical pump", active: true, physical: true, expected: 0)
func verify(_ label:String, _ success: Bool) {
    print(success ? "PASS" : "FAIL", label)
    if !success { failed += 1 }
}
func drain(_ seconds: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
func awaitEvent(_ seconds: TimeInterval, _ ready: () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !ready() && Date() < end { drain(0.03) }
    drain()
}
UIApplication.shared.applicationState = .background
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let central = CBCentralManager.current!
    let wake = central.delegate as! LinxMinuteWake
    central.state = .poweredOff
    wake.centralManagerDidUpdateState(central)
    verify("Bluetooth unavailable", !central.isScanning)
    central.state = .poweredOn
    wake.centralManagerDidUpdateState(central)
    wake.centralManagerDidUpdateState(central)
    verify("one passive CGM scan", central.isScanning && central.services == ["181F"] && central.scans == 1)
    for _ in 0..<12 { wake.centralManager(central, didDiscover: CBPeripheral(), advertisementData: [:], rssi: 0) }
    awaitEvent(3.0) { sut.loopManager.runs > 0 }
    verify("locked radio burst one read", sut.linx.fetches == 1 && sut.loopManager.runs == 1)
    sut.linxGlucoseImport.directWake?()
    wake.signal(.timer)
    drain()
    verify("coalesce health and timer", sut.linx.fetches == 1)
    sut.pumpManager = Pump()
    sut.setUpTimer()
    wake.signal(.bluetooth)
    verify("stop on actual pump", !central.isScanning && sut.linxGlucoseImport.directWake == nil)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    sut.linx.result = .noData
    sut.radio()
    awaitEvent(3.0) { sut.linx.fetches > 0 }
    verify("no invented reading before LinX commit", sut.linx.fetches == 1 && sut.loopManager.runs == 0)
    sut.linx.result = .newData([Sample(date: Date())])
    awaitEvent(5.5) { sut.loopManager.runs > 0 }
    verify("one retry after LinX commit", sut.linx.fetches == 2 && sut.loopManager.runs == 1)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    sut.radio()
    UIApplication.expire?()
    UIApplication.expire?()
    drain(2.1)
    verify("expiration cancels deferred reads", sut.linx.fetches == 0)
    sut.linxGlucoseImport.directWake?()
    drain()
    verify("health signal only prompts direct reader", sut.linx.fetches == 1)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    sut.radio()
    sut.cgmManager = CGMManager()
    sut.setUpTimer()
    drain(2.1)
    verify("changed CGM cancels queued reading", sut.linx.fetches == 0)
}
do {
    let sut = DeviceDataManager()
    sut.linx.directDatabaseBackgroundRefreshEnabled = false
    sut.setUpTimer()
    verify("Health-only mode has no scanner", sut.linxGlucoseImport.directWake == nil && sut.linxForegroundTimer == nil)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    sut.uploadGroup.enter()
    sut.linxGlucoseImport.directWake?()
    drain()
    verify("grant covers upload", UIApplication.opened == UIApplication.closed + 1)
    sut.uploadGroup.leave()
    drain()
    verify("all grants closed once", UIApplication.opened == UIApplication.closed)
}

do {
    let sut = DeviceDataManager()
    UIApplication.live = true
    sut.setUpTimer()
    let central = CBCentralManager.current!
    let wake = central.delegate as! LinxMinuteWake
    wake.centralManagerDidUpdateState(central)
    verify("active Live Activity supports manufacturer discovery", central.services.isEmpty && central.isScanning)
    verify("exclude unrelated devices", !LinxMinuteWake.matchesCGM(["name":"Other", "manufacturer":Data([89,0])]))
    verify("CGM service with no name", LinxMinuteWake.matchesCGM(["services":[CBUUID(string:"181F")]]))
    verify("LinX advertising without service list", LinxMinuteWake.matchesCGM(["name":"LinX"]))
    verify("manufacturer-only advertisement", LinxMinuteWake.matchesCGM(["manufacturer":Data([89,0]+Array(repeating:1,count:12))]))
    wake.centralManager(central, connectionEventDidOccur: .peerDisconnected, for: CBPeripheral())
    wake.centralManager(central, didDiscover: CBPeripheral(), advertisementData: ["name":"Other"], rssi: 0)
    drain()
    verify("ignore unrelated signals", sut.linx.fetches == 0 && UIApplication.opened == UIApplication.closed)
    wake.centralManager(central, connectionEventDidOccur: .peerConnected, for: CBPeripheral())
    awaitEvent(3.0) { sut.linx.fetches > 0 }
    verify("connection notification wakes direct reader", sut.linx.fetches == 1)
    UIApplication.live = false
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    verify("back to service scan", central.services == ["181F"])
}
do {
    let sut = DeviceDataManager()
    UIApplication.live = true
    sut.latestGlucose = Sample(date: Date(timeIntervalSinceNow: -47))
    sut.setUpTimer()
    let central = CBCentralManager.current!
    let wake = central.delegate as! LinxMinuteWake
    wake.centralManagerDidUpdateState(central)
    let delay = sut.linxForegroundTimer!.fireDate.timeIntervalSinceNow
    verify("poll aligned with stored minute", delay > 15 && delay <= 17.1)
    func resumeScan() { wake.centralManager(central, didDiscover: CBPeripheral(), advertisementData: [:], rssi: 0) }
    wake.scheduleCheck(at: .distantPast)
    resumeScan()
    drain()
    verify("due folder check needs no connected Bluetooth CGM", sut.linx.fetches == 1)
    central.connected = true
    for _ in 0..<20 { resumeScan() }
    drain()
    verify("one folder check per deadline across scan bursts", sut.linx.fetches == 1 && sut.loopManager.runs == 1)
    UIApplication.live = false
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let wake = CBCentralManager.current!.delegate as! LinxMinuteWake
    sut.linx.result = .noData
    wake.signal(.timer)
    awaitEvent(0.5) { sut.linx.fetches == 1 }
    sut.linx.result = .newData([Sample(date: Date())])
    awaitEvent(5.5) { sut.loopManager.runs > 0 }
    verify("late LinX database commit after timer", sut.linx.fetches == 2 && sut.loopManager.runs == 1)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    sut.latestGlucose = Sample(date: Date())
    sut.refreshLinxForWatchIfNeeded()
    drain()
    verify("watch does not reread fresh sample", sut.linx.fetches == 0)
    sut.latestGlucose = Sample(date: Date(timeIntervalSinceNow: -90))
    for _ in 0..<4 { sut.refreshLinxForWatchIfNeeded() }
    drain()
    verify("watch prompts one overdue folder read", sut.linx.fetches == 1)
    sut.pumpManager = Pump()
    sut.refreshLinxForWatchIfNeeded()
    drain()
    verify("no watch refresh on physical pump", sut.linx.fetches == 1)
}
for age in [61.0, 62.5, 65.0, 125.0, 195.0] {
    let sut = DeviceDataManager()
    sut.latestGlucose = Sample(date: Date(timeIntervalSinceNow: -age))
    sut.setUpTimer()
    let delay = sut.linxForegroundTimer!.fireDate.timeIntervalSinceNow
    verify("overdue minute checked promptly at age \(age)", delay > 0 && delay <= 3.1)
    sut.pumpManager = nil
    sut.setUpTimer()
}
do {
    UIApplication.shared.applicationState = .active
    let sut = DeviceDataManager()
    sut.setUpTimer()
    sut.linx.result = .noData
    sut.linxForegroundTimer?.fire()
    drain()
    sut.linx.result = .newData([Sample(date: Date())])
    awaitEvent(5.5) { sut.loopManager.runs > 0 }
    verify("foreground timer retries a late database commit", sut.linx.fetches == 2 && sut.loopManager.runs == 1)
}
do {
    UIApplication.shared.applicationState = .background
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let wake = CBCentralManager.current!.delegate as! LinxMinuteWake
    sut.uploadGroup.enter()
    sut.linxGlucoseImport.directWake?()
    drain()
    wake.scheduleCheck(at: .distantPast)
    for _ in 0..<4 { sut.linxForegroundTimer?.fire() }
    drain()
    verify("never overlap folder reads while uploading", sut.linx.fetches == 1)
    sut.uploadGroup.leave()
    drain()
    verify("one pending minute after an upload", sut.linx.fetches == 2 && sut.loopManager.runs == 1)
    verify("no leaked background grant", UIApplication.opened == UIApplication.closed)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let wake = CBCentralManager.current!.delegate as! LinxMinuteWake
    sut.uploadGroup.enter()
    sut.linxGlucoseImport.directWake?()
    drain()
    wake.scheduleCheck(at: .distantPast)
    sut.linxForegroundTimer?.fire()
    sut.pumpManager = Pump()
    sut.setUpTimer()
    sut.uploadGroup.leave()
    drain()
    verify("pending minute cancelled after pump change", sut.linx.fetches == 1 && UIApplication.opened == UIApplication.closed)
}
do {
    let sut = DeviceDataManager()
    sut.linx.result = .noData
    sut.setUpTimer()
    let wake = CBCentralManager.current!.delegate as! LinxMinuteWake
    wake.signal(.file)
    awaitEvent(1.5) { sut.linx.fetches == 1 }
    sut.linx.result = .newData([Sample(date: Date())])
    wake.signal(.file)
    awaitEvent(0.9) { sut.loopManager.runs == 1 }
    verify("commit supersedes 4s retry", sut.loopManager.runs == 1)
    awaitEvent(5) { sut.loopManager.runs == 1 }
    verify("WAL commit coalesced with retry", sut.linx.fetches == 2 && sut.loopManager.runs == 1)
    wake.signal(.file)
    awaitEvent(1.5) { sut.linx.fetches == 3 }
    verify("distinct file commit is not suppressed for 30 seconds", sut.linx.fetches == 3)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let wake = CBCentralManager.current!.delegate as! LinxMinuteWake
    sut.uploadGroup.enter()
    wake.signal(.timer)
    drain()
    wake.signal(.file)
    wake.signal(.file)
    sut.uploadGroup.leave()
    awaitEvent(1.5) { sut.linx.fetches == 2 }
    verify("coalesce two writes during upload into one follow-up", sut.linx.fetches == 2)
}
do {
    UIApplication.shared.applicationState = .active
    let sut = DeviceDataManager()
    sut.setUpTimer()
    sut.linxGlucoseImport.directWake?()
    drain()
    verify("foreground Health change checks selected file", sut.linx.fetches == 1)
    sut.linxGlucoseImport.directWake?()
    drain()
    verify("ignore immediate Health echo after save", sut.linx.fetches == 1)
    UIApplication.shared.applicationState = .background
}
do {
    let sut = DeviceDataManager()
    sut.linx.result = .noData
    sut.setUpTimer()
    let wake = CBCentralManager.current!.delegate as! LinxMinuteWake
    wake.signal(.timer)
    drain()
    sut.linx.result = .newData([Sample(date: Date())])
    sut.linxGlucoseImport.directWake?()
    awaitEvent(0.9) { sut.loopManager.runs == 1 }
    verify("Health prompts pending retry immediately", sut.linx.fetches == 2 && sut.loopManager.runs == 1)
    drain(4.1)
    verify("stale retry cannot start a second read", sut.linx.fetches == 2 && UIApplication.opened == UIApplication.closed)
}
do {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var database: OpaquePointer?
    let path = root.appendingPathComponent("selected.db")
    precondition(sqlite3_open(path.path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    func execute(_ sql: String) {
        precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }
    execute("CREATE TABLE cgm (timestamp INTEGER)")
    var changes = 0
    let observer = LinxFileSignals(queue: .main) { changes += 1 }
    observer.observe(folder: root, relativePath: "selected.db")
    try Data([0]).write(to: root.appendingPathComponent("different.db"))
    drain()
    verify("ignore writes to other database", changes == 0)
    execute("INSERT INTO cgm VALUES (1)")
    awaitEvent(1) { changes > 0 }
    verify("SQLite commit triggers file event", changes > 0)
    execute("PRAGMA journal_mode=WAL; INSERT INTO cgm VALUES (2)")
    drain(0.3)
    let before = changes
    execute("INSERT INTO cgm VALUES (3)")
    awaitEvent(1) { changes > before }
    verify("WAL created after observation and next commit detected", changes > before)
    observer.stop()
    let stopped = changes
    execute("INSERT INTO cgm VALUES (4)")
    drain()
    verify("stop detaches files", stopped == changes)
}
#if LINX_F003_WAKE
do {
    UIApplication.shared.applicationState = .background
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let central = CBCentralManager.current!
    let wake = central.delegate as! LinxMinuteWake
    let sensor = CBPeripheral("LinX synthetic")
    for peers in [[], [CBPeripheral()], [CBPeripheral("Other")], [sensor, CBPeripheral("AiDEX")]] {
        central.peers = peers
        wake.centralManagerDidUpdateState(central)
    }
    verify("never connect to unrecognized or ambiguous peripherals", central.requests.isEmpty)
    central.peers = [sensor]
    wake.centralManagerDidUpdateState(central)
    wake.centralManagerDidUpdateState(central)
    verify("one local connection for existing LinX", central.requests.count == 1 && central.requests.first === sensor)
    wake.centralManager(central, didConnect: sensor)
    verify("CGM service only", sensor.requested.map(\.string) == ["181F"])
    let service = CBService()
    sensor.services = [service]
    wake.peripheral(sensor, didDiscoverServices: nil)
    verify("measurement characteristic only", sensor.requested.map(\.string) == ["F003"])
    let measurement = CBCharacteristic("F003")
    let control = CBCharacteristic("2AAC")
    service.characteristics = [control, CBCharacteristic("2AA7"), CBCharacteristic("F002"), measurement]
    wake.peripheral(sensor, didDiscoverCharacteristicsFor: service, error: nil)
    verify("no notification requests to control points", sensor.enabled.count == 1 && sensor.enabled.first === measurement)
    measurement.isNotifying = true
    wake.peripheral(sensor, didUpdateNotificationStateFor: measurement, error: nil)
    wake.peripheral(sensor, didUpdateValueFor: control, error: nil)
    wake.peripheral(CBPeripheral("LinX"), didUpdateValueFor: measurement, error: nil)
    wake.peripheral(sensor, didUpdateValueFor: measurement, error: StubError())
    drain()
    verify("reject unrelated or failed callbacks", UIApplication.opened == UIApplication.closed && sut.linx.fetches == 0)
    for _ in 0..<4 { wake.peripheral(sensor, didUpdateValueFor: measurement, error: nil) }
    awaitEvent(3.0) { sut.linx.fetches > 0 }
    verify("measurement burst triggers one SQLite refresh", sut.linx.fetches == 1 && sut.loopManager.runs == 1)
    sut.pumpManager = Pump()
    sut.setUpTimer()
    verify("switching away releases local connection", central.releases == 1 && sensor.delegate == nil)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let central = CBCentralManager.current!
    let wake = central.delegate as! LinxMinuteWake
    let sensor = CBPeripheral("AiDex")
    central.peers = [sensor]
    wake.centralManagerDidUpdateState(central)
    wake.centralManager(central, didConnect: sensor)
    let service = CBService()
    sensor.services = [service]
    wake.peripheral(sensor, didDiscoverServices: nil)
    service.characteristics = [CBCharacteristic("F003", .write)]
    wake.peripheral(sensor, didDiscoverCharacteristicsFor: service, error: nil)
    wake.centralManagerDidUpdateState(central)
    verify("unsupported sensor released without reconnect loop", sensor.enabled.isEmpty && central.releases == 1 && central.requests.count == 1)
}
do {
    let sut = DeviceDataManager()
    sut.setUpTimer()
    let central = CBCentralManager.current!
    let wake = central.delegate as! LinxMinuteWake
    let sensor = CBPeripheral("LinX")
    central.peers = [sensor]
    wake.centralManagerDidUpdateState(central)
    wake.centralManager(central, didConnect: sensor)
    let service = CBService()
    sensor.services = [service]
    wake.peripheral(sensor, didDiscoverServices: nil)
    let characteristic = CBCharacteristic("F003")
    service.characteristics = [characteristic]
    wake.peripheral(sensor, didDiscoverCharacteristicsFor: service, error: nil)
    characteristic.isNotifying = true
    wake.peripheral(sensor, didUpdateNotificationStateFor: characteristic, error: nil)
    let now = ProcessInfo.processInfo.systemUptime
    wake.checkSensorProgress(at: now + 90)
    verify("one late reading allowed", central.releases == 0)
    wake.checkSensorProgress(at: now + 152)
    wake.centralManagerDidUpdateState(central)
    wake.peripheral(sensor, didUpdateValueFor: characteristic, error: nil)
    drain()
    verify("stalled source releases and stays detached", central.releases == 1 && central.requests.count == 1 && sut.linx.fetches == 0)
}
#endif
exit(failed == 0 ? 0 : 1)
