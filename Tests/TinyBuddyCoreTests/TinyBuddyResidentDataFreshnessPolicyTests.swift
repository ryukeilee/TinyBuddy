import Foundation
import XCTest
@testable import TinyBuddyCore

final class TinyBuddyResidentDataFreshnessPolicyTests: XCTestCase {
    private let day = "2026-05-12"
    private let otherDay = "2026-05-11"

    /// Fixed clock: 2026-05-12 09:00:00 UTC.
    private var now: Date {
        Date(timeIntervalSince1970: 1_778_576_400)
    }

    private func input(
        lastSuccessfulRefreshAt: Date? = nil,
        throttle: TimeInterval = 5 * 60,
        committedDayIdentifier: String? = nil,
        committedRevision: Int? = 7,
        lastBoundaryCheckAt: Date? = nil,
        dayIdentifier: String? = nil
    ) -> TinyBuddyResidentDataFreshnessInput {
        TinyBuddyResidentDataFreshnessInput(
            now: now,
            dayIdentifier: dayIdentifier ?? day,
            lastSuccessfulRefreshAt: lastSuccessfulRefreshAt,
            currentThrottleInterval: throttle,
            committedDayIdentifier: committedDayIdentifier,
            committedRevision: committedRevision,
            lastBoundaryCheckAt: lastBoundaryCheckAt
        )
    }

    // MARK: - State

