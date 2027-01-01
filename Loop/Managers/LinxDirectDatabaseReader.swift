//
//  LinxDirectDatabaseReader.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import SQLite3

struct LinxDirectDatabaseRow: Equatable {
    let databasePath: String
    let tableName: String
    let values: [String: AnyHashable]
}

struct LinxDirectStreamFingerprint: Codable, Equatable, Hashable {
    let databasePath: String
    let tableName: String
    let valueColumn: String
    let timestampColumn: String
    let identityColumn: String?
    let identityValue: String?
    let sensorIdentifierColumn: String?
    let sensorIdentifierValue: String?
}

struct LinxDirectReading: Equatable {
    let mgdl: Int
    let date: Date
    let syncIdentifier: String
    let fingerprint: LinxDirectStreamFingerprint
}

struct LinxDirectInspection: Equatable {
    let streams: [LinxDirectStreamFingerprint]
    let rows: [LinxDirectDatabaseRow]
}

enum LinxDirectReadDecision: Equatable {
    case accepted
    case noData
    case requiresStreamSelection
    case ambiguousSource
}

struct LinxDirectAcceptedReadings: Equatable {
    let decision: LinxDirectReadDecision
    let readings: [LinxDirectReading]
    var excludedTimestampCount = 0
}

struct LinxDirectStreamSummary: Equatable {
    let stream: LinxDirectStreamFingerprint
    let decision: LinxDirectReadDecision
    let latestReading: LinxDirectReading?
    let readingCount: Int
    let excludedTimestampCount: Int
}

struct LinxDirectDatabaseReader {
    private static let maxRowsPerTable = 1200

    // LinX normally writes one measurement per minute. A reconnect can
    // assign near-identical write times to an entire history. These times
    // are not usable for trend estimation. Never estimate replacement dates.
    static let minimumSampleSpacing: TimeInterval = 10

    // The reader returns chronological samples. Never replay a whole folder
    // on first setup or when a local history has been cleared.
    static func pending<T>(_ samples: [T], stored: Date?, seen: Date?, date: (T) -> Date) -> [T] {
        guard let cutoff = [stored, seen].compactMap({ $0 }).max() else {
            return Array(samples.suffix(1))
        }
        return samples.filter { date($0).timeIntervalSince(cutoff) >= minimumSampleSpacing }
    }

    func rows(inFolder folderURL: URL) throws -> [LinxDirectDatabaseRow] {
        let root = folderURL.resolvingSymlinksInPath()
        let databaseFiles = try databaseFiles(inFolder: root)

        return databaseFiles.flatMap { databaseURL in
            let relativePath = databaseURL.resolvingSymlinksInPath().pathComponents
                .dropFirst(root.pathComponents.count).joined(separator: "/")
            return (try? rows(inDatabase: databaseURL, relativePath: relativePath)) ?? []
        }
    }

    func rows(inFolder folderURL: URL, selectedStream: LinxDirectStreamFingerprint) throws -> [LinxDirectDatabaseRow] {
        let folder = folderURL.standardizedFileURL.resolvingSymlinksInPath()
        let databaseURL = folder.appendingPathComponent(selectedStream.databasePath, isDirectory: false).standardizedFileURL.resolvingSymlinksInPath()
        guard databaseURL.path == folder.path || databaseURL.path.hasPrefix(folder.path + "/") else {
            return []
        }

        guard isDatabaseFile(databaseURL) else {
            return []
        }

        return try rows(
            inDatabase: databaseURL,
            relativePath: selectedStream.databasePath,
            tableNames: [selectedStream.tableName]
        )
    }

    func inspect(rows: [LinxDirectDatabaseRow]) -> LinxDirectInspection {
        let candidates = rows.compactMap(streamFingerprint(from:)).sorted(by: sortStreams)
        var streams: [LinxDirectStreamFingerprint] = []

        for candidate in candidates {
            if streams.contains(where: { matchesStableSelection($0, candidate) }) {
                continue
            }

            streams.append(candidate)
        }

        return LinxDirectInspection(streams: streams, rows: rows)
    }

