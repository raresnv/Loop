//
//  LinxHealthSourceTrustTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
@testable import Loop

final class LinxHealthSourceTrustTests: XCTestCase {
#if os(iOS)
    func testLinxAppearsOnceAlongsideBundledDexcomPlugins() {
        let descriptors = PluginManager().availableCGMManagers + availableStaticCGMManagers
        for identifier in ["DexG5Transmitter", "DexG6Transmitter", "G7CGMManager", LinxHealthCGMManager.pluginIdentifier] {
            XCTAssertEqual(descriptors.filter { $0.identifier == identifier }.count, 1, identifier)
        }
    }

    func testRestoreLinxWithoutClaimingDexcomIdentifiers() throws {
        let linx = LinxHealthCGMManager()
        XCTAssertTrue(CGMManagerFromRawValue(linx.rawValue) is LinxHealthCGMManager)
        for identifier in ["DexG5Transmitter", "DexG6Transmitter", "G7CGMManager"] {
            XCTAssertNil(staticCGMManagersByIdentifier[identifier])
        }
    }

    func testIncompleteFolderSelectionDoesNotFallBackToHealth() throws {
        let manager = try XCTUnwrap(LinxHealthCGMManager(rawState: ["directDatabaseFolderBookmark": Data([1])]))
        XCTAssertFalse(manager.directDatabaseBackgroundRefreshEnabled)
        let done = expectation(description: "Fetch requires a stream")
        manager.fetchNewDataIfNeeded { result in
            guard case .error(let error) = result else {
                XCTFail("Missing direct stream must return an error")
                done.fulfill()
                return
            }
            XCTAssertTrue(error.localizedDescription.contains("stream"))
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertNil(LinxHealthCGMManager(rawState: ["directDatabaseFolderName": "LinX"]))
    }
#endif

    func testDexcomAndLoopAreNotLinxHealthSources() {
        let trust = LinxHealthSourceTrust(trustedSourceName: nil, trustedSourceBundleIdentifier: nil)
        XCTAssertFalse(trust.matches(sourceName: "Dexcom G7", bundleIdentifier: "com.dexcom.g7"))
        XCTAssertFalse(trust.matches(sourceName: "Loop", bundleIdentifier: "com.example.loopkit.Loop"))
    }

    func testRefreshingDiagnosticsKeepsDirectFolderSelectionAvailable() {
        let state = LinxHealthDiagnosticButtonState.refreshed(
            hasLatestObservedHealthSample: true,
            directDatabaseStreamCount: 0
        )

        XCTAssertTrue(state.canChooseDirectDatabaseFolder)
        XCTAssertFalse(state.canSelectDirectDatabaseStream)
        XCTAssertTrue(state.canRequestHealthAuthorization)
        XCTAssertTrue(state.canRefreshDiagnostics)
        XCTAssertTrue(state.canCopyDiagnostics)
        XCTAssertTrue(state.canTrustLatestHealthSource)
    }

    func testUntrustedSourceMatchesLinxName() {
        let trust = LinxHealthSourceTrust(trustedSourceName: nil, trustedSourceBundleIdentifier: nil)

        XCTAssertTrue(trust.matches(sourceName: "LinX", bundleIdentifier: "com.microtech.health"))
    }

    func testUntrustedSourceMatchesLinxBundleIdentifier() {
        let trust = LinxHealthSourceTrust(trustedSourceName: nil, trustedSourceBundleIdentifier: nil)

        XCTAssertTrue(trust.matches(sourceName: "CGM", bundleIdentifier: "com.microtech.linx"))
    }

    func testUntrustedSourceRejectsNonLinxSource() {
        let trust = LinxHealthSourceTrust(trustedSourceName: nil, trustedSourceBundleIdentifier: nil)

        XCTAssertFalse(trust.matches(sourceName: "Health", bundleIdentifier: "com.apple.Health"))
    }

    func testTrustedBundleIdentifierOverridesLinxNameFallback() {
        let trust = LinxHealthSourceTrust(
            trustedSourceName: nil,
            trustedSourceBundleIdentifier: "com.microtech.linx"
        )

        XCTAssertTrue(trust.matches(sourceName: "Unexpected Name", bundleIdentifier: "com.microtech.linx"))
        XCTAssertFalse(trust.matches(sourceName: "LinX", bundleIdentifier: "com.other.app"))
    }

    func testTrustedSourceNameIsUsedWhenBundleIdentifierIsMissing() {
        let trust = LinxHealthSourceTrust(
            trustedSourceName: "LinX CGM",
            trustedSourceBundleIdentifier: nil
        )

        XCTAssertTrue(trust.matches(sourceName: "LinX CGM", bundleIdentifier: "com.unknown.app"))
        XCTAssertFalse(trust.matches(sourceName: "LinX", bundleIdentifier: "com.unknown.app"))
    }

    func testExpectedSourceDescriptionPrefersTrustedBundleIdentifier() {
        let trust = LinxHealthSourceTrust(
            trustedSourceName: "LinX CGM",
            trustedSourceBundleIdentifier: "com.microtech.linx"
        )

        XCTAssertEqual(trust.expectedSourceDescription, "com.microtech.linx")
    }
}
