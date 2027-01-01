#!/bin/bash
# Host test with synthetic SQLite rows. Exercise the real momentum math with mg/dL-only unit stand-ins.
set -euo pipefail
cd "$(dirname "$0")/.."
v=$(mktemp -d "${TMPDIR:-/tmp}/linx-momentum.XXXXXX")
trap 'rm -rf "$v"' EXIT
{
cat Loop/Managers/LinxDirectDatabaseReader.swift
cat <<'SWIFT'
import Foundation
extension TimeInterval {
    static func minutes(_ n: Double) -> Double { n*60 }
    init(minutes: Double) { self = minutes*60 }
    init(hours: Double) { self = hours*3600 }
}
extension Date {
    func dateFlooredToTimeInterval(_ s: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: floor(timeIntervalSinceReferenceDate / s) * s) }
    func dateCeiledToTimeInterval(_ s: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: ceil(timeIntervalSinceReferenceDate / s) * s) }
}
struct HKUnit {
    var seconds: Double = 1
    static let milligramsPerDeciliter = HKUnit()
    static func second() -> HKUnit { HKUnit() }
    static func minute() -> HKUnit { HKUnit(seconds: 60) }
    func unitDivided(by other: HKUnit) -> HKUnit { other }
}
struct HKQuantity {
    let unit: HKUnit
    let doubleValue: Double
    func doubleValue(for target: HKUnit) -> Double { doubleValue * target.seconds / unit.seconds }
}
protocol TimelineValue { var startDate: Date { get }; var endDate: Date { get } }
protocol GlucoseValue: TimelineValue { var quantity: HKQuantity { get } }
protocol GlucoseSampleValue: GlucoseValue {var isDisplayOnly: Bool {get}; var provenanceIdentifier:String {get} }
struct Point: GlucoseSampleValue {
    let startDate: Date
    let quantity: HKQuantity
    var endDate: Date { startDate }
    let isDisplayOnly = false
    let provenanceIdentifier = "synthetic"
}
typealias PredictedGlucoseValue = Point
typealias GlucoseEffect = Point
SWIFT
sed -n '/^public enum LoopMath {/,/^}$/p' ../LoopKit/LoopKit/LoopMath.swift | sed 's/public //g'
sed -n '/^public struct GlucoseMath {/,/^    \/\/\/ Calculates a timeline of effect velocity/{ /Calculates a timeline of effect velocity/!p; }' ../LoopKit/LoopKit/GlucoseKit/GlucoseMath.swift | sed 's/public //g'
echo '}'
cat <<'SWIFT'
let reader = LinxDirectDatabaseReader()
let base = 1_779_612_141.0
let now = Date(timeIntervalSince1970: base + 15)
let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
var db: OpaquePointer?
defer { sqlite3_close(db);try? FileManager.default.removeItem(at: folder) }
precondition(sqlite3_open(folder.appendingPathComponent("test.db").path,&db)==SQLITE_OK)
func write(_ s:String){ precondition(sqlite3_exec(db,s,nil,nil,nil)==SQLITE_OK) }
write("PRAGMA journal_mode=WAL;CREATE TABLE cgm (createTime REAL,time INTEGER,sgv INTEGER); BEGIN")
for i in 0..<24 {
    let offset = i == 23 ? 0.489 : 0.001 + Double(i)*0.00006
    write("INSERT INTO cgm VALUES (\(base+offset),\(Int(base)-2-60*(23-i)),\(140-i))")
}
write("COMMIT")
func get(_ date:Date) throws -> [Point] {
    let ins=reader.inspect(rows:try reader.rows(inFolder:folder))
    return reader.acceptedReadings(from:ins,selectedStream:ins.streams.first,now:date).readings.map {
        Point(startDate:$0.date,quantity:HKQuantity(unit:.milligramsPerDeciliter,doubleValue:Double($0.mgdl)))
    }
}
let samples=try get(now)
precondition(samples.count == 24)
for (a,b) in zip(samples,samples.dropFirst()) { precondition(b.startDate.timeIntervalSince(a.startDate) == 60) }
let window = samples.filter { now.timeIntervalSince($0.startDate) <= GlucoseMath.momentumDataInterval }
let momentum = window.linearMomentumEffect()
precondition(!momentum.isEmpty)
let curve = LoopMath.predictGlucose(startingAt:window.last!, momentum:momentum, effects:[[GlucoseEffect]]())
precondition(curve.count > 1 && curve.allSatisfy { (95...117).contains($0.quantity.doubleValue) })
print("PASS 24 separate measurements in a 488 ms write burst, correct minute spacing and bounded synthetic momentum")
SWIFT
} > "$v/main.swift"
xcrun swiftc -module-cache-path "$v/cache" "$v/main.swift" -o "$v/compare"
"$v/compare"