    func acceptedReadings(
        from inspection: LinxDirectInspection,
        selectedStream: LinxDirectStreamFingerprint?,
        now: Date
    ) -> LinxDirectAcceptedReadings {
        let stream: LinxDirectStreamFingerprint
        let isExplicitlySelected = selectedStream != nil

        if let selectedStream {
            let matchingStreams = inspection.streams.filter { matchesStableSelection($0, selectedStream) }

            guard matchingStreams.count == 1, let matchingStream = matchingStreams.first else {
                return LinxDirectAcceptedReadings(decision: .ambiguousSource, readings: [])
            }

            stream = matchingStream
        } else if inspection.streams.count > 1 {
            return LinxDirectAcceptedReadings(decision: .requiresStreamSelection, readings: [])
        } else if let onlyStream = inspection.streams.first {
            stream = onlyStream
        } else {
            return LinxDirectAcceptedReadings(decision: .noData, readings: [])
        }

        // A path alone cannot disambiguate a table containing multiple sources.
        if stream.identityValue == nil && stream.sensorIdentifierValue == nil,
           inspection.streams.contains(where: {
               $0 != stream && $0.databasePath == stream.databasePath && $0.tableName == stream.tableName
           }) {
            return LinxDirectAcceptedReadings(decision: .ambiguousSource, readings: [])
        }
        guard isExplicitlySelected || stream.identityValue != nil else {
            return LinxDirectAcceptedReadings(decision: .ambiguousSource, readings: [])
        }

        var byDate: [Date: LinxDirectReading] = [:]
        var excluded = Set<Date>()
        for row in inspection.rows {
            guard let reading = reading(from: row, matching: stream, now: now) else { continue }
            if let previous = byDate[reading.date], previous.mgdl != reading.mgdl {
                excluded.insert(reading.date)
            }
            byDate[reading.date] = reading
        }

        // Test adjacent timestamps before dropping any rows, so both ends
        // and every member of a chain are excluded, regardless of row order.
        let ordered = byDate.values.sorted { $0.date < $1.date }
        for (lhs, rhs) in zip(ordered, ordered.dropFirst())
            where rhs.date.timeIntervalSince(lhs.date) < Self.minimumSampleSpacing {
            excluded.insert(lhs.date)
            excluded.insert(rhs.date)
        }
        let readings = ordered.filter { !excluded.contains($0.date) }
        let decision: LinxDirectReadDecision
        if !readings.isEmpty {
            decision = .accepted
        } else if ordered.count == 1 && !excluded.isEmpty {
            decision = .ambiguousSource
        } else {
            decision = .noData
        }
        return LinxDirectAcceptedReadings(decision: decision, readings: readings,
                                          excludedTimestampCount: excluded.count)
    }

    func streamSummaries(
        from inspection: LinxDirectInspection,
        now: Date
    ) -> [LinxDirectStreamSummary] {
        inspection.streams.map {
            streamSummary(from: inspection, selectedStream: $0, now: now)
        }
    }

    func rankedStreamSummaries(
        from inspection: LinxDirectInspection,
        now: Date
    ) -> [LinxDirectStreamSummary] {
        streamSummaries(from: inspection, now: now)
            .sorted(by: sortStreamSummaries)
    }

    func streamSummary(
        from inspection: LinxDirectInspection,
        selectedStream: LinxDirectStreamFingerprint,
        now: Date
    ) -> LinxDirectStreamSummary {
        let acceptedReadings = acceptedReadings(from: inspection, selectedStream: selectedStream, now: now)
        let resolvedStream = acceptedReadings.readings.last?.fingerprint
            ?? inspection.streams.first { matchesStableSelection($0, selectedStream) }
            ?? selectedStream

        return LinxDirectStreamSummary(
            stream: resolvedStream,
            decision: acceptedReadings.decision,
            latestReading: acceptedReadings.readings.last,
            readingCount: acceptedReadings.readings.count,
            excludedTimestampCount: acceptedReadings.excludedTimestampCount
        )
    }

