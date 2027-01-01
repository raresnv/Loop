//
//  LiveActivityAttributes.swift
//  LoopUI
//
//  Created by Bastiaan Verhaar on 23/06/2024.
//  Copyright © 2024 LoopKit Authors. All rights reserved.
//

import ActivityKit
import Foundation
import LoopKit
import LoopCore

public struct GlucoseActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        // Meta data
        public let date: Date
        public let ended: Bool
        public fileprivate(set) var preset: Preset?
        public fileprivate(set) var glucoseRanges: [GlucoseRangeValue]
        
        // Dynamic island data
        public let currentGlucose: Double
        public let eventualGlucose: Double?
        public let trendType: GlucoseTrend?
        public let delta: String
        public let isMmol: Bool
        
        // Loop circle
        public let isCloseLoop: Bool
        public let lastCompleted: Date?
        
        // Bottom row
        public let bottomRow: [BottomRowItem]
        
        // Chart view
        public fileprivate(set) var glucoseSamples: [GlucoseSampleAttributes]
        public fileprivate(set) var predicatedGlucose: [Double]
        public let predicatedStartDate: Date?
        public let predicatedInterval: TimeInterval?
        public let yAxisMarks: [Double]
    }
    
    public let mode: LiveActivityMode
    public let addPredictiveLine: Bool
    public let useLimits: Bool
    public let upperLimitChartMmol: Double
    public let lowerLimitChartMmol: Double
    public let upperLimitChartMg: Double
    public let lowerLimitChartMg: Double
}

public struct Preset: Codable, Hashable {
    public let title: String
    public let startDate: Date
    public let endDate: Date
    public let minValue: Double
    public let maxValue: Double
}

public struct GlucoseRangeValue: Identifiable, Codable, Hashable {
    public let id: UUID
    public let minValue: Double
    public let maxValue: Double
    public let startDate: Date
    public let endDate: Date
    public let isOverride: Bool

    public init(id: UUID, minValue: Double, maxValue: Double, startDate: Date, endDate: Date, isOverride: Bool = false) {
        self.id = id
        self.minValue = minValue
        self.maxValue = maxValue
        self.startDate = startDate
        self.endDate = endDate
        self.isOverride = isOverride
    }
}

public struct BottomRowItem: Codable, Hashable {
    public enum BottomRowType: Codable, Hashable {
        case generic
        case basal
        case currentBg
    }
    
    public let type: BottomRowType
    
    // Generic properties
    public let label: String
    public let value: String
    public let unit: String
    
    public let trend: GlucoseTrend?

    // Basal properties
    public let rate: Double
    public let percentage: Double
    
    private init(type: BottomRowType, label: String?, value: String?, unit: String?, trend: GlucoseTrend?, rate: Double?, percentage: Double?) {
        self.type = type
        self.label = label ?? ""
        self.value = value ?? ""
        self.trend = trend
        self.unit = unit ?? ""
        self.rate = rate ?? 0
        self.percentage = percentage ?? 0
    }
    
    static func generic(label: String, value: String, unit: String) -> BottomRowItem  {
        return BottomRowItem(
            type: .generic,
            label: label,
            value: value,
            unit: unit,
            trend: nil,
            rate: nil,
            percentage: nil
        )
    }
    
    static func basal(rate: Double, percentage: Double) -> BottomRowItem {
        return BottomRowItem(
            type: .basal,
            label: nil,
            value: nil,
            unit: nil,
            trend: nil,
            rate: rate,
            percentage: percentage
        )
    }
    
    static func currentBg(label: String, value: String, trend: GlucoseTrend?) -> BottomRowItem {
        return BottomRowItem(
            type: .currentBg,
            label: label,
            value: value,
            unit: nil,
            trend: trend,
            rate: nil,
            percentage: nil
        )
    }
}

public struct GlucoseSampleAttributes: Codable, Hashable {
    public let x: Date
    public let y: Double
}

extension GlucoseActivityAttributes {
    // ActivityKit rejects the entire update above 4 KB. Include static attributes
    // and reserve space for framing. Only thin the display copy of the chart.
    func fittingContent(_ state: ContentState) throws -> ContentState {
        let encoder = JSONEncoder()
        let budget = 3800 - (try encoder.encode(self).count)
        var display = state
        let history = state.glucoseSamples
        var limit = min(history.count, 100)
        display.glucoseSamples = Self.chartPoints(history, limit: limit)
        if try encoder.encode(display).count <= budget { return display }

        // ChartView clips predictions at four hours, extended to the half hour.
        // Leave the separate eventualGlucose value and prediction spacing intact.
        if let interval = state.predicatedInterval, interval >= 1 {
            let visible = Int(ceil(4.5 * 3600 / interval))
            display.predicatedGlucose = Array(state.predicatedGlucose.prefix(visible))
        }
        while try encoder.encode(display).count > budget {
            if limit > 8 {
                limit = max(8, limit / 2)
                display.glucoseSamples = Self.chartPoints(history, limit: limit)
            } else if !display.glucoseRanges.isEmpty || display.preset != nil {
                // Omit all bands together rather than drawing a partial schedule.
                display.glucoseRanges = []
                display.preset = nil
            } else if !display.predicatedGlucose.isEmpty {
                display.predicatedGlucose = []
            } else {
                throw PayloadError.oversized
            }
        }
        return display
    }

    private enum PayloadError: Error { case oversized }

    // Retain original timestamps and values, including both endpoints and the
    // lowest and highest samples in each contiguous bucket. Never average.
    private static func chartPoints(_ points: [GlucoseSampleAttributes], limit: Int) -> [GlucoseSampleAttributes] {
        guard points.count > limit else { return points }
        let buckets = (limit - 2) / 2
        var result = [points[0]]
        for index in 0..<buckets {
            let start = 1 + index * (points.count - 2) / buckets
            let end = 1 + (index + 1) * (points.count - 2) / buckets
            var low = start
            var high = start
            for i in start..<end {
                if points[i].y < points[low].y { low = i }
                if points[i].y >= points[high].y { high = i }
            }
            result.append(points[min(low, high)])
            if low != high { result.append(points[max(low, high)]) }
        }
        result.append(points[points.count - 1])
        return result
    }
}