    func testCurrentSnapshotInsideBudgetIsHealthy() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-4 * 60),
                committedDayIdentifier: day,
                lastBoundaryCheckAt: now.addingTimeInterval(-30)
            )
        )

        XCTAssertEqual(assessment.state, .healthy)
        XCTAssertTrue(assessment.isFresh)
        XCTAssertEqual(assessment.refresh, .none)
        XCTAssertTrue(assessment.hasCurrentDaySnapshot)
        XCTAssertEqual(assessment.freshnessBudget, 10 * 60)
    }

    func testExactlyAtBudgetIsStillHealthy() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-10 * 60),
                committedDayIdentifier: day,
                lastBoundaryCheckAt: now
            )
        )

        // Still inside the tolerated budget, so the verdict stays healthy; the
        // missed throttle slot still asks the boundary/wake path for one
        // compensating refresh, which is the cheapest way back to a real slot.
        XCTAssertEqual(assessment.state, .healthy)
        XCTAssertEqual(assessment.refresh, .force(.missedSchedule))
    }

    func testRefreshOlderThanTwiceTheThrottleIsDegraded() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-(2 * 60 * 60) - 1),
                throttle: 60 * 60,
                committedDayIdentifier: day
            )
        )

        XCTAssertEqual(assessment.state, .degraded)
        XCTAssertEqual(assessment.refresh, .force(.staleBeyondBudget))
    }

    func testMaximumThrottleKeepsTheBudgetAtTwoHours() {
        // The budget scales with the throttle but never past two maximum
        // intervals, so residency cannot stretch the freshness window.
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.freshnessBudget(forThrottle: 60 * 60),
            2 * 60 * 60
        )
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.freshnessBudget(forThrottle: 24 * 60 * 60),
            2 * 60 * 60
        )
        XCTAssertEqual(TinyBuddyResidentDataFreshnessPolicy.maximumThrottleInterval, 60 * 60)
    }

    func testMissingTodaySnapshotIsBlockedEvenWithAFreshRefresh() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-10),
                committedDayIdentifier: otherDay
            )
        )

        XCTAssertEqual(assessment.state, .blocked)
        XCTAssertFalse(assessment.hasCurrentDaySnapshot)
        XCTAssertEqual(assessment.refresh, .force(.dayRollover))
    }

    func testNoCommittedSnapshotAtAllIsBlocked() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(lastSuccessfulRefreshAt: now.addingTimeInterval(-10), committedDayIdentifier: nil)
        )

        XCTAssertEqual(assessment.state, .blocked)
        XCTAssertEqual(assessment.refresh, .force(.dayRollover))
    }

    func testCommittedSnapshotWithoutASuccessfulRefreshIsDegraded() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(lastSuccessfulRefreshAt: nil, committedDayIdentifier: day)
        )

        XCTAssertEqual(assessment.state, .degraded)
        XCTAssertEqual(assessment.refresh, .force(.missingSuccessfulRefresh))
    }

    func testFutureRefreshTimestampIsNotTreatedAsFresh() {
        // A clock jump must not turn into "refreshed in the future", which
        // would otherwise keep the source healthy forever.
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(30 * 60),
                committedDayIdentifier: day
            )
        )

        XCTAssertEqual(assessment.state, .degraded)
    }

    func testInvalidDayIdentifierYieldsUnknownInsteadOfGuessing() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-10),
                committedDayIdentifier: day,
                dayIdentifier: "not-a-day"
            )
        )

        XCTAssertEqual(assessment.state, .unknown)
        XCTAssertEqual(assessment.refresh, .none)
        XCTAssertFalse(assessment.boundaryCheckIsDue)
    }

    // MARK: - Refresh decision

    func testMissedSlotWithinBudgetStillForcesOneCompensatingRefresh() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-7 * 60),
                throttle: 5 * 60,
                committedDayIdentifier: day
            )
        )

        XCTAssertEqual(assessment.state, .healthy)
        XCTAssertEqual(assessment.refresh, .force(.missedSchedule))
    }

    func testNonPositiveThrottleDoesNotDisableThePolicy() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-5),
                throttle: 0,
                committedDayIdentifier: day
            )
        )

        XCTAssertEqual(assessment.freshnessBudget, 2)
        XCTAssertEqual(assessment.state, .degraded)
    }

    // MARK: - Boundary checkpoint

    func testBoundaryCheckIsDueWithoutACommittedTodaySnapshot() {
        XCTAssertTrue(
            TinyBuddyResidentDataFreshnessPolicy.boundaryCheckIsDue(
                lastBoundaryCheckAt: now.addingTimeInterval(-1),
                now: now,
                currentThrottleInterval: 5 * 60,
                hasCurrentDaySnapshot: false
            )
        )
    }

    func testBoundaryCheckIsDueOncePerThrottleSlot() {
        XCTAssertFalse(
            TinyBuddyResidentDataFreshnessPolicy.boundaryCheckIsDue(
                lastBoundaryCheckAt: now.addingTimeInterval(-(5 * 60) + 1),
                now: now,
                currentThrottleInterval: 5 * 60,
                hasCurrentDaySnapshot: true
            )
        )
        XCTAssertTrue(
            TinyBuddyResidentDataFreshnessPolicy.boundaryCheckIsDue(
                lastBoundaryCheckAt: now.addingTimeInterval(-5 * 60),
                now: now,
                currentThrottleInterval: 5 * 60,
                hasCurrentDaySnapshot: true
            )
        )
        XCTAssertTrue(
            TinyBuddyResidentDataFreshnessPolicy.boundaryCheckIsDue(
                lastBoundaryCheckAt: nil,
                now: now,
                currentThrottleInterval: 5 * 60,
                hasCurrentDaySnapshot: true
            )
        )
    }

    func testBoundaryCheckTimestampInTheFutureIsTreatedAsOverdue() {
        XCTAssertTrue(
            TinyBuddyResidentDataFreshnessPolicy.boundaryCheckIsDue(
                lastBoundaryCheckAt: now.addingTimeInterval(60 * 60),
                now: now,
                currentThrottleInterval: 60 * 60,
                hasCurrentDaySnapshot: true
            )
        )
    }

    // MARK: - Wake conformance

    func testWakeConformanceRequiresTodayInsideThirtySeconds() {
        let wakeAt = now

        XCTAssertTrue(
            TinyBuddyResidentDataFreshnessPolicy.meetsWakeConformance(
                dayIdentifier: day,
                checkedDayIdentifier: day,
                wakeAt: wakeAt,
                checkedAt: wakeAt.addingTimeInterval(30)
            )
        )
        XCTAssertFalse(
            TinyBuddyResidentDataFreshnessPolicy.meetsWakeConformance(
                dayIdentifier: day,
                checkedDayIdentifier: day,
                wakeAt: wakeAt,
                checkedAt: wakeAt.addingTimeInterval(31)
            )
        )
        XCTAssertFalse(
            TinyBuddyResidentDataFreshnessPolicy.meetsWakeConformance(
                dayIdentifier: day,
                checkedDayIdentifier: otherDay,
                wakeAt: wakeAt,
                checkedAt: wakeAt.addingTimeInterval(5)
            )
        )
        XCTAssertFalse(
            TinyBuddyResidentDataFreshnessPolicy.meetsWakeConformance(
                dayIdentifier: day,
                checkedDayIdentifier: nil,
                wakeAt: wakeAt,
                checkedAt: wakeAt.addingTimeInterval(5)
            )
        )
        XCTAssertFalse(
            TinyBuddyResidentDataFreshnessPolicy.meetsWakeConformance(
                dayIdentifier: day,
                checkedDayIdentifier: day,
                wakeAt: wakeAt,
                checkedAt: wakeAt.addingTimeInterval(-1)
            )
        )
    }

    func testWakeConformanceWindowIsThirtySeconds() {
        XCTAssertEqual(TinyBuddyResidentDataFreshnessPolicy.wakeConformanceWindow, 30)
    }

    // MARK: - Residency mapping

    func testResidencyMappingKeepsTerminalLatches() {
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.residencyState(
                for: .healthy,
                preserving: .blocked
            ),
            .blocked
        )
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.residencyState(
                for: .healthy,
                preserving: .stoppedByUser
            ),
            .stoppedByUser
        )
    }

    func testFreshnessBlockedNeverReusesTheResidencyBlockedLatch() {
        // The residency `.blocked` state is the crash-loop guard's latch. A
        // transient missing snapshot must not freeze the record in it.
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.residencyState(
                for: .blocked,
                preserving: .healthy
            ),
            .degraded
        )
    }

    func testResidencyMappingCarriesTheVerdictForward() {
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.residencyState(for: .healthy, preserving: .degraded),
            .healthy
        )
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.residencyState(for: .degraded, preserving: .healthy),
            .degraded
        )
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.residencyState(for: .unknown, preserving: .healthy),
            .unknown
        )
    }

    // MARK: - Diagnostics

    func testSanitizedDiagnosticLineIsStableAndPathFree() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-90),
                committedDayIdentifier: day,
                committedRevision: 12
            )
        )

        XCTAssertEqual(
            assessment.sanitizedDiagnosticLine,
            "freshness=healthy daySnapshot=committed age=90 budget=600 revision=12 refreshDecision=none"
        )
        XCTAssertFalse(assessment.sanitizedDiagnosticLine.contains("/"))
    }

    func testDiagnosticSummaryNamesTheFreshnessAndResidencySignals() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-20 * 60),
                throttle: 5 * 60,
                committedDayIdentifier: otherDay,
                committedRevision: 4
            )
        )
        let residency = TinyBuddyResidencyRecord(
            launchedAt: now.addingTimeInterval(-3600),
            agentRegistration: .enabled,
            dataSourceState: .degraded
        )

        let summary = TinyBuddyResidentDataFreshnessPolicy.diagnosticSummary(
            for: assessment,
            residency: residency
        )

        XCTAssertTrue(summary.contains("数据源 阻断"))
        XCTAssertTrue(summary.contains("今日快照缺失"))
        // A checkpoint's refresh decision is what it asked for, never a refresh
        // that happened, so it must not be rendered as an accomplished fact.
        XCTAssertFalse(summary.contains("边界补刷"))
        XCTAssertTrue(summary.contains("常驻 enabled"))
    }

    // MARK: - Snapshot-presence revalidation

    func testRevalidatingPresenceTurnsAPreRefreshBlockedVerdictHealthy() {
        let blocked = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-4 * 60),
                throttle: 5 * 60,
                committedDayIdentifier: otherDay,
                committedRevision: 3
            )
        )
        XCTAssertEqual(blocked.state, .blocked)

        let rolledOver = TinyBuddyResidentDataFreshnessPolicy.revalidatingSnapshotPresence(
            blocked,
            hasCurrentDaySnapshot: true,
            committedRevision: 4
        )

        XCTAssertEqual(rolledOver.state, .healthy)
        XCTAssertTrue(rolledOver.hasCurrentDaySnapshot)
        XCTAssertEqual(rolledOver.committedRevision, 4)
        // The decision stays as the checkpoint's own record of what it asked
        // for; only the verdict is recomputed.
        XCTAssertEqual(rolledOver.refresh, .force(.dayRollover))
        XCTAssertEqual(rolledOver.freshnessBudget, blocked.freshnessBudget)
    }

    func testRevalidatingPresenceDowngradesWhenTheRefreshIsStale() {
        let stale = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-3 * 60 * 60),
                throttle: 60 * 60,
                committedDayIdentifier: day
            )
        )

        XCTAssertEqual(stale.state, .degraded)
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.revalidatingSnapshotPresence(
                stale,
                hasCurrentDaySnapshot: true,
                committedRevision: 9
            ).state,
            .degraded
        )
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.revalidatingSnapshotPresence(
                stale,
                hasCurrentDaySnapshot: false,
                committedRevision: nil
            ).state,
            .blocked
        )
    }

    func testRevalidatingPresenceNeverInventsAVerdictForUnknownInput() {
        let unknown = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(dayIdentifier: "not-a-day")
        )

        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.revalidatingSnapshotPresence(
                unknown,
                hasCurrentDaySnapshot: true,
                committedRevision: 1
            ),
            unknown
        )
    }

    func testDiagnosticSummaryUsesHourGranularityForLongAges() {
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            input(
                lastSuccessfulRefreshAt: now.addingTimeInterval(-3 * 60 * 60),
                throttle: 60 * 60,
                committedDayIdentifier: day
            )
        )

        let summary = TinyBuddyResidentDataFreshnessPolicy.diagnosticSummary(
            for: assessment,
            residency: nil
        )

        XCTAssertTrue(summary.contains("今日快照已提交 rev 7"))
        XCTAssertTrue(summary.contains("最后成功刷新 3 小时前"))
    }
}