    private func streamFingerprint(from row: LinxDirectDatabaseRow) -> LinxDirectStreamFingerprint? {
        let table = normalizeColumnName(row.tableName)
        guard !table.contains("calibration"), !table.contains("calibraion"),
            let valueColumn = bestValueColumn(in: row),
            let timestampColumn = bestTimestampColumn(in: row.values)
        else {
            return nil
        }

        let identityColumn = bestIdentityColumn(in: row.values)
        guard identityColumn != nil || !hasAccountScopedIdentifier(in: row.values) else {
            return nil
        }

        let sensorColumn = bestSensorColumn(in: row.values)

        return LinxDirectStreamFingerprint(
            databasePath: row.databasePath,
            tableName: row.tableName,
            valueColumn: valueColumn,
            timestampColumn: timestampColumn,
            identityColumn: identityColumn,
            identityValue: identityColumn.flatMap { stringValue(row.values[$0]) },
            sensorIdentifierColumn: sensorColumn,
            sensorIdentifierValue: sensorColumn.flatMap { stringValue(row.values[$0]) }
        )
    }

    private func reading(
        from row: LinxDirectDatabaseRow,
        matching stream: LinxDirectStreamFingerprint,
        now: Date
    ) -> LinxDirectReading? {
        guard row.databasePath == stream.databasePath, row.tableName == stream.tableName,
              let candidate = streamFingerprint(from: row), matchesStableSelection(candidate, stream) else {
            return nil
        }

        // A saved createTime fingerprint is a legacy stream selector. In the
        // LinX schema it dates the database write, which can replay a whole
        // gap at once. Only the time column dates the sensor measurement.
        // Fail closed on missing/invalid time. Never invent or shift samples.
        let measurementColumn = stream.timestampColumn == "createTime" ? "time" : stream.timestampColumn
        guard
            let rawValue = numericValue(row.values[stream.valueColumn]),
            let mgdl = normalizeGlucose(rawValue, column: stream.valueColumn, values: row.values),
            let date = parseDate(row.values[measurementColumn]),
            mgdl >= 20,
            mgdl <= 600,
            date <= now
        else {
            return nil
        }

        let syncIdentifier = [
            "linx-db",
            String(Int((date.timeIntervalSince1970 * 1000).rounded())),
            String(mgdl),
            stableHash(for: candidate),
        ].joined(separator: ":")

        return LinxDirectReading(
            mgdl: mgdl,
            date: date,
            syncIdentifier: syncIdentifier,
            fingerprint: candidate
        )
    }

    private func bestIdentityColumn(in values: [String: AnyHashable]) -> String? {
        values.keys
            .filter { column in
                let normalized = normalizeColumnName(column)
                return normalized.contains("wearer")
                    || normalized.contains("person")
                    || normalized.contains("patient")
                    || normalized.contains("profile")
            }
            .sorted { lhs, rhs in
                compare(identityScore(lhs), identityScore(rhs), descending: true)
                    ?? compare(lhs, rhs)
                    ?? false
            }
            .first
    }

    private func bestSensorColumn(in values: [String: AnyHashable]) -> String? {
        values.keys
            .sorted()
            .first { column in
                let normalized = normalizeColumnName(column)
                let namesSensor = normalized.contains("sensor") || normalized.contains("transmitter")
                let namesIdentifier = normalized.contains("id")
                    || normalized.contains("identifier")
                    || normalized.contains("serial")
                    || normalized.contains("uuid")

                return namesSensor && namesIdentifier && stringValue(values[column]) != nil
            }
    }

    private func bestValueColumn(in row: LinxDirectDatabaseRow) -> String? {
        row.values.keys
            .filter { column in
                valueScore(column, tableName: row.tableName) > 0
                    && numericValue(row.values[column]).flatMap {
                        normalizeGlucose($0, column: column, values: row.values)
                    } != nil
            }
            .sorted { lhs, rhs in
                compare(valueScore(lhs, tableName: row.tableName), valueScore(rhs, tableName: row.tableName), descending: true)
                    ?? compare(lhs, rhs)
                    ?? false
            }
            .first
    }

