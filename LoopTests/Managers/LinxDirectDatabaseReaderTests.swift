//
//  LinxDirectDatabaseReaderTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import SQLite3
@testable import Loop

final class LinxDirectDatabaseReaderTests: XCTestCase {
    func testAnonymousStreamDoesNotMixSensorsOrWearers() throws {
        let reader = LinxDirectDatabaseReader()
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "sensorId": "A", "timestamp": 1_779_612_000, "sgv": 112
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "sensorId": "B", "timestamp": 1_779_612_060, "sgv": 95
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "personId": "other", "sensorId": "A", "timestamp": 1_779_612_120, "sgv": 89
            ])
        ]
        let inspection = reader.inspect(rows: rows)
        XCTAssertEqual(inspection.streams.count, 3)
        let selected = try XCTUnwrap(inspection.streams.first { $0.identityValue == nil && $0.sensorIdentifierValue == "A" })
        let result = reader.acceptedReadings(from: inspection, selectedStream: selected, now: Date(timeIntervalSince1970: 1_779_612_300))
        XCTAssertEqual(result.readings.map(\.mgdl), [112])
    }

    func testConflictingValuesForSameTimestampAreAmbiguous() throws {
        let reader = LinxDirectDatabaseReader()
        let rows = [112, 95].map { glucose in
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "timestamp": 1_779_612_000, "sgv": glucose
            ])
        }
        let inspection = reader.inspect(rows: rows)
        let result = reader.acceptedReadings(from: inspection, selectedStream: inspection.streams.first, now: Date(timeIntervalSince1970: 1_779_612_300))
        XCTAssertEqual(result.decision, .ambiguousSource)
        XCTAssertTrue(result.readings.isEmpty)
    }

    func testRejectsFutureAndDuplicateRows() throws {
        let reader = LinxDirectDatabaseReader()
        let rows = [1_779_612_000, 1_779_612_000, 1_779_612_060].map { timestamp in
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "timestamp": timestamp, "sgv": 112
            ])
        }
        let inspection = reader.inspect(rows: rows)
        let result = reader.acceptedReadings(from: inspection, selectedStream: inspection.streams.first, now: Date(timeIntervalSince1970: 1_779_612_030))
        XCTAssertEqual(result.readings.map(\.date), [Date(timeIntervalSince1970: 1_779_612_000)])
    }

    func testDoesNotUseCalibrationRowsOrNumericIDsAsReadings() {
        let reader = LinxDirectDatabaseReader()
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "calibraion", values: [
                "timestamp": 1_779_612_000, "sgv": 57
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "personId": 1_779_612_000, "sgv": 112
            ])
        ]
        XCTAssertTrue(reader.inspect(rows: rows).streams.isEmpty)
    }

    func testNoIdentityStreamCannotBeSelectedInMixedTable() throws {
        let reader = LinxDirectDatabaseReader()
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "timestamp": 1_779_612_000, "sgv": 112
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "personId": "other", "timestamp": 1_779_612_060, "sgv": 95
            ])
        ]
        let inspection = reader.inspect(rows: rows)
        let selected = try XCTUnwrap(inspection.streams.first { $0.identityValue == nil })
        let result = reader.acceptedReadings(from: inspection, selectedStream: selected, now: Date(timeIntervalSince1970: 1_779_612_300))
        XCTAssertEqual(result.decision, .ambiguousSource)
        XCTAssertTrue(result.readings.isEmpty)
    }

    func testGroupsRowsByExplicitWearerName() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "wearerName": "Wearer C",
                "timestamp": 1_779_612_000_000,
                "glucose": 112
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "wearerName": "Wearer B",
                "timestamp": 1_779_612_000_000,
                "glucose": 95
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "wearerName": "Wearer A",
                "timestamp": 1_779_612_000_000,
                "glucose": 141
            ]),
        ]

        let result = LinxDirectDatabaseReader().inspect(rows: rows)

        XCTAssertEqual(result.streams.compactMap(\.identityValue).sorted(), ["Wearer A", "Wearer B", "Wearer C"])
        XCTAssertEqual(result.streams.first(where: { $0.identityValue == "Wearer C" })?.identityColumn, "wearerName")
    }

    func testRequiresSelectedStreamWhenMultipleStreamsExist() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "timestamp": 1_779_612_000_000,
                "sgv": 112
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-b",
                "timestamp": 1_779_612_000_000,
                "sgv": 95
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)
        let samples = LinxDirectDatabaseReader().acceptedReadings(from: inspected, selectedStream: nil, now: Date(timeIntervalSince1970: 1_779_612_300))

        XCTAssertEqual(samples.decision, .requiresStreamSelection)
        XCTAssertTrue(samples.readings.isEmpty)
    }

    func testAcceptsOnlySelectedStreamRows() throws {
        let selected = LinxDirectStreamFingerprint(
            databasePath: "data.db",
            tableName: "glucose",
            valueColumn: "sgv",
            timestampColumn: "timestamp",
            identityColumn: "personId",
            identityValue: "person-c",
            sensorIdentifierColumn: nil,
            sensorIdentifierValue: nil
        )
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "timestamp": 1_779_612_000_000,
                "sgv": 112
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-b",
                "timestamp": 1_779_612_000_000,
                "sgv": 95
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)
        let samples = LinxDirectDatabaseReader().acceptedReadings(from: inspected, selectedStream: selected, now: Date(timeIntervalSince1970: 1_779_612_300))

        XCTAssertEqual(samples.decision, .accepted)
        XCTAssertEqual(samples.readings.map(\.mgdl), [112])
        XCTAssertEqual(samples.readings.first?.fingerprint.identityValue, "person-c")
    }

    func testRejectsUnsafeRowsForSelectedStream() throws {
        let selected = LinxDirectStreamFingerprint(
            databasePath: "data.db",
            tableName: "glucose",
            valueColumn: "sgv",
            timestampColumn: "timestamp",
            identityColumn: "personId",
            identityValue: "person-c",
            sensorIdentifierColumn: nil,
            sensorIdentifierValue: nil
        )
        let now = Date(timeIntervalSince1970: 1_779_612_300)
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "timestamp": 1_779_612_000_000,
                "sgv": 110
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "timestamp": 1_779_620_000_000,
                "sgv": 111
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "timestamp": 1_779_612_000_000,
                "sgv": 900
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "sgv": 112
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)
        let samples = LinxDirectDatabaseReader().acceptedReadings(from: inspected, selectedStream: selected, now: now)

        XCTAssertEqual(samples.decision, .accepted)
        XCTAssertEqual(samples.readings.map(\.mgdl), [110])
    }

    func testConvertsExplicitMmolReadings() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "timestamp": 1_779_612_000,
                "glucoseMmol": 5.8
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)
        let samples = LinxDirectDatabaseReader().acceptedReadings(from: inspected, selectedStream: inspected.streams.first, now: Date(timeIntervalSince1970: 1_779_612_300))

        XCTAssertEqual(samples.decision, .accepted)
        XCTAssertEqual(samples.readings.map(\.mgdl), [105])
    }

    func testRejectsAmbiguousOverlappingGlucoseUnit() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "timestamp": 1_779_612_000,
                "glucose": 25.0
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)

        XCTAssertTrue(inspected.streams.isEmpty)
    }

    func testRejectsNonGlucoseNumericRows() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "battery", values: [
                "timestamp": 1_779_612_000,
                "battery": 54
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgmBattery", values: [
                "personId": "person-c",
                "timestamp": 1_779_612_000,
                "value": 54
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)

        XCTAssertTrue(inspected.streams.isEmpty)
    }

    func testRejectsTrendRowsAndIncidentalNameColumns() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "sensorName": "LinX Sensor",
                "timestamp": 1_779_612_000,
                "glucoseTrend": 5
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "accountId": "family-account",
                "timestamp": 1_779_612_000,
                "sgv": 112
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)

        XCTAssertTrue(inspected.streams.isEmpty)
    }

    func testRejectsRowsWithoutRecognizedIdentity() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "timestamp": 1_779_612_000,
                "sgv": 112
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)
        let samples = LinxDirectDatabaseReader().acceptedReadings(from: inspected, selectedStream: nil, now: Date(timeIntervalSince1970: 1_779_612_300))

        XCTAssertEqual(samples.decision, .ambiguousSource)
        XCTAssertTrue(samples.readings.isEmpty)
    }

    func testAcceptsExplicitlySelectedStreamWithoutRecognizedIdentity() throws {
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "timestamp": 1_779_612_000,
                "sgv": 112
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)
        let selected = try XCTUnwrap(inspected.streams.first)
        let samples = LinxDirectDatabaseReader().acceptedReadings(from: inspected, selectedStream: selected, now: Date(timeIntervalSince1970: 1_779_612_300))

        XCTAssertEqual(samples.decision, .accepted)
        XCTAssertEqual(samples.readings.map(\.mgdl), [112])
    }

    func testStreamSummariesDescribeLatestReadingForUnknownIdentityStreams() throws {
        let reader = LinxDirectDatabaseReader()
        let now = Date(timeIntervalSince1970: 1_779_612_900)
        let rows = [
            LinxDirectDatabaseRow(databasePath: "nested/data.db", tableName: "cgm", values: [
                "timestamp": 1_779_612_000,
                "sgv": 110
            ]),
            LinxDirectDatabaseRow(databasePath: "nested/data.db", tableName: "cgm", values: [
                "timestamp": 1_779_612_300,
                "sgv": 112
            ]),
            LinxDirectDatabaseRow(databasePath: "nested/data.db", tableName: "glucose", values: [
                "timestamp": 1_779_612_600,
                "glucose": 95
            ]),
        ]

        let inspected = reader.inspect(rows: rows)
        let summaries = reader.streamSummaries(from: inspected, now: now)

        let cgmSummary = try XCTUnwrap(summaries.first { $0.stream.tableName == "cgm" })
        XCTAssertEqual(cgmSummary.decision, .accepted)
        XCTAssertEqual(cgmSummary.readingCount, 2)
        XCTAssertEqual(cgmSummary.latestReading?.mgdl, 112)
        XCTAssertEqual(cgmSummary.latestReading?.date, Date(timeIntervalSince1970: 1_779_612_300))

        let glucoseSummary = try XCTUnwrap(summaries.first { $0.stream.tableName == "glucose" })
        XCTAssertEqual(glucoseSummary.decision, .accepted)
        XCTAssertEqual(glucoseSummary.readingCount, 1)
        XCTAssertEqual(glucoseSummary.latestReading?.mgdl, 95)
    }

    func testRankedStreamSummariesPreferCurrentCGMStreamAfterDatabaseRollover() throws {
        let reader = LinxDirectDatabaseReader()
        let now = Date(timeIntervalSince1970: 1_779_699_600)
        let rows = [
            LinxDirectDatabaseRow(databasePath: "nested/data.db", tableName: "cgm", values: [
                "timestamp": 1_779_612_000,
                "sgv": 172
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "calibraion", values: [
                "timestamp": 1_779_699_540,
                "sgv": 57
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "cgm", values: [
                "timestamp": 1_779_699_553,
                "sgv": 101
            ]),
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "timestamp": 1_779_000_000,
                "glucose": 111
            ]),
        ]

        let inspected = reader.inspect(rows: rows)
        let summaries = reader.rankedStreamSummaries(from: inspected, now: now)

        let recommended = try XCTUnwrap(summaries.first)
        XCTAssertEqual(recommended.stream.databasePath, "data.db")
        XCTAssertEqual(recommended.stream.tableName, "cgm")
        XCTAssertEqual(recommended.latestReading?.mgdl, 101)
    }

    func testMatchesPersistedWearerAcrossSensorRotation() throws {
        let selected = LinxDirectStreamFingerprint(
            databasePath: "data.db",
            tableName: "glucose",
            valueColumn: "sgv",
            timestampColumn: "timestamp",
            identityColumn: "personId",
            identityValue: "person-c",
            sensorIdentifierColumn: "sensorId",
            sensorIdentifierValue: "old-sensor"
        )
        let rows = [
            LinxDirectDatabaseRow(databasePath: "data.db", tableName: "glucose", values: [
                "personId": "person-c",
                "sensorId": "new-sensor",
                "timestamp": 1_779_612_000_000,
                "sgv": 112
            ]),
        ]

        let inspected = LinxDirectDatabaseReader().inspect(rows: rows)
        let samples = LinxDirectDatabaseReader().acceptedReadings(from: inspected, selectedStream: selected, now: Date(timeIntervalSince1970: 1_779_612_300))

        XCTAssertEqual(samples.decision, .accepted)
        XCTAssertEqual(samples.readings.map(\.mgdl), [112])
        XCTAssertEqual(samples.readings.first?.fingerprint.sensorIdentifierValue, "new-sensor")
    }