final class TinyBuddyResidentDataFreshnessCheckpointTests: XCTestCase {
    private func assessment(
        committedDayIdentifier: String,
        lastSuccessfulRefreshAt: Date?,
        lastBoundaryCheckAt: Date?
    ) -> TinyBuddyResidentDataFreshnessAssessment {
        TinyBuddyResidentDataFreshnessPolicy.evaluate(
            TinyBuddyResidentDataFreshnessInput(
                now: Date(timeIntervalSince1970: 1_778_576_400),
                dayIdentifier: "2026-05-12",
                lastSuccessfulRefreshAt: lastSuccessfulRefreshAt,
                currentThrottleInterval: 5 * 60,
                committedDayIdentifier: committedDayIdentifier,
                committedRevision: 3,
                lastBoundaryCheckAt: lastBoundaryCheckAt
            )
        )
    }

    func testCheckpointRoundTripsThroughNotificationUserInfo() {
        let checkpoint = TinyBuddyResidentDataFreshnessCheckpoint(
            trigger: .dayBoundary,
            dayIdentifier: "2026-05-12",
            assessment: assessment(
                committedDayIdentifier: "2026-05-12",
                lastSuccessfulRefreshAt: Date(timeIntervalSince1970: 1_778_576_100),
                lastBoundaryCheckAt: nil
            )
        )

        let decoded = TinyBuddyResidentDataFreshnessCheckpoint(userInfo: checkpoint.userInfo)

        XCTAssertEqual(decoded, checkpoint)
        XCTAssertEqual(decoded?.trigger, .dayBoundary)
        XCTAssertEqual(decoded?.assessment.state, .healthy)
    }

