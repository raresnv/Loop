import Foundation

let encoder = JSONEncoder()
let now = Date(timeIntervalSinceReferenceDate: 820_000_000)
var failures = 0

func check(history: Int, forecast: Int, ranges: Int, mmol: Bool) throws {
    let attributes = GlucoseActivityAttributes(mode: .large, addPredictiveLine: forecast > 0, useLimits: true, upperLimitChartMmol: 10, lowerLimitChartMmol: 4, upperLimitChartMg: 180, lowerLimitChartMg: 72)
    let scale = mmol ? 18.01559 : 1.0
    let points = (0..<history).map { i in
        GlucoseSampleAttributes(x: now.addingTimeInterval(Double(i-history+1) * 60), y: Double(90 + i % 30) / scale)
    }
    let prediction = (0..<forecast).map { (112.0 + 5.0 * sin(Double($0))) / scale }
    let targets = (0..<ranges).map { i in
        GlucoseRangeValue(id: UUID(), minValue: 95 / scale, maxValue: 105 / scale, startDate: now.addingTimeInterval(Double(i)*900), endDate: now.addingTimeInterval(Double(i+1)*900))
    }
    let original = GlucoseActivityAttributes.ContentState(
        date: now, ended: false, preset: nil, glucoseRanges: targets,
        currentGlucose: points.last!.y, eventualGlucose: prediction.last,
        trendType: .flat, delta: "+1", isMmol: mmol, isCloseLoop: true, lastCompleted: now,
        bottomRow: [.currentBg(label: "Current BG", value: "100", trend: .flat),
                    .generic(label: "IOB", value: "1.3", unit: "U"),
                    .generic(label: "COB", value: "10", unit: "g"),
                    .generic(label: "at", value: "12:30", unit: "")],
        glucoseSamples: points, predicatedGlucose: prediction,
        predicatedStartDate: now, predicatedInterval: 300, yAxisMarks: [40,80,120,160,200])
    let output = try attributes.fittingContent(original)
    let size = try encoder.encode(attributes).count + encoder.encode(output).count
    print("history=\(history) forecast=\(forecast) ranges=\(ranges) mmol=\(mmol) bytes=\(size)")
    if size > 3800 { failures += 1 }
    precondition(output.date == now && !output.ended && output.currentGlucose == original.currentGlucose)
    precondition(output.bottomRow == original.bottomRow && output.eventualGlucose == original.eventualGlucose)
    precondition(output.glucoseSamples.first == points.first && output.glucoseSamples.last == points.last)
    precondition(output.glucoseSamples.map(\.y).min() == points.map(\.y).min())
    precondition(output.glucoseSamples.map(\.y).max() == points.map(\.y).max())
    precondition(output.glucoseSamples.allSatisfy(points.contains))
    precondition(zip(output.glucoseSamples, output.glucoseSamples.dropFirst()).allSatisfy { $0.x < $1.x })
    precondition(prediction.starts(with: output.predicatedGlucose))
    if forecast == 71 { precondition(output.predicatedGlucose.count >= 48) }
    if history <= 25 { precondition(output == original) }
    let decoded = try JSONDecoder().decode(GlucoseActivityAttributes.ContentState.self, from: encoder.encode(output))
    precondition(decoded == output)
}
for mmol in [false, true] {
    try check(history: 1, forecast: 0, ranges: 0, mmol: mmol)
    try check(history: 25, forecast: 71, ranges: 1, mmol: mmol)
    try check(history: 121, forecast: 71, ranges: 1, mmol: mmol)
    try check(history: 361, forecast: 0, ranges: 3, mmol: mmol)
    try check(history: 121, forecast: 71, ranges: 12, mmol: mmol)
}
exit(failures == 0 ? 0 : 1)