#if DEBUG
    func testDirectDatabaseConfigurationRoundTripsThroughRawState() throws {
        let selected = LinxDirectStreamFingerprint(
            databasePath: "data.db",
            tableName: "glucose",
            valueColumn: "sgv",
            timestampColumn: "timestamp",
            identityColumn: "personId",
            identityValue: "person-c",
            sensorIdentifierColumn: nil,
            sensorIdentifierValue: nil
        )

        let manager = LinxHealthCGMManager()
        manager.configureDirectDatabaseForTesting(
            folderBookmark: Data([1, 2, 3]),
            folderName: "LinX",
            selectedStream: selected
        )

        let restored = try XCTUnwrap(LinxHealthCGMManager(rawState: manager.rawState))

        XCTAssertEqual(restored.directDatabaseConfigurationForTesting?.folderBookmark, Data([1, 2, 3]))
        XCTAssertEqual(restored.directDatabaseConfigurationForTesting?.folderName, "LinX")
        XCTAssertEqual(restored.directDatabaseConfigurationForTesting?.selectedStream, selected)
    }

    func testDirectDatabaseBackgroundRefreshRequiresSavedFolderAndSelectedStream() throws {
        let selected = LinxDirectStreamFingerprint(
            databasePath: "data.db",
            tableName: "cgm",
            valueColumn: "sgv",
            timestampColumn: "timestamp",
            identityColumn: nil,
            identityValue: nil,
            sensorIdentifierColumn: nil,
            sensorIdentifierValue: nil
        )

        let manager = LinxHealthCGMManager()
        XCTAssertFalse(manager.directDatabaseBackgroundRefreshEnabled)

        manager.configureDirectDatabaseForTesting(
            folderBookmark: Data([1, 2, 3]),
            folderName: "LinX",
            selectedStream: selected
        )

        XCTAssertTrue(manager.directDatabaseBackgroundRefreshEnabled)
    }

    func testDirectDatabaseFolderBookmarkPolicyUsesIOSAvailableOptions() throws {
        XCTAssertTrue(LinxDirectDatabaseFolderBookmark.creationOptions.isEmpty)
        XCTAssertTrue(LinxDirectDatabaseFolderBookmark.resolutionOptions.contains(.withoutUI))
    }