    func testDecodingRejectsForeignOrMissingPayloads() {
        XCTAssertNil(TinyBuddyResidentDataFreshnessCheckpoint(userInfo: nil))
        XCTAssertNil(TinyBuddyResidentDataFreshnessCheckpoint(userInfo: [:]))
        XCTAssertNil(
            TinyBuddyResidentDataFreshnessCheckpoint(
                userInfo: [TinyBuddyResidentDataFreshnessCheckpoint.userInfoKey: "not a checkpoint"]
            )
        )
    }

    func testNotificationNameIsStable() {
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessCheckpoint.notificationName.rawValue,
            "TinyBuddy.residentDataFreshnessCheckpoint"
        )
    }

    func testWakeCheckpointCarriesTheMissingSnapshotVerdict() {
        let checkpoint = TinyBuddyResidentDataFreshnessCheckpoint(
            trigger: .wake,
            dayIdentifier: "2026-05-12",
            assessment: assessment(
                committedDayIdentifier: "2026-05-11",
                lastSuccessfulRefreshAt: Date(timeIntervalSince1970: 1_778_576_100),
                lastBoundaryCheckAt: nil
            )
        )

        XCTAssertEqual(checkpoint.assessment.state, .blocked)
        XCTAssertEqual(
            checkpoint.assessment.refresh,
            .force(.dayRollover)
        )
        XCTAssertTrue(checkpoint.assessment.boundaryCheckIsDue)
    }
}

