#!/bin/bash
# Host integration test. Real SQLite/WAL events and reader, simulated iOS execution grant.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/linx-realtime.XXXXXX")
trap 'rm -rf "$work"' EXIT
{
  sed '/^final class DeviceDataManager {/,$d' Scripts/linx-refresh-tests/Fixtures.swift
  sed -n '/^final class LinxFileSignals {/,/^}$/p' Loop/Managers/LinxHealthCGMManager.swift
  sed -n '/^private final class LinxMinuteWake:/,/^}$/p' Loop/Managers/DeviceDataManager.swift | sed '/^    private func count(/,/^    }$/c\
    private func count(_ event: String) {}
'
  cat Loop/Managers/LinxDirectDatabaseReader.swift
  cat <<'SWIFT'
let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let reader = LinxDirectDatabaseReader()
let stream = LinxDirectStreamFingerprint(databasePath: "test.db", tableName: "cgm",
    valueColumn: "sgv", timestampColumn: "timestamp", identityColumn: nil, identityValue: nil,
    sensorIdentifierColumn: nil, sensorIdentifierValue: nil)
var db: OpaquePointer?
defer { sqlite3_close(db); try? FileManager.default.removeItem(at: folder) }
precondition(sqlite3_open(folder.appendingPathComponent("test.db").path, &db) == SQLITE_OK)
func write(_ sql: String) { precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
write("PRAGMA journal_mode=WAL; CREATE TABLE cgm (timestamp INTEGER, sgv INTEGER)")
let start = Date()
var delays = [Int]()
var checked = 0
var last = start  // Exclude the fixture row written before the session.
private let wake = LinxMinuteWake { done in
    do {
        let now = Date()
        let rows = try reader.rows(inFolder: folder, selectedStream: stream)
        let result = reader.acceptedReadings(from: reader.inspect(rows: rows), selectedStream: stream, now: now)
        let fresh = result.readings.map(\.date).filter { $0 > last }
        if let latest = fresh.last {
            last = latest
            delays.append(Int(now.timeIntervalSince(latest).rounded()))
            precondition(fresh.count == 1)
        }
        checked += 1
        print("elapsed", Int(now.timeIntervalSince(start).rounded()), "checks", checked, "rows", delays.count)
        fflush(stdout)
        done(!fresh.isEmpty)
    } catch { done(false) }
}
write("INSERT INTO cgm VALUES (\(Int(start.timeIntervalSince1970 - 60) * 1000), 112)")
let files = LinxFileSignals(queue: .main) { wake.signal(.file) }
files.observe(folder: folder, relativePath: "test.db")
UIApplication.shared.applicationState = .background
for seconds in [4,64,124] {
    DispatchQueue.main.asyncAfter(deadline: .now()+Double(seconds)) {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        write("INSERT INTO cgm VALUES (\(ms), 112)")
    }
}
RunLoop.main.run(until: start.addingTimeInterval(133))
files.stop()
wake.stop()
precondition(checked >= 3 && delays.count == 3 && delays.allSatisfy { (0...10).contains($0) })
precondition(UIApplication.opened == UIApplication.closed)
print("PASS SQLite, file events only, no duplicates, delays in seconds", delays)
SWIFT
} > "$work/main.swift"
xcrun swiftc -module-cache-path "$work/cache" "$work/main.swift" -o "$work/check"
"$work/check"