    private func bestTimestampColumn(in values: [String: AnyHashable]) -> String? {
        values.keys
            .filter { column in
                timestampScore(column) > 0 && parseDate(values[column]) != nil
            }
            .sorted { lhs, rhs in
                compare(timestampScore(lhs), timestampScore(rhs), descending: true)
                    ?? compare(lhs, rhs)
                    ?? false
            }
            .first
    }

    private func valueScore(_ column: String, tableName: String) -> Int {
        let normalized = normalizeColumnName(column)

        if normalized.contains("trend") || normalized.contains("delta") || normalized.contains("rate") || normalized.contains("arrow") {
            return 0
        }

        if normalized == "sgv" || normalized == "bg" {
            return 100
        }

        if normalized == "glucose"
            || normalized == "glucosevalue"
            || normalized == "glucosemgdl"
            || normalized == "glucosemmol"
        {
            return 90
        }

        if normalized.contains("mmol") || normalized.contains("mgdl") {
            return 80
        }

        return 0
    }

    private func timestampScore(_ column: String) -> Int {
        let normalized = normalizeColumnName(column)

        if normalized.contains("timestamp") || normalized == "time" || normalized.hasSuffix("time") {
            return 100
        }

        if normalized.contains("date") || normalized.contains("record") {
            return 70
        }

        return 0
    }

    private func identityScore(_ column: String) -> Int {
        let normalized = normalizeColumnName(column)

        if normalized.contains("wearer") {
            return 100
        }

        if normalized.contains("person") {
            return 90
        }

        if normalized.contains("patient") {
            return 80
        }

        if normalized.contains("profile") {
            return 70
        }

        return 1
    }

    private func hasAccountScopedIdentifier(in values: [String: AnyHashable]) -> Bool {
        values.keys.contains { column in
            let normalized = normalizeColumnName(column)
            return normalized == "accountid"
                || normalized == "accountidentifier"
                || normalized == "accountuuid"
                || normalized.hasSuffix("accountid")
                || normalized.hasSuffix("accountidentifier")
                || normalized.hasSuffix("accountuuid")
        }
    }

