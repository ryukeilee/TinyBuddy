import Foundation
import XCTest
@testable import TinyBuddyCore

final class TinyBuddyResidencyRecordTests: XCTestCase {
    private let launchDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() throws -> (TinyBuddyResidencyRecordStore, UserDefaults, String) {
        let suiteName = "TinyBuddyResidencyRecordTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (TinyBuddyResidencyRecordStore(userDefaults: defaults), defaults, suiteName)
    }

    private func makeRecord() -> TinyBuddyResidencyRecord {
        TinyBuddyResidencyRecord(
            instanceRole: .primary,
            launchedAt: launchDate,
            launchSource: .agent,
            lastHeartbeatAt: launchDate.addingTimeInterval(60),
            lastBoundaryCheckAt: launchDate.addingTimeInterval(120),
            lastCommittedDayIdentifier: "2026-11-30",
            lastCommittedRevision: 38,
            agentRegistration: .enabled,
            registeredBundlePath: "/Applications/TinyBuddy.app",
            launchCountInWindow: 1,
            recentLaunchTimestamps: [launchDate],
            lastHandoverAt: launchDate.addingTimeInterval(30),
            dataSourceState: .healthy
        )
    }

    // MARK: - Round trip

    func testRecordRoundTripsThroughTheAppGroupDomain() throws {
        let (store, defaults, suiteName) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(store.load(), .empty)

        let record = makeRecord()
        XCTAssertTrue(store.save(record))
        XCTAssertTrue(store.flush())

        guard case .record(let loaded) = store.load() else {
            return XCTFail("expected a current-schema record")
        }
        XCTAssertEqual(loaded, record)
        XCTAssertEqual(store.loadRecord(), record)
    }

    func testEncodedPayloadUsesOnlyAllowlistedKeysAndNoRepositoryPaths() throws {
        let record = makeRecord()
        let payload = TinyBuddyResidencyRecordStore.encode(record)

        XCTAssertTrue(
            Set(payload.keys).isSubset(of: Set(TinyBuddyResidencyRecord.Key.all))
        )
        for required in [
            TinyBuddyResidencyRecord.Key.schemaVersion,
            TinyBuddyResidencyRecord.Key.instanceRole,
            TinyBuddyResidencyRecord.Key.launchedAt,
            TinyBuddyResidencyRecord.Key.launchSource,
            TinyBuddyResidencyRecord.Key.agentRegistration,
            TinyBuddyResidencyRecord.Key.launchCountInWindow,
            TinyBuddyResidencyRecord.Key.dataSourceState,
        ] {
            XCTAssertNotNil(payload[required], "missing required key \(required)")
        }
        // The record must never become a channel for repository locations.
        for key in payload.keys {
            XCTAssertFalse(
                key.lowercased().contains("repo"),
                "unexpected repository-shaped key \(key)"
            )
        }
        let serialized = String(describing: payload).lowercased()
        XCTAssertFalse(serialized.contains(".git"))
        XCTAssertFalse(serialized.contains("docs/superpowers"))
    }

    func testOptionalFieldsAreOmittedRatherThanEncodedAsNull() throws {
        let minimal = TinyBuddyResidencyRecord(launchedAt: launchDate)
        let payload = TinyBuddyResidencyRecordStore.encode(minimal)
        XCTAssertNil(payload[TinyBuddyResidencyRecord.Key.lastHeartbeatAt])
        XCTAssertNil(payload[TinyBuddyResidencyRecord.Key.registeredBundlePath])
        XCTAssertNil(payload[TinyBuddyResidencyRecord.Key.lastHandoverAt])
        XCTAssertNil(payload[TinyBuddyResidencyRecord.Key.recentLaunchTimestamps])

        // And a payload without optional fields decodes to defaults.
        let decoded = try XCTUnwrap(TinyBuddyResidencyRecordStore.decode(payload))
        XCTAssertNil(decoded.lastHeartbeatAt)
        XCTAssertNil(decoded.registeredBundlePath)
    }

    // MARK: - Version compatibility