final class TinyBuddyResidentDataFreshnessBudgetTests: XCTestCase {
    func testThrottleInverseRoundTripsTheBudget() {
        for throttle: TimeInterval in [1, 60, 300, 600, 1200, 1800, 3600, 86_400] {
            let budget = TinyBuddyResidentDataFreshnessPolicy.freshnessBudget(forThrottle: throttle)
            let recovered = TinyBuddyResidentDataFreshnessPolicy.throttleInterval(forBudget: budget)
            XCTAssertEqual(
                TinyBuddyResidentDataFreshnessPolicy.freshnessBudget(forThrottle: recovered),
                budget,
                "throttle \(throttle) must round-trip through its budget"
            )
        }
    }

    func testThrottleInverseKeepsTheHardCeiling() {
        // A budget can never describe a throttle larger than the maximum, so the
        // inverse stays clamped even for an over-sized budget.
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.throttleInterval(
                forBudget: 24 * 60 * 60
            ),
            TinyBuddyResidentDataFreshnessPolicy.maximumThrottleInterval
        )
    }

    func testThrottleInverseDoesNotDropTheBudgetMultiplier() {
        // A discriminating case: budget 120 s describes a 60 s throttle, so the
        // budget a republished verdict is judged against stays 120 s — never
        // 240 s. Dropping the multiplier from the inverse would keep an age of
        // 200 s healthy instead of degraded.
        let throttle = TinyBuddyResidentDataFreshnessPolicy.throttleInterval(forBudget: 120)
        XCTAssertEqual(throttle, 60)
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.freshnessBudget(forThrottle: throttle),
            120
        )
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            TinyBuddyResidentDataFreshnessInput(
                now: Date(timeIntervalSince1970: 2_000_000),
                dayIdentifier: "2033-05-18",
                lastSuccessfulRefreshAt: Date(timeIntervalSince1970: 2_000_000 - 200),
                currentThrottleInterval: throttle,
                committedDayIdentifier: "2033-05-18",
                committedRevision: 1,
                lastBoundaryCheckAt: Date(timeIntervalSince1970: 2_000_000)
            )
        )
        XCTAssertEqual(assessment.freshnessBudget, 120)
        XCTAssertEqual(assessment.state, .degraded)
    }

    func testInvalidBudgetsFallBackToOneSecond() {
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.throttleInterval(forBudget: 0),
            1
        )
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.throttleInterval(forBudget: -60),
            1
        )
        XCTAssertEqual(
            TinyBuddyResidentDataFreshnessPolicy.throttleInterval(forBudget: .infinity),
            1
        )
    }
}

final class GitActivityRefreshOutcomeSuccessTests: XCTestCase {
    func testOnlySucceededAndPartialCountAsSuccessful() {
        XCTAssertTrue(GitActivityRefreshOutcome.succeeded.countsAsSuccessfulRefresh)
        XCTAssertTrue(GitActivityRefreshOutcome.partial.countsAsSuccessfulRefresh)
        // A skipped or failed refresh must never advance a successful-refresh
        // watermark or overwrite committed data.
        XCTAssertFalse(GitActivityRefreshOutcome.skipped.countsAsSuccessfulRefresh)
        XCTAssertFalse(GitActivityRefreshOutcome.failed.countsAsSuccessfulRefresh)
    }
}