#endif

    func testReadsSQLiteRowsFromFolderSnapshot() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let nestedFolder = folder.appendingPathComponent("GtkDB", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedFolder, withIntermediateDirectories: true)
        let database = nestedFolder.appendingPathComponent("data.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let sqliteDatabase = folder.appendingPathComponent("extra.sqlite")
        var sqliteDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(sqliteDatabase.path, &sqliteDB), SQLITE_OK)
        defer { sqlite3_close(sqliteDB) }

        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE glucose (personId TEXT, timestamp INTEGER, sgv INTEGER)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO glucose VALUES ('person-c', 1779612000000, 112)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO glucose VALUES ('person-b', 1779612000000, 95)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE cgmBattery (personId TEXT, timestamp INTEGER, value INTEGER)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO cgmBattery VALUES ('person-c', 1779612000000, 54)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sqliteDB, "CREATE TABLE \"current glucose\" (personId TEXT, timestamp INTEGER, sgv REAL)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sqliteDB, "INSERT INTO \"current glucose\" VALUES ('person-c', 1779612060000, 113.5)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sqliteDB, "CREATE TABLE skipped (personId TEXT, timestamp INTEGER, sgv INTEGER, PRIMARY KEY(personId, timestamp)) WITHOUT ROWID", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sqliteDB, "INSERT INTO skipped VALUES ('person-b', 1779612060000, 96)", nil, nil, nil), SQLITE_OK)
        FileManager.default.createFile(atPath: folder.appendingPathComponent("data.db-wal").path, contents: Data(), attributes: nil)

        let rows = try LinxDirectDatabaseReader().rows(inFolder: folder)

        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(Set(rows.compactMap { $0.values["personId"] as? String }), ["person-c", "person-b"])
        XCTAssertEqual(Set(rows.map(\.tableName)), ["glucose", "cgmBattery", "current glucose", "skipped"])
        XCTAssertTrue(rows.contains { $0.tableName == "glucose" && $0.values["_linxRowID"] != nil })
        XCTAssertTrue(rows.contains { $0.databasePath == "GtkDB/data.db" })
        XCTAssertFalse(rows.contains { $0.databasePath.hasSuffix("-wal") })
    }

    func testReadsOnlySelectedStreamDatabaseAndTable() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let nestedFolder = folder.appendingPathComponent("GtkDB", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedFolder, withIntermediateDirectories: true)
        let selectedDatabase = nestedFolder.appendingPathComponent("data.db")
        var selectedDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(selectedDatabase.path, &selectedDB), SQLITE_OK)
        defer { sqlite3_close(selectedDB) }

        let otherDatabase = folder.appendingPathComponent("other.db")
        var otherDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(otherDatabase.path, &otherDB), SQLITE_OK)
        defer { sqlite3_close(otherDB) }

        XCTAssertEqual(sqlite3_exec(selectedDB, "CREATE TABLE cgm (timestamp INTEGER, sgv INTEGER)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(selectedDB, "INSERT INTO cgm VALUES (1779612000000, 112)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(selectedDB, "CREATE TABLE glucose (timestamp INTEGER, sgv INTEGER)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(selectedDB, "INSERT INTO glucose VALUES (1779612060000, 113)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(otherDB, "CREATE TABLE cgm (timestamp INTEGER, sgv INTEGER)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(otherDB, "INSERT INTO cgm VALUES (1779612120000, 114)", nil, nil, nil), SQLITE_OK)

        let selectedStream = LinxDirectStreamFingerprint(
            databasePath: "GtkDB/data.db",
            tableName: "cgm",
            valueColumn: "sgv",
            timestampColumn: "timestamp",
            identityColumn: nil,
            identityValue: nil,
            sensorIdentifierColumn: nil,
            sensorIdentifierValue: nil
        )

        let rows = try LinxDirectDatabaseReader().rows(inFolder: folder, selectedStream: selectedStream)

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.databasePath, "GtkDB/data.db")
        XCTAssertEqual(rows.first?.tableName, "cgm")
        XCTAssertEqual(rows.first?.values["sgv"] as? Int64, 112)
    }
}