    func testUnsupportedSchemaVersionIsReportedAndNotInterpreted() throws {
        let (store, defaults, suiteName) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var payload = TinyBuddyResidencyRecordStore.encode(makeRecord())
        payload[TinyBuddyResidencyRecord.Key.schemaVersion] = 99
        defaults.set(payload, forKey: TinyBuddyResidencyRecord.key)

        XCTAssertEqual(store.load(), .unsupportedSchemaVersion(99))
        XCTAssertNil(store.loadRecord())

        // The next write replaces the foreign schema instead of migrating blind.
        XCTAssertTrue(store.save(makeRecord()))
        guard case .record(let rewritten) = store.load() else {
            return XCTFail("expected the rewritten record")
        }
        XCTAssertEqual(
            rewritten.schemaVersion,
            TinyBuddyResidencyRecord.currentSchemaVersion
        )
    }

    func testOlderSchemaVersionIsNotSilentlyUpgraded() throws {
        let (store, defaults, suiteName) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var payload = TinyBuddyResidencyRecordStore.encode(makeRecord())
        payload[TinyBuddyResidencyRecord.Key.schemaVersion] = 0
        defaults.set(payload, forKey: TinyBuddyResidencyRecord.key)

        XCTAssertEqual(store.load(), .unsupportedSchemaVersion(0))
    }

    // MARK: - Validation

    func testMalformedPayloadsAreRejected() throws {
        let (store, defaults, suiteName) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Not a dictionary at all.
        defaults.set("v1\tbroken", forKey: TinyBuddyResidencyRecord.key)
        XCTAssertEqual(store.load(), .malformed)

        // Missing required fields.
        defaults.set([TinyBuddyResidencyRecord.Key.schemaVersion: 1],
                     forKey: TinyBuddyResidencyRecord.key)
        XCTAssertEqual(store.load(), .malformed)

        // Unknown enum raw value.
        var payload = TinyBuddyResidencyRecordStore.encode(makeRecord())
        payload[TinyBuddyResidencyRecord.Key.dataSourceState] = "exploded"
        defaults.set(payload, forKey: TinyBuddyResidencyRecord.key)
        XCTAssertEqual(store.load(), .malformed)
    }

    func testInvalidDayIdentifierOrRevisionRejectsTheRecord() throws {
        var payload = TinyBuddyResidencyRecordStore.encode(makeRecord())
        payload[TinyBuddyResidencyRecord.Key.lastCommittedDayIdentifier] = "2026-13-45"
        XCTAssertNil(TinyBuddyResidencyRecordStore.decode(payload))

        payload = TinyBuddyResidencyRecordStore.encode(makeRecord())
        payload[TinyBuddyResidencyRecord.Key.lastCommittedRevision] = -1
        XCTAssertNil(TinyBuddyResidencyRecordStore.decode(payload))
    }

    func testNonBundlePathsAreRejectedSoNoRepositoryLocationCanBePersisted() {
        XCTAssertTrue(
            TinyBuddyResidencyRecordStore.isValidBundlePath("/Applications/TinyBuddy.app")
        )
        XCTAssertFalse(TinyBuddyResidencyRecordStore.isValidBundlePath("/Users/dev/repo"))
        XCTAssertFalse(TinyBuddyResidencyRecordStore.isValidBundlePath("relative/TinyBuddy.app"))
        // A `.git` path must never pass as a bundle path.
        XCTAssertFalse(TinyBuddyResidencyRecordStore.isValidBundlePath("/Users/dev/repo/.git"))
        XCTAssertFalse(
            TinyBuddyResidencyRecordStore.isValidBundlePath("/Users/dev/.git/TinyBuddy.app")
        )

        var payload = TinyBuddyResidencyRecordStore.encode(makeRecord())
        payload[TinyBuddyResidencyRecord.Key.registeredBundlePath] = "/Users/dev/repo/.git"
        XCTAssertNil(TinyBuddyResidencyRecordStore.decode(payload))
    }

    // MARK: - Normalization

    func testNormalizationClampsTheCounterAndDropsInvalidFields() {
        var record = TinyBuddyResidencyRecord(
            launchedAt: launchDate,
            registeredBundlePath: "/Users/dev/repo",
            launchCountInWindow: -3,
            recentLaunchTimestamps: [
                launchDate.addingTimeInterval(10),
                launchDate,
            ],
            dataSourceState: .healthy
        )
        record.lastCommittedDayIdentifier = "not-a-day"

        let normalized = record.normalized()
        XCTAssertEqual(normalized.launchCountInWindow, 0)
        XCTAssertEqual(
            normalized.recentLaunchTimestamps,
            [launchDate, launchDate.addingTimeInterval(10)]
        )
        XCTAssertNil(normalized.lastCommittedDayIdentifier)
        XCTAssertNil(normalized.registeredBundlePath)
    }
}