    private func normalizeColumnName(_ column: String) -> String {
        column.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private func numericValue(_ value: AnyHashable?) -> Double? {
        guard let value else {
            return nil
        }

        switch value.base {
        case let double as Double:
            return double
        case let float as Float:
            return Double(float)
        case let int as Int:
            return Double(int)
        case let int64 as Int64:
            return Double(int64)
        case let int32 as Int32:
            return Double(int32)
        case let number as NSNumber:
            return number.doubleValue
        case let string as String:
            return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private func stringValue(_ value: AnyHashable?) -> String? {
        guard let value else {
            return nil
        }

        switch value.base {
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let int as Int:
            return String(int)
        case let int64 as Int64:
            return String(int64)
        case let int32 as Int32:
            return String(int32)
        case let double as Double:
            return String(double)
        case let float as Float:
            return String(float)
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private func normalizeGlucose(_ value: Double, column: String, values: [String: AnyHashable]) -> Int? {
        switch glucoseUnit(column: column, values: values) {
        case .mgdl:
            guard (20...600).contains(value) else {
                return nil
            }

            return Int(value.rounded())
        case .mmolL:
            guard (1.1...33.3).contains(value) else {
                return nil
            }

            return Int((value * 18.0182).rounded())
        case nil:
            if value > 33.3, value <= 600 {
                return Int(value.rounded())
            }

            if (1.1..<20).contains(value) {
                return Int((value * 18.0182).rounded())
            }

            return nil
        }
    }

    private func glucoseUnit(column: String, values: [String: AnyHashable]) -> GlucoseUnit? {
        let normalized = normalizeColumnName(column)

        if normalized.contains("mmol") {
            return .mmolL
        }

        if normalized.contains("mgdl") {
            return .mgdl
        }

        for (key, value) in values where normalizeColumnName(key).contains("unit") {
            guard let unit = stringValue(value)?.lowercased() else {
                continue
            }

            if unit.contains("mmol") {
                return .mmolL
            }

            if unit.contains("mg/dl") || unit.contains("mgdl") {
                return .mgdl
            }
        }

        return normalized == "sgv" || normalized == "bg" ? .mgdl : nil
    }

    private func parseDate(_ value: AnyHashable?) -> Date? {
        if let numericDate = numericValue(value) {
            return date(fromNumericTimestamp: numericDate)
        }

        guard let dateString = stringValue(value) else {
            return nil
        }

        if let numericDate = Double(dateString) {
            return date(fromNumericTimestamp: numericDate)
        }

        return iso8601Formatter.date(from: dateString) ?? ISO8601DateFormatter().date(from: dateString)
    }

    private func date(fromNumericTimestamp numericDate: Double) -> Date? {
        guard numericDate.isFinite else { return nil }
        if numericDate >= 100_000_000_000 {
            return Date(timeIntervalSince1970: numericDate / 1000)
        }

        if numericDate >= 1_000_000_000 {
            return Date(timeIntervalSince1970: numericDate)
        }

        return nil
    }

    private func compare<T: Comparable>(_ lhs: T, _ rhs: T, descending: Bool = false) -> Bool? {
        if lhs == rhs {
            return nil
        }

        return descending ? lhs > rhs : lhs < rhs
    }

    private func isDatabaseFile(_ url: URL) -> Bool {
        guard
            let resourceValues = try? url.resourceValues(forKeys: [.isRegularFileKey]),
            resourceValues.isRegularFile == true
        else {
            return false
        }

        let lowercased = url.lastPathComponent.lowercased()
        return lowercased.hasSuffix(".db") || lowercased.hasSuffix(".sqlite")
    }

    private func databaseFiles(inFolder folderURL: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return enumerator
            .compactMap { $0 as? URL }
            .filter(isDatabaseFile)
            .sorted { $0.path < $1.path }
    }

    private func rows(inDatabase databaseURL: URL, relativePath: String, tableNames requestedTableNames: [String]? = nil) throws -> [LinxDirectDatabaseRow] {
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard openResult == SQLITE_OK, let database else {
            if let database {
                sqlite3_close(database)
            }

            throw LinxDirectDatabaseError.openFailed(databaseURL.lastPathComponent)
        }
        defer { sqlite3_close(database) }

        let tableNames: [String]
        if let requestedTableNames {
            tableNames = requestedTableNames
        } else {
            let tableRows = try queryRows(
                database,
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            )
            tableNames = tableRows.compactMap { $0["name"] as? String }
        }

        return tableNames.flatMap { tableName in
            let rows = (try? queryRowsWithOptionalRowID(
                database,
                tableName: tableName
            )) ?? []

            return rows.map { values in
                LinxDirectDatabaseRow(databasePath: relativePath, tableName: tableName, values: values)
            }
        }
    }

    private func queryRows(_ database: OpaquePointer, sql: String) throws -> [[String: AnyHashable]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw LinxDirectDatabaseError.queryFailed(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }

        var rows: [[String: AnyHashable]] = []
        while true {
            let result = sqlite3_step(statement)

            switch result {
            case SQLITE_ROW:
                var row: [String: AnyHashable] = [:]

                for index in 0..<sqlite3_column_count(statement) {
                    let columnName = String(cString: sqlite3_column_name(statement, index))

                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_INTEGER:
                        row[columnName] = Int64(sqlite3_column_int64(statement, index))
                    case SQLITE_FLOAT:
                        row[columnName] = sqlite3_column_double(statement, index)
                    case SQLITE_TEXT:
                        if let text = sqlite3_column_text(statement, index) {
                            row[columnName] = String(cString: text)
                        }
                    default:
                        break
                    }
                }

                rows.append(row)
            case SQLITE_DONE:
                return rows
            default:
                throw LinxDirectDatabaseError.queryFailed(String(cString: sqlite3_errmsg(database)))
            }
        }
    }

    private func queryRowsWithOptionalRowID(_ database: OpaquePointer, tableName: String) throws -> [[String: AnyHashable]] {
        let quotedTableName = quoteIdentifier(tableName)
        let rowIDSQLError: Error

        do {
            return try queryRows(
                database,
                sql: "SELECT rowid AS _linxRowID, * FROM \(quotedTableName) ORDER BY rowid DESC LIMIT \(Self.maxRowsPerTable)"
            )
        } catch {
            rowIDSQLError = error
        }

        do {
            return try queryRows(
                database,
                sql: "SELECT * FROM \(quotedTableName) LIMIT \(Self.maxRowsPerTable)"
            )
        } catch {
            throw rowIDSQLError
        }
    }

    private func quoteIdentifier(_ identifier: String) -> String {
        "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private func sortStreams(_ lhs: LinxDirectStreamFingerprint, _ rhs: LinxDirectStreamFingerprint) -> Bool {
        compare(lhs.databasePath, rhs.databasePath)
            ?? compare(lhs.tableName, rhs.tableName)
            ?? compare(lhs.identityColumn ?? "", rhs.identityColumn ?? "")
            ?? compare(lhs.identityValue ?? "", rhs.identityValue ?? "")
            ?? compare(lhs.valueColumn, rhs.valueColumn)
            ?? compare(lhs.timestampColumn, rhs.timestampColumn)
            ?? false
    }

    private func sortStreamSummaries(_ lhs: LinxDirectStreamSummary, _ rhs: LinxDirectStreamSummary) -> Bool {
        compare(decisionScore(lhs.decision), decisionScore(rhs.decision), descending: true)
            ?? compare(tableScore(lhs.stream.tableName), tableScore(rhs.stream.tableName), descending: true)
            ?? compare(lhs.latestReading?.date ?? .distantPast, rhs.latestReading?.date ?? .distantPast, descending: true)
            ?? compare(lhs.readingCount, rhs.readingCount, descending: true)
            ?? sortStreams(lhs.stream, rhs.stream)
    }

    private func decisionScore(_ decision: LinxDirectReadDecision) -> Int {
        switch decision {
        case .accepted:
            return 100
        case .noData:
            return 10
        case .requiresStreamSelection, .ambiguousSource:
            return 0
        }
    }

    private func tableScore(_ tableName: String) -> Int {
        let normalized = normalizeColumnName(tableName)

        if normalized == "cgm" || normalized.contains("cgm") {
            return 100
        }

        if normalized.contains("glucose") {
            return 50
        }

        return 0
    }

    private func matchesStableSelection(
        _ lhs: LinxDirectStreamFingerprint,
        _ rhs: LinxDirectStreamFingerprint
    ) -> Bool {
        lhs.databasePath == rhs.databasePath
            && lhs.tableName == rhs.tableName
            && lhs.valueColumn == rhs.valueColumn
            && lhs.timestampColumn == rhs.timestampColumn
            && lhs.identityColumn == rhs.identityColumn
            && lhs.identityValue == rhs.identityValue
            // A known wearer may rotate sensors. Without a wearer ID the
            // selected sensor itself is the only stable source identifier.
            && (lhs.identityValue != nil || (lhs.sensorIdentifierColumn == rhs.sensorIdentifierColumn
                && lhs.sensorIdentifierValue == rhs.sensorIdentifierValue))
    }

    // Keep wearer names, sensor identifiers and file paths out of uploaded IDs.
    private func stableHash(for stream: LinxDirectStreamFingerprint) -> String {
        let rowDescription = [stream.databasePath, stream.tableName, stream.identityColumn ?? "",
                              stream.identityValue ?? "", stream.sensorIdentifierValue ?? ""].joined(separator: "|")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in rowDescription.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }

        return String(hash, radix: 16)
    }

    private var iso8601Formatter: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}

private enum GlucoseUnit {
    case mgdl
    case mmolL
}

enum LinxDirectDatabaseError: Error, Equatable {
    case openFailed(String)
    case queryFailed(String)
}
