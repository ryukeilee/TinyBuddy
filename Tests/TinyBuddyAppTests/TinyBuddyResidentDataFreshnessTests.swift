import Foundation
import XCTest
@testable import TinyBuddy
@testable import TinyBuddyCore

private final class ResidentFreshnessClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) {
        self.date = date
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func set(_ date: Date) {
        lock.lock()
        defer { lock.unlock() }
        self.date = date
    }
}

@MainActor
private struct ResidentFreshnessHarness {
    let clock: ResidentFreshnessClock
    let defaults: UserDefaults
    let suiteName: String
    let combinedSnapshotStore: TinyBuddyCombinedSnapshotStore
    let refreshStatusStore: GitActivityRefreshStatusStore
    let residencyRecordStore: TinyBuddyResidencyRecordStore
    let notificationCenter: NotificationCenter
    let timeEnvironment: TinyBuddyTimeEnvironment
    let viewModel: PetViewModel

    var dayIdentifier: String {
        timeEnvironment.capture()!.dayIdentifier
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
final class TinyBuddyResidentDataFreshnessTests: XCTestCase {
    private let currentThrottleInterval: TimeInterval = 60

    // MARK: - Checkpoint persistence

    func testDayBoundaryCheckpointPersistsHandlingTimeAndTodaysCommittedIdentity() async throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        let committedSnapshot = try XCTUnwrap(
            harness.combinedSnapshotStore.readValidated(
                expectedDayIdentifier: harness.dayIdentifier
            ).snapshot
        )
        let handledAt = harness.clock.now.addingTimeInterval(300)
        harness.clock.set(handledAt)
        // A successful refresh inside the budget is what makes today's committed
        // snapshot trustworthy; the published verdict is re-derived from these
        // live facts rather than replayed from the checkpoint.
        harness.refreshStatusStore.save(
            GitActivityRefreshStatus(
                refreshedAt: handledAt.addingTimeInterval(-30),
                trigger: .timer,
                outcome: .succeeded,
                diagnostic: nil
            )
        )
        // The assessment's clock is deliberately unrelated to the handling
        // clock; the residency timestamp must come from the injected provider.
        let assessment = makeAssessment(
            state: .healthy,
            dayIdentifier: harness.dayIdentifier,
            now: handledAt.addingTimeInterval(3_600),
            committedRevision: 0
        )

        await postCheckpoint(
            TinyBuddyResidentDataFreshnessCheckpoint(
                trigger: .dayBoundary,
                dayIdentifier: harness.dayIdentifier,
                assessment: assessment
            ),
            to: harness
        )

        let record = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(record.lastBoundaryCheckAt, handledAt)
        XCTAssertEqual(record.lastCommittedDayIdentifier, committedSnapshot.dayIdentifier)
        XCTAssertEqual(record.lastCommittedRevision, Int(committedSnapshot.revision))
        XCTAssertEqual(record.dataSourceState, .healthy)
        XCTAssertEqual(record.schemaVersion, TinyBuddyResidencyRecord.currentSchemaVersion)
        XCTAssertEqual(record.instanceRole, .primary)
        XCTAssertEqual(record.launchedAt, handledAt)
        XCTAssertEqual(record.launchSource, .unknown)
        XCTAssertNil(record.lastHeartbeatAt)
        XCTAssertEqual(record.agentRegistration, .notRegistered)
        XCTAssertNil(record.registeredBundlePath)
        XCTAssertEqual(record.launchCountInWindow, 1)
        XCTAssertEqual(record.recentLaunchTimestamps, [])
        XCTAssertNil(record.lastHandoverAt)

        let payload = try XCTUnwrap(
            harness.defaults.dictionaryRepresentation()[TinyBuddyResidencyRecord.key]
                as? [String: Any]
        )
        XCTAssertTrue(Set(payload.keys).isSubset(of: Set(TinyBuddyResidencyRecord.Key.all)))
    }

    func testYesterdaysCheckpointDoesNotOverwriteTodaysCommittedIdentity() async throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        let today = harness.dayIdentifier
        await postCheckpoint(
            makeCheckpoint(trigger: .dayBoundary, state: .healthy, dayIdentifier: today, to: harness),
            to: harness
        )
        let todayRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        let committedBefore = try XCTUnwrap(
            harness.combinedSnapshotStore.readValidated(expectedDayIdentifier: today).snapshot
        )
        let handledAt = harness.clock.now.addingTimeInterval(60)
        harness.clock.set(handledAt)

        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .blocked,
                dayIdentifier: "2026-07-03",
                to: harness
            ),
            to: harness
        )

        let record = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(record.lastBoundaryCheckAt, handledAt)
        XCTAssertEqual(record.lastCommittedDayIdentifier, todayRecord.lastCommittedDayIdentifier)
        XCTAssertEqual(record.lastCommittedRevision, todayRecord.lastCommittedRevision)
        XCTAssertEqual(record.dataSourceState, .degraded)
        let committedAfter = try XCTUnwrap(
            harness.combinedSnapshotStore.readValidated(expectedDayIdentifier: today).snapshot
        )
        XCTAssertEqual(committedAfter, committedBefore)
    }

    func testBlockedAndStoppedByUserResidencyLatchesSurviveHealthyFreshness() async throws {
        for latch in [
            TinyBuddyResidencyRecord.DataSourceState.blocked,
            .stoppedByUser
        ] {
            let original = makeResidencyRecord(state: latch)
            let harness = makeHarness(seedRecord: original)
            defer { harness.cleanup() }
            let committedSnapshot = try XCTUnwrap(
                harness.combinedSnapshotStore.readValidated(
                    expectedDayIdentifier: harness.dayIdentifier
                ).snapshot
            )
            let handledAt = harness.clock.now.addingTimeInterval(120)
            harness.clock.set(handledAt)

            await postCheckpoint(
                makeCheckpoint(
                    trigger: .dayBoundary,
                    state: .healthy,
                    dayIdentifier: harness.dayIdentifier,
                    to: harness
                ),
                to: harness
            )

            var expected = original
            expected.lastBoundaryCheckAt = handledAt
            expected.lastCommittedDayIdentifier = committedSnapshot.dayIdentifier
            expected.lastCommittedRevision = Int(committedSnapshot.revision)
            expected.dataSourceState = latch
            XCTAssertEqual(harness.residencyRecordStore.loadRecord(), expected)
        }
    }

    func testFreshnessBlockedMapsToDegradedWithoutLatchingResidencyBlocked() async throws {
        let harness = makeHarness(seedRecord: makeResidencyRecord(state: .healthy))
        defer { harness.cleanup() }

        // No committed snapshot for today: the freshness verdict is blocked, but
        // the residency `.blocked` latch belongs to the crash-loop guard, so the
        // record must show `degraded` rather than inheriting the latch.
        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .blocked,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )
        XCTAssertEqual(
            harness.residencyRecordStore.loadRecord()?.dataSourceState,
            .degraded
        )

        // Today's snapshot commits and a successful refresh lands inside the
        // budget, so the same record has to recover to `healthy`.
        let todaySnapshot = TinyBuddySnapshot(
            status: harness.viewModel.status,
            stats: DailyStats(
                dayIdentifier: harness.dayIdentifier,
                focusCount: 0,
                completionCount: 0
            )
        )
        XCTAssertTrue(
            harness.combinedSnapshotStore.updateActivitySlice(
                GitTodayActivitySnapshot(focusBlockCount: 0, commitCount: 1),
                activityRevision: 1,
                fallbackSnapshot: todaySnapshot
            ).didPersist
        )
        harness.refreshStatusStore.save(
            GitActivityRefreshStatus(
                refreshedAt: harness.clock.now.addingTimeInterval(-30),
                trigger: .timer,
                outcome: .succeeded,
                diagnostic: nil
            )
        )
        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .healthy,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )
        XCTAssertEqual(
            harness.residencyRecordStore.loadRecord()?.dataSourceState,
            .healthy
        )
    }

    func testRepeatedSameDayCheckpointsAreIdempotentAndRevisionNeverRegresses() async throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        await postCheckpoint(
            makeCheckpoint(
                trigger: .dayBoundary,
                state: .healthy,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )
        let firstRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())

        let update = harness.combinedSnapshotStore.updateActivitySlice(
            GitTodayActivitySnapshot(focusBlockCount: 2, commitCount: 3),
            activityRevision: 1,
            fallbackSnapshot: TinyBuddySnapshot(
                status: harness.viewModel.status,
                stats: harness.viewModel.stats
            )
        )
        XCTAssertTrue(update.didPersist)
        let latestCommitted = try XCTUnwrap(update.snapshot)
        harness.clock.set(harness.clock.now.addingTimeInterval(60))
        let secondCheckpoint = TinyBuddyResidentDataFreshnessCheckpoint(
            trigger: .wake,
            dayIdentifier: harness.dayIdentifier,
            assessment: makeAssessment(
                state: .healthy,
                dayIdentifier: harness.dayIdentifier,
                now: harness.clock.now,
                committedRevision: 0
            )
        )
        await postCheckpoint(secondCheckpoint, to: harness)
        let secondRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(secondRecord.lastCommittedRevision, Int(latestCommitted.revision))
        XCTAssertGreaterThan(
            secondRecord.lastCommittedRevision ?? -1,
            firstRecord.lastCommittedRevision ?? -1
        )

        await postCheckpoint(secondCheckpoint, to: harness)
        XCTAssertEqual(harness.residencyRecordStore.loadRecord(), secondRecord)
    }

    func testCheckpointDoesNotRegressAnExistingHigherSameDayRevision() async throws {
        let today = "2026-07-04"
        let record = makeResidencyRecord(state: .healthy)
        var seededRecord = record
        seededRecord.lastCommittedDayIdentifier = today
        seededRecord.lastCommittedRevision = Int.max
        let harness = makeHarness(seedRecord: seededRecord)
        defer { harness.cleanup() }

        await postCheckpoint(
            makeCheckpoint(trigger: .dayBoundary, state: .healthy, dayIdentifier: today, to: harness),
            to: harness
        )

        let persisted = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(persisted.lastCommittedDayIdentifier, today)
        XCTAssertEqual(persisted.lastCommittedRevision, Int.max)
    }

    // MARK: - Diagnostics and time-environment commits

    func testPublishedSummaryContainsFreshnessVerdictAndNoPaths() async throws {
        let harness = makeHarness(seedRecord: makeResidencyRecord(state: .healthy))
        defer { harness.cleanup() }

        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .blocked,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )

        let summary = try XCTUnwrap(harness.viewModel.residentDataFreshnessSummary)
        XCTAssertTrue(summary.contains("数据源 降级"))
        XCTAssertTrue(summary.contains("今日快照已提交"))
        XCTAssertFalse(summary.contains("今日快照缺失"))
        XCTAssertFalse(summary.contains("/"))
        XCTAssertFalse(summary.contains("file://"))
        XCTAssertFalse(summary.contains("/Users/"))
    }

    func testCommittedSnapshotReloadRefreshesSummaryFromLatestCheckpoint() async throws {
        let harness = makeHarness(seedRecord: makeResidencyRecord(state: .healthy))
        defer { harness.cleanup() }
        await postCheckpoint(
            makeCheckpoint(
                trigger: .dayBoundary,
                state: .healthy,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )
        XCTAssertTrue(
            harness.viewModel.residentDataFreshnessSummary?.contains("常驻 requiresApproval") == true
        )

        var updatedRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        updatedRecord.agentRegistration = .enabled
        XCTAssertTrue(harness.residencyRecordStore.save(updatedRecord))
        harness.notificationCenter.post(
            name: .tinyBuddyTimeEnvironmentDidChange,
            object: nil,
            userInfo: lifecycleUserInfo(generation: 1, sequence: 1)
        )
        await Task.yield()

        XCTAssertTrue(
            harness.viewModel.residentDataFreshnessSummary?.contains("常驻 enabled") == true
        )
    }

    func testInitialCommittedSnapshotUpdatesExistingResidencyWithoutBoundaryCheck() throws {
        let seededRecord = makeResidencyRecord(state: .healthy)
        let harness = makeHarness(seedRecord: seededRecord)
        defer { harness.cleanup() }
        let committedSnapshot = try XCTUnwrap(
            harness.combinedSnapshotStore.readValidated(
                expectedDayIdentifier: harness.dayIdentifier
            ).snapshot
        )

        var expected = seededRecord
        expected.lastCommittedDayIdentifier = committedSnapshot.dayIdentifier
        expected.lastCommittedRevision = Int(committedSnapshot.revision)
        XCTAssertEqual(harness.residencyRecordStore.loadRecord(), expected)
    }

    func testCommittedTodaySnapshotUpdatesResidencyAfterYesterdaysWakeCheckpoint() async throws {
        let yesterday = makeDate(year: 2026, month: 7, day: 3, hour: 23, minute: 59)
        let harness = makeHarness(now: yesterday)
        defer { harness.cleanup() }
        let previousDay = harness.dayIdentifier
        let previousSnapshot = try XCTUnwrap(
            harness.combinedSnapshotStore.readValidated(
                expectedDayIdentifier: previousDay
            ).snapshot
        )
        let today = makeDate(year: 2026, month: 7, day: 4, hour: 0, minute: 1)
        harness.clock.set(today)

        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .healthy,
                dayIdentifier: previousDay,
                to: harness
            ),
            to: harness
        )
        let checkpointRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(checkpointRecord.lastCommittedDayIdentifier, previousDay)
        XCTAssertEqual(checkpointRecord.lastCommittedRevision, Int(previousSnapshot.revision))
        XCTAssertEqual(checkpointRecord.lastBoundaryCheckAt, today)

        var registeredRecord = checkpointRecord
        registeredRecord.agentRegistration = .enabled
        XCTAssertTrue(harness.residencyRecordStore.save(registeredRecord))
        let todaySnapshot = TinyBuddySnapshot(
            status: harness.viewModel.status,
            stats: DailyStats(
                dayIdentifier: harness.dayIdentifier,
                focusCount: 0,
                completionCount: 0
            )
        )
        let update = harness.combinedSnapshotStore.updateActivitySlice(
            GitTodayActivitySnapshot(focusBlockCount: 0, commitCount: 1),
            activityRevision: 1,
            fallbackSnapshot: todaySnapshot
        )
        XCTAssertTrue(update.didPersist)
        let committedToday = try XCTUnwrap(update.snapshot)
        await postCommittedSnapshot(to: harness, generation: 1, sequence: 1)

        let todayRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(todayRecord.lastCommittedDayIdentifier, harness.dayIdentifier)
        XCTAssertEqual(todayRecord.lastCommittedRevision, Int(committedToday.revision))
        XCTAssertEqual(todayRecord.lastBoundaryCheckAt, today)
        XCTAssertTrue(
            harness.viewModel.residentDataFreshnessSummary?.contains("常驻 enabled") == true
        )

        var higherRevisionRecord = todayRecord
        higherRevisionRecord.lastCommittedRevision = Int.max
        XCTAssertTrue(harness.residencyRecordStore.save(higherRevisionRecord))
        await postCommittedSnapshot(to: harness, generation: 1, sequence: 2)
        let finalRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(finalRecord.lastCommittedDayIdentifier, harness.dayIdentifier)
        XCTAssertEqual(finalRecord.lastCommittedRevision, Int.max)
        XCTAssertEqual(finalRecord.lastBoundaryCheckAt, today)
    }

    func testBlockedCheckpointSummaryRevalidatesAfterRolloverCommit() async throws {
        let yesterday = makeDate(year: 2026, month: 7, day: 3, hour: 23, minute: 59)
        let harness = makeHarness(now: yesterday)
        defer { harness.cleanup() }
        let today = makeDate(year: 2026, month: 7, day: 4, hour: 0, minute: 1)
        harness.clock.set(today)

        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .blocked,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )
        let preCommitSummary = try XCTUnwrap(harness.viewModel.residentDataFreshnessSummary)
        XCTAssertTrue(preCommitSummary.contains("数据源 阻断"))
        XCTAssertTrue(preCommitSummary.contains("今日快照缺失"))
        XCTAssertFalse(preCommitSummary.contains("/"))
        let checkpointRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertNil(checkpointRecord.lastCommittedDayIdentifier)
        XCTAssertEqual(checkpointRecord.lastBoundaryCheckAt, today)

        let todaySnapshot = TinyBuddySnapshot(
            status: harness.viewModel.status,
            stats: DailyStats(
                dayIdentifier: harness.dayIdentifier,
                focusCount: 0,
                completionCount: 0
            )
        )
        let update = harness.combinedSnapshotStore.updateActivitySlice(
            GitTodayActivitySnapshot(focusBlockCount: 0, commitCount: 1),
            activityRevision: 1,
            fallbackSnapshot: todaySnapshot
        )
        XCTAssertTrue(update.didPersist)
        let committedToday = try XCTUnwrap(update.snapshot)
        // A real rollover refresh succeeded before the commit notification, so
        // the republished verdict must describe a fresh, committed day.
        harness.refreshStatusStore.save(
            GitActivityRefreshStatus(
                refreshedAt: today,
                trigger: .timeEnvironmentChanged,
                outcome: .succeeded,
                diagnostic: nil
            )
        )
        await postCommittedSnapshot(to: harness, generation: 1, sequence: 1)

        let summary = try XCTUnwrap(harness.viewModel.residentDataFreshnessSummary)
        XCTAssertTrue(summary.contains("今日快照已提交 rev \(Int(committedToday.revision))"))
        XCTAssertFalse(summary.contains("数据源 阻断"))
        XCTAssertFalse(summary.contains("今日快照缺失"))
        XCTAssertFalse(summary.contains("边界补刷"))
        XCTAssertFalse(summary.contains("/"))
        let record = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(record.lastCommittedDayIdentifier, harness.dayIdentifier)
        XCTAssertEqual(record.lastCommittedRevision, Int(committedToday.revision))
        XCTAssertEqual(record.lastBoundaryCheckAt, today)
        // The persisted verdict must move with the fresh day instead of
        // reporting yesterday's rollover problem until the next checkpoint.
        XCTAssertEqual(record.dataSourceState, .healthy)
        XCTAssertTrue(summary.contains("数据源 健康"))
    }

    func testRolloverCommitWithoutASuccessfulRefreshStaysDegraded() async throws {
        let yesterday = makeDate(year: 2026, month: 7, day: 3, hour: 23, minute: 59)
        let harness = makeHarness(now: yesterday)
        defer { harness.cleanup() }
        let today = makeDate(year: 2026, month: 7, day: 4, hour: 0, minute: 1)
        harness.clock.set(today)
        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .blocked,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )

        let todaySnapshot = TinyBuddySnapshot(
            status: harness.viewModel.status,
            stats: DailyStats(
                dayIdentifier: harness.dayIdentifier,
                focusCount: 0,
                completionCount: 0
            )
        )
        XCTAssertTrue(
            harness.combinedSnapshotStore.updateActivitySlice(
                GitTodayActivitySnapshot(focusBlockCount: 0, commitCount: 1),
                activityRevision: 1,
                fallbackSnapshot: todaySnapshot
            ).didPersist
        )
        await postCommittedSnapshot(to: harness, generation: 1, sequence: 1)

        // Committed for today, but no successful refresh is on record, so the
        // data cannot be vouched for: degraded, never silently healthy.
        let summary = try XCTUnwrap(harness.viewModel.residentDataFreshnessSummary)
        XCTAssertTrue(summary.contains("数据源 降级"))
        XCTAssertTrue(summary.contains("无成功刷新记录"))
        XCTAssertFalse(summary.contains("今日快照缺失"))
        XCTAssertFalse(summary.contains("/"))
        let record = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(record.dataSourceState, .degraded)
    }

    func testFailedAndSkippedRefreshStatusesDoNotBlockTimeEnvironmentCommit() async throws {
        for outcome in [GitActivityRefreshOutcome.failed, .skipped] {
            let yesterday = makeDate(year: 2026, month: 7, day: 3, hour: 23, minute: 59)
            let harness = makeHarness(now: yesterday)
            defer { harness.cleanup() }
            let previousSnapshot = try XCTUnwrap(
                harness.combinedSnapshotStore.readValidated(
                    expectedDayIdentifier: harness.dayIdentifier
                ).snapshot
            )
            let today = makeDate(year: 2026, month: 7, day: 4, hour: 0, minute: 1)
            harness.clock.set(today)
            await postCheckpoint(
                makeCheckpoint(
                    trigger: .timeEnvironmentChanged,
                    state: .blocked,
                    dayIdentifier: harness.dayIdentifier,
                    to: harness
                ),
                to: harness
            )
            let diagnostic: GitActivityRefreshDiagnostic? = outcome == .failed
                ? GitActivityRefreshDiagnostic(
                    source: .gitActivityRefresh,
                    stage: .scriptExecution,
                    reason: .scriptExecutionFailed
                )
                : nil
            harness.refreshStatusStore.save(
                GitActivityRefreshStatus(
                    refreshedAt: today,
                    trigger: .timeEnvironmentChanged,
                    outcome: outcome,
                    diagnostic: diagnostic
                )
            )

            harness.notificationCenter.post(
                name: .tinyBuddyTimeEnvironmentDidChange,
                object: nil,
                userInfo: lifecycleUserInfo(generation: 1, sequence: 1)
            )
            await Task.yield()

            let committedToday = try XCTUnwrap(
                harness.combinedSnapshotStore.readValidated(
                    expectedDayIdentifier: harness.dayIdentifier
                ).snapshot
            )
            XCTAssertEqual(committedToday.dayIdentifier, harness.dayIdentifier)
            XCTAssertGreaterThan(committedToday.revision, previousSnapshot.revision)
            XCTAssertEqual(harness.viewModel.refreshDiagnostics.outcome, outcome)
            let summary = try XCTUnwrap(harness.viewModel.residentDataFreshnessSummary)
            XCTAssertTrue(summary.contains("数据源 降级"))
            XCTAssertTrue(
                summary.contains("今日快照已提交 rev \(Int(committedToday.revision))")
            )
            XCTAssertFalse(summary.contains("数据源 阻断"))
            XCTAssertFalse(summary.contains("今日快照缺失"))
            XCTAssertFalse(summary.contains("/"))
        }
    }

    func testSupersededDayCheckpointPreservesTodaysIdentityAfterRollover() async throws {
        let yesterday = makeDate(year: 2026, month: 7, day: 3, hour: 23, minute: 59)
        let harness = makeHarness(now: yesterday)
        defer { harness.cleanup() }
        let previousDay = harness.dayIdentifier
        await postCheckpoint(
            makeCheckpoint(
                trigger: .dayBoundary,
                state: .healthy,
                dayIdentifier: previousDay,
                to: harness
            ),
            to: harness
        )

        harness.clock.set(makeDate(year: 2026, month: 7, day: 4, hour: 0, minute: 1))
        harness.notificationCenter.post(
            name: .tinyBuddyTimeEnvironmentDidChange,
            object: nil,
            userInfo: lifecycleUserInfo(generation: 1, sequence: 1)
        )
        await Task.yield()
        await Task.yield()
        await postCheckpoint(
            makeCheckpoint(
                trigger: .dayBoundary,
                state: .healthy,
                dayIdentifier: harness.dayIdentifier,
                to: harness
            ),
            to: harness
        )
        let todayRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        let todaySnapshot = try XCTUnwrap(
            harness.combinedSnapshotStore.readValidated(
                expectedDayIdentifier: harness.dayIdentifier
            ).snapshot
        )
        XCTAssertEqual(todayRecord.lastCommittedDayIdentifier, harness.dayIdentifier)

        harness.clock.set(harness.clock.now.addingTimeInterval(30))
        await postCheckpoint(
            makeCheckpoint(
                trigger: .wake,
                state: .blocked,
                dayIdentifier: previousDay,
                to: harness
            ),
            to: harness
        )

        let finalRecord = try XCTUnwrap(harness.residencyRecordStore.loadRecord())
        XCTAssertEqual(finalRecord.lastCommittedDayIdentifier, harness.dayIdentifier)
        XCTAssertEqual(finalRecord.lastCommittedRevision, todayRecord.lastCommittedRevision)
        XCTAssertEqual(finalRecord.lastBoundaryCheckAt, harness.clock.now)
        XCTAssertEqual(
            harness.combinedSnapshotStore.readValidated(
                expectedDayIdentifier: harness.dayIdentifier
            ).snapshot,
            todaySnapshot
        )
    }

    // MARK: - Harness

    private func makeHarness(
        now: Date? = nil,
        seedRecord: TinyBuddyResidencyRecord? = nil
    ) -> ResidentFreshnessHarness {
        let suiteName = "TinyBuddyResidentDataFreshnessTests.\(UUID().uuidString)"
        let defaults = try! XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let clock = ResidentFreshnessClock(
            now ?? makeDate(year: 2026, month: 7, day: 4, hour: 8, minute: 0)
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.locale = Locale(identifier: "zh_CN")
        let timeEnvironment = TinyBuddyTimeEnvironment(
            calendar: calendar,
            dateProvider: { clock.now }
        )
        let store = DailyStatsStore(userDefaults: defaults, timeEnvironment: timeEnvironment)
        let combinedSnapshotStore = store.makeCombinedSnapshotStore()
        let refreshStatusStore = GitActivityRefreshStatusStore(
            userDefaults: defaults,
            timeEnvironment: timeEnvironment
        )
        let residencyRecordStore = TinyBuddyResidencyRecordStore(userDefaults: defaults)
        if let seedRecord {
            XCTAssertTrue(residencyRecordStore.save(seedRecord))
        }
        let notificationCenter = NotificationCenter()
        let onboardingStore = TinyBuddyOnboardingStore(
            userDefaults: defaults,
            sharedDefaults: defaults
        )
        _ = onboardingStore.markCompleted()
        let viewModel = PetViewModel(
            onboardingStore: onboardingStore,
            store: store,
            activityStore: GitTodayActivityStore(
                focusBlockCountStore: GitTodayFocusBlockCountStore(
                    userDefaults: defaults,
                    timeEnvironment: timeEnvironment,
                    sharedFallbacksEnabled: false
                ),
                commitCountStore: GitTodayCommitCountStore(
                    userDefaults: defaults,
                    timeEnvironment: timeEnvironment,
                    sharedFallbacksEnabled: false
                ),
                recentProjectStore: GitTodayRecentProjectStore(
                    userDefaults: defaults,
                    timeEnvironment: timeEnvironment,
                    sharedFallbacksEnabled: false
                ),
                timeEnvironment: timeEnvironment,
                timeScopeTokenProvider: { nil }
            ),
            combinedSnapshotStore: combinedSnapshotStore,
            refreshStatusStore: refreshStatusStore,
            residencyRecordStore: residencyRecordStore,
            notificationCenter: notificationCenter,
            timeEnvironment: timeEnvironment,
            dateProvider: { clock.now },
            widgetReloader: {}
        )
        return ResidentFreshnessHarness(
            clock: clock,
            defaults: defaults,
            suiteName: suiteName,
            combinedSnapshotStore: combinedSnapshotStore,
            refreshStatusStore: refreshStatusStore,
            residencyRecordStore: residencyRecordStore,
            notificationCenter: notificationCenter,
            timeEnvironment: timeEnvironment,
            viewModel: viewModel
        )
    }

    private func makeResidencyRecord(
        state: TinyBuddyResidencyRecord.DataSourceState
    ) -> TinyBuddyResidencyRecord {
        let launchedAt = makeDate(year: 2026, month: 7, day: 2, hour: 9, minute: 0)
        return TinyBuddyResidencyRecord(
            instanceRole: .secondary,
            launchedAt: launchedAt,
            launchSource: .user,
            lastHeartbeatAt: launchedAt.addingTimeInterval(30),
            lastBoundaryCheckAt: launchedAt.addingTimeInterval(60),
            lastCommittedDayIdentifier: "2026-07-03",
            lastCommittedRevision: 4,
            agentRegistration: .requiresApproval,
            registeredBundlePath: "/Applications/TinyBuddy.app",
            launchCountInWindow: 3,
            recentLaunchTimestamps: [
                launchedAt.addingTimeInterval(-120),
                launchedAt.addingTimeInterval(-60)
            ],
            lastHandoverAt: launchedAt.addingTimeInterval(90),
            dataSourceState: state
        )
    }

    private func makeCheckpoint(
        trigger: TinyBuddyResidentDataFreshnessCheckpoint.Trigger,
        state: TinyBuddyResidentDataFreshnessState,
        dayIdentifier: String,
        to harness: ResidentFreshnessHarness
    ) -> TinyBuddyResidentDataFreshnessCheckpoint {
        TinyBuddyResidentDataFreshnessCheckpoint(
            trigger: trigger,
            dayIdentifier: dayIdentifier,
            assessment: makeAssessment(
                state: state,
                dayIdentifier: dayIdentifier,
                now: harness.clock.now,
                committedRevision: nil
            )
        )
    }

    private func makeAssessment(
        state: TinyBuddyResidentDataFreshnessState,
        dayIdentifier: String,
        now: Date,
        committedRevision: Int?
    ) -> TinyBuddyResidentDataFreshnessAssessment {
        let lastSuccessfulRefreshAt: Date?
        let committedDayIdentifier: String?
        switch state {
        case .healthy:
            lastSuccessfulRefreshAt = now
            committedDayIdentifier = dayIdentifier
        case .degraded:
            lastSuccessfulRefreshAt = now.addingTimeInterval(-3_600)
            committedDayIdentifier = dayIdentifier
        case .blocked:
            lastSuccessfulRefreshAt = nil
            committedDayIdentifier = nil
        case .unknown:
            lastSuccessfulRefreshAt = nil
            committedDayIdentifier = dayIdentifier
        }
        return TinyBuddyResidentDataFreshnessPolicy.evaluate(
            TinyBuddyResidentDataFreshnessInput(
                now: now,
                dayIdentifier: state == .unknown ? "invalid" : dayIdentifier,
                lastSuccessfulRefreshAt: lastSuccessfulRefreshAt,
                currentThrottleInterval: currentThrottleInterval,
                committedDayIdentifier: committedDayIdentifier,
                committedRevision: committedRevision,
                lastBoundaryCheckAt: nil
            )
        )
    }

    private func postCheckpoint(
        _ checkpoint: TinyBuddyResidentDataFreshnessCheckpoint,
        to harness: ResidentFreshnessHarness
    ) async {
        harness.notificationCenter.post(
            name: TinyBuddyResidentDataFreshnessCheckpoint.notificationName,
            object: nil,
            userInfo: checkpoint.userInfo
        )
        await Task.yield()
        await Task.yield()
    }

    private func postCommittedSnapshot(
        to harness: ResidentFreshnessHarness,
        generation: Int,
        sequence: Int
    ) async {
        harness.notificationCenter.post(
            name: .gitActivitySnapshotDidChange,
            object: nil,
            userInfo: lifecycleUserInfo(generation: generation, sequence: sequence)
        )
        await Task.yield()
        await Task.yield()
    }

    private func lifecycleUserInfo(generation: Int, sequence: Int) -> [AnyHashable: Any] {
        [
            TinyBuddyLifecycleNotification.generationKey: generation,
            TinyBuddyLifecycleNotification.sequenceKey: sequence
        ]
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        ))!
    }
}
