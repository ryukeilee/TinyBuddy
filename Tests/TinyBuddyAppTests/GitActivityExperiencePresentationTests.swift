import Foundation
import XCTest
@testable import TinyBuddy
@testable import TinyBuddyCore

final class GitActivityExperiencePresentationTests: XCTestCase {
    private let emptyActivity = GitTodayActivitySnapshot(
        focusBlockCount: 0,
        commitCount: 0,
        recentProjectName: nil
    )

    func testFirstLaunchHasOneDirectorySelectionActionInsteadOfZeroMetrics() {
        let presentation = GitActivityExperiencePresentation.make(
            refreshStatus: nil,
            activitySnapshot: emptyActivity,
            isRefreshing: false,
            onboardingCompleted: false
        )

        XCTAssertEqual(presentation.title, "从选择仓库目录开始")
        XCTAssertEqual(presentation.action, .chooseDirectories)
        XCTAssertEqual(presentation.actionTitle, "选择仓库目录")
        XCTAssertFalse(presentation.state.showsActivityMetrics)
    }

    func testDeniedAndExpiredAuthorizationHaveDirectSingleRecoveryActions() {
        let denied = GitActivityExperiencePresentation.make(
            refreshStatus: status(outcome: .skipped, diagnosticReason: .authorizationRequired),
            activitySnapshot: emptyActivity,
            isRefreshing: false,
            onboardingCompleted: true
        )
        let expired = GitActivityExperiencePresentation.make(
            refreshStatus: status(outcome: .failed, diagnosticReason: .authorizationInvalid),
            activitySnapshot: emptyActivity,
            isRefreshing: false,
            onboardingCompleted: true
        )

        XCTAssertEqual(denied.action, .chooseDirectories)
        XCTAssertEqual(denied.actionTitle, "选择仓库目录")
        XCTAssertEqual(expired.action, .reauthorize)
        XCTAssertEqual(expired.actionTitle, "重新授权")
    }

    func testLiveFocusOverridesZeroGitActivityWithoutChangingSharedHudAndWidgetCopy() {
        let publication = focusHistoryPublication(
            active: true,
            paused: false,
            dayState: .sessions,
            focusDuration: 0,
            completedSessionCount: 0
        )
        let presentation = makePresentation(focusHistoryPublication: publication)

        XCTAssertEqual(presentation.state, .focusing)
        XCTAssertEqual(presentation.displayState, .focusing)
        XCTAssertEqual(presentation.title, "专注中")
        XCTAssertEqual(presentation.message, "保持当前专注，今天的投入会持续累积。")
        XCTAssertEqual(
            presentation.focusSessionSummary(publication: publication, at: Date()),
            "正在专注 · 今日累计 0 小时 0 分"
        )
        XCTAssertTrue(presentation.showsActivityMetrics)

        for size in [TinyBuddyDisplayLayoutSize.standard, .expanded] {
            XCTAssertTrue(
                TinyBuddyDisplayLayout(
                    presentation: presentation,
                    environment: TinyBuddyDisplayEnvironment(size: size)
                ).showsMetrics
            )
        }
    }

    func testProductionFocusPublicationKeepsZeroGitStateSharedAcrossHudAndWidget() throws {
        let dayIdentifier = "2026-07-24"
        let start = ISO8601DateFormatter().date(from: "2026-07-24T10:00:00Z")!
        let engine = FocusSessionEngine(
            clock: PresentationTestClock(start),
            persisting: PresentationTestSessionStore(),
            dayIdentifier: { _ in dayIdentifier }
        )

        XCTAssertEqual(
            engine.startManualFocus(
                project: FocusProjectContext(key: "fixture/project", displayName: "Fixture"),
                at: start
            ),
            .saved
        )
        let publication = try XCTUnwrap(engine.focusHistoryPublication())
        let currentDay = try XCTUnwrap(publication.snapshot.recentDays.last)
        XCTAssertTrue(publication.isFocusSessionActive)
        XCTAssertEqual(currentDay.state, .sessions)
        XCTAssertEqual(currentDay.focusDuration, 0)
        XCTAssertEqual(currentDay.completedSessionCount, 0)

        let sharedPresentation = TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(
                status: .focusing,
                stats: DailyStats(dayIdentifier: dayIdentifier, focusCount: 0, completionCount: 0)
            ),
            activitySnapshot: emptyActivity,
            focusHistoryPublication: publication,
            refreshStatus: status(outcome: .succeeded, authorizedRootCount: 1, repositoryCount: 1)
        )
        let hudPresentation = GitActivityExperiencePresentation.make(from: sharedPresentation)

        XCTAssertEqual(sharedPresentation.state, .focusing)
        XCTAssertEqual(sharedPresentation.title, "专注中")
        XCTAssertEqual(
            sharedPresentation.focusSessionSummary(publication: publication, at: start),
            "正在专注 · 今日累计 0 小时 0 分"
        )
        XCTAssertEqual(hudPresentation.title, sharedPresentation.title)
        XCTAssertEqual(hudPresentation.message, sharedPresentation.message)
    }

    func testPausedAndNoSessionPathsRemainDistinctWithZeroGitActivity() {
        let pausedPublication = focusHistoryPublication(
            active: false,
            paused: true,
            dayState: .sessions,
            focusDuration: 0,
            completedSessionCount: 0
        )
        let paused = makePresentation(focusHistoryPublication: pausedPublication)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.title, "已暂停")
        XCTAssertEqual(
            paused.focusSessionSummary(publication: pausedPublication, at: Date()),
            "专注已暂停 · 今日累计 0 小时 0 分"
        )

        let noSessionPublication = focusHistoryPublication(
            active: false,
            paused: false,
            dayState: .noSessions,
            focusDuration: 0,
            completedSessionCount: 0
        )
        let noSession = makePresentation(
            focusHistoryPublication: noSessionPublication,
            snapshotStatus: .idle
        )
        XCTAssertEqual(noSession.state, .noActivity)
        XCTAssertEqual(noSession.title, "今日无活动")
        XCTAssertEqual(
            noSession.focusSessionSummary(publication: noSessionPublication, at: Date()),
            "今日暂无专注"
        )

        let completedPublication = focusHistoryPublication(
            active: false,
            paused: false,
            dayState: .sessions,
            focusDuration: 3_600,
            completedSessionCount: 2
        )
        let completed = makePresentation(focusHistoryPublication: completedPublication)
        XCTAssertEqual(
            completed.focusSessionSummary(publication: completedPublication, at: Date()),
            "今日专注 1 小时 0 分 · 已完成 2 段"
        )
    }

    func testLiveFocusDoesNotOverrideDataQualityStates() {
        let activePublication = focusHistoryPublication(
            active: true,
            paused: false,
            dayState: .sessions,
            focusDuration: 0,
            completedSessionCount: 0
        )
        let cases: [(TinyBuddyDisplayPresentation, TinyBuddyDisplayState)] = [
            (makePresentation(focusHistoryPublication: activePublication, dataAvailability: .stale), .stale),
            (makePresentation(focusHistoryPublication: activePublication, dataAvailability: .failed(.sandboxReadDenied)), .readFailed),
            (
                makePresentation(
                    focusHistoryPublication: activePublication,
                    refreshStatus: status(outcome: .skipped, diagnosticReason: .authorizationRequired)
                ),
                .authorizationRequired
            ),
            (
                makePresentation(
                    focusHistoryPublication: activePublication,
                    refreshStatus: status(outcome: .failed, diagnosticReason: .authorizationInvalid)
                ),
                .authorizationInvalid
            )
        ]

        for (presentation, expectedState) in cases {
            XCTAssertEqual(presentation.state, expectedState)
            XCTAssertFalse(presentation.state.isActivityState)
            XCTAssertNil(
                presentation.focusSessionSummary(publication: activePublication, at: Date()),
                "\(expectedState.rawValue) must not expose a retained live-focus summary"
            )
        }

        // A failed Git refresh with a readable same-day snapshot is a refresh
        // problem, not a data-read failure: the live focus state stays and the
        // failure is reported as a non-blocking notice instead.
        let refreshFailedWithUsableData = makePresentation(
            focusHistoryPublication: activePublication,
            refreshStatus: status(outcome: .failed, diagnosticReason: .scriptExecutionFailed)
        )
        XCTAssertEqual(refreshFailedWithUsableData.state, .focusing)
        XCTAssertTrue(refreshFailedWithUsableData.state.isActivityState)
        XCTAssertTrue(refreshFailedWithUsableData.hasRefreshNotice)
        XCTAssertEqual(
            refreshFailedWithUsableData.focusSessionSummary(
                publication: activePublication,
                at: Date()
            ),
            "正在专注 · 今日累计 0 小时 0 分"
        )
    }

    func testPartialAuthorizationFailureKeepsMetricsAndOffersDirectReauthorization() {
        let presentation = GitActivityExperiencePresentation.make(
            refreshStatus: status(
                outcome: .partial,
                diagnosticReason: .partialAuthorizationRecovery,
                authorizedRootCount: 1,
                repositoryCount: 2
            ),
            activitySnapshot: GitTodayActivitySnapshot(
                focusBlockCount: 1,
                commitCount: 2,
                recentProjectName: "TinyBuddy"
            ),
            isRefreshing: false,
            onboardingCompleted: true
        )

        XCTAssertEqual(presentation.state, .partial)
        XCTAssertTrue(presentation.state.showsActivityMetrics)
        XCTAssertEqual(presentation.title, "部分仓库目录授权已失效")
        XCTAssertEqual(presentation.action, .reauthorize)
        XCTAssertEqual(presentation.actionTitle, "重新授权")
    }

    func testEmptyDirectoryNoActivityFailureAndLoadingUseAccurateCopyAndOneNextStep() {
        let cases: [(GitActivityExperiencePresentation, String, GitActivityExperienceAction?)] = [
            (
                .make(
                    refreshStatus: status(outcome: .skipped, authorizedRootCount: 1, repositoryCount: 0),
                    activitySnapshot: emptyActivity,
                    isRefreshing: false,
                    onboardingCompleted: true
                ),
                "未发现 Git 仓库",
                .addDirectory
            ),
            (
                .make(
                    refreshStatus: status(outcome: .succeeded, authorizedRootCount: 1, repositoryCount: 1),
                    activitySnapshot: emptyActivity,
                    isRefreshing: false,
                    onboardingCompleted: true
                ),
                "今日无活动",
                .rescan
            ),
            (
                .make(
                    refreshStatus: nil,
                    activitySnapshot: emptyActivity,
                    isRefreshing: true,
                    onboardingCompleted: true
                ),
                "正在获取今日数据",
                nil
            )
        ]

        for (presentation, title, action) in cases {
            XCTAssertEqual(presentation.title, title)
            XCTAssertEqual(presentation.action, action)
            XCTAssertEqual(presentation.action == nil, presentation.actionTitle == nil)
            XCTAssertFalse(presentation.state.showsActivityMetrics)
        }

        // A failed refresh with a readable zero-activity snapshot still shows
        // today's data-driven copy plus the non-blocking refresh notice; it is
        // no longer reported as a data-read failure.
        let refreshFailedWithUsableData = GitActivityExperiencePresentation.make(
            refreshStatus: status(outcome: .failed, diagnosticReason: .scriptExecutionFailed),
            activitySnapshot: emptyActivity,
            isRefreshing: false,
            onboardingCompleted: true
        )
        XCTAssertEqual(refreshFailedWithUsableData.state, .noActivity)
        XCTAssertEqual(refreshFailedWithUsableData.title, "今日无活动")
        XCTAssertEqual(refreshFailedWithUsableData.action, .rescan)
        XCTAssertTrue(refreshFailedWithUsableData.message.contains("刷新"))
    }

    /// `.stale` keeps its honest data-quality state. The retained snapshot's
    /// numbers are exposed through `showsRetainedActivityMetrics` only, never
    /// through the activity flag, so no surface can mistake them for today's
    /// data; the copy names the content as the last trusted snapshot instead of
    /// claiming that numbers are rendered.
    func testStalePresentationKeepsHonestStateWhileExposingRetainedNumbers() {
        let retainedWrittenAt = instant("2026-07-18T09:05:00Z")
        let presentation = stalePresentation(
            activity: retainedActivity(focus: 2, completion: 3),
            dayIdentifier: "2026-07-18",
            retainedDataWrittenAt: retainedWrittenAt
        )

        XCTAssertEqual(presentation.state, .stale)
        XCTAssertEqual(presentation.state.priority, 80)
        XCTAssertFalse(presentation.state.isActivityState)
        XCTAssertEqual(presentation.title, "数据已过期")
        XCTAssertEqual(
            presentation.message,
            "当前快照不属于今天；显示的是上次可信快照，刷新完成后会更新。"
        )
        XCTAssertEqual(presentation.action, .rescan)
        XCTAssertEqual(presentation.actionTitle, "刷新数据")

        XCTAssertFalse(presentation.showsActivityMetrics)
        XCTAssertTrue(presentation.showsRetainedActivityMetrics)
        XCTAssertEqual(presentation.completionCount, 3)
        XCTAssertEqual(presentation.completionCountText, "3")
        XCTAssertEqual(presentation.staleCutoffText, "截至 07-18 09:05")

        for size in TinyBuddyDisplayLayoutSize.allCases {
            for textScale in TinyBuddyDisplayTextScale.allCases {
                let layout = TinyBuddyDisplayLayout(
                    presentation: presentation,
                    environment: TinyBuddyDisplayEnvironment(
                        size: size,
                        textScale: textScale
                    )
                )
                let label = "\(size.rawValue)/\(textScale.rawValue)"
                // Retained numbers belong to the Widget surfaces, and only at
                // their standard text scale. The HUD keeps its pre-existing
                // non-activity layout because its focus value is partly
                // derived from the current clock.
                let expectsMetrics = size != .standard && textScale == .standard
                XCTAssertEqual(layout.showsMetrics, expectsMetrics, label)
                // Numbers and their cutoff are inseparable: the badge renders
                // exactly where the retained numbers render, and nowhere else.
                XCTAssertEqual(
                    layout.showsRetainedDataBadge,
                    expectsMetrics,
                    label
                )
            }
        }
    }

    /// The HUD-facing bridge only re-maps the legacy state; it must not carry a
    /// second copy of the stale copy. The retained numbers stay available on
    /// the shared presentation for the Widget surfaces, while the HUD path is
    /// pinned to hide them: neither the legacy `.failed` state nor the HUD
    /// layout reports retained metrics.
    func testHudBridgeCarriesStalePresentationWithoutSeparateCopy() {
        let presentation = stalePresentation(
            activity: retainedActivity(focus: 2, completion: 3),
            retainedDataWrittenAt: instant("2026-07-18T09:05:00Z")
        )
        let hudPresentation = GitActivityExperiencePresentation.make(
            from: presentation
        )

        XCTAssertEqual(hudPresentation.state, .failed)
        XCTAssertEqual(hudPresentation.title, presentation.title)
        XCTAssertEqual(hudPresentation.title, "数据已过期")
        XCTAssertEqual(hudPresentation.message, presentation.message)
        XCTAssertEqual(hudPresentation.systemImage, presentation.systemImage)
        XCTAssertEqual(hudPresentation.action, .rescan)
        XCTAssertEqual(hudPresentation.actionTitle, presentation.actionTitle)

        XCTAssertFalse(presentation.showsActivityMetrics)
        XCTAssertTrue(presentation.showsRetainedActivityMetrics)
        XCTAssertFalse(hudPresentation.state.showsActivityMetrics)

        // A future change must not silently reintroduce clock-driven retained
        // numbers on the HUD: its layout hides the metrics at every text scale,
        // and therefore hides the cutoff badge as well.
        for textScale in TinyBuddyDisplayTextScale.allCases {
            let hudLayout = TinyBuddyDisplayLayout(
                presentation: presentation,
                environment: TinyBuddyDisplayEnvironment(
                    size: .standard,
                    textScale: textScale
                )
            )
            XCTAssertFalse(hudLayout.showsMetrics, textScale.rawValue)
            XCTAssertFalse(
                hudLayout.showsRetainedDataBadge,
                textScale.rawValue
            )
        }
    }

    /// The cutoff is a property of the retained snapshot, never of the clock:
    /// a write instant from another day is dropped instead of being attached to
    /// older data.
    func testStaleCutoffComesFromRetainedSnapshotDayNotTheClock() {
        let sameDay = stalePresentation(
            activity: retainedActivity(),
            dayIdentifier: "2026-07-18",
            retainedDataWrittenAt: instant("2026-07-18T09:05:00Z")
        )
        XCTAssertEqual(sameDay.staleCutoffText, "截至 07-18 09:05")

        let nextDayWrite = stalePresentation(
            activity: retainedActivity(),
            dayIdentifier: "2026-07-18",
            retainedDataWrittenAt: instant("2026-07-19T09:05:00Z")
        )
        XCTAssertEqual(nextDayWrite.staleCutoffText, "截至 07-18")
        XCTAssertTrue(nextDayWrite.showsRetainedActivityMetrics)
        XCTAssertFalse(nextDayWrite.showsActivityMetrics)

        // A snapshot that is not today keeps the day-only form even when the
        // caller passes the current instant as the write time.
        let notToday = stalePresentation(
            activity: retainedActivity(),
            dayIdentifier: "2020-01-02",
            retainedDataWrittenAt: Date()
        )
        XCTAssertEqual(notToday.state, .stale)
        XCTAssertEqual(notToday.staleCutoffText, "截至 01-02")
        XCTAssertTrue(notToday.showsRetainedActivityMetrics)
        XCTAssertFalse(notToday.showsActivityMetrics)
    }

    /// `.loading` has no usable snapshot at all, so it must not render numbers
    /// or a retained cutoff even when a snapshot and a write instant are
    /// supplied.
    func testLoadingPresentationHasNoNumbersAndNoCutoff() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(
                status: .focusing,
                stats: DailyStats(
                    dayIdentifier: "2026-07-18",
                    focusCount: 0,
                    completionCount: 0
                )
            ),
            activitySnapshot: retainedActivity(focus: 2, completion: 3),
            dataAvailability: .loading,
            isRefreshing: true,
            retainedDataWrittenAt: instant("2026-07-18T09:05:00Z")
        )

        XCTAssertEqual(presentation.state, .loading)
        XCTAssertEqual(presentation.title, "正在获取今日数据")
        XCTAssertNil(presentation.action)
        XCTAssertNil(presentation.actionTitle)
        XCTAssertFalse(presentation.showsActivityMetrics)
        XCTAssertFalse(presentation.showsRetainedActivityMetrics)
        XCTAssertNil(presentation.staleCutoffText)

        for size in TinyBuddyDisplayLayoutSize.allCases {
            let layout = TinyBuddyDisplayLayout(
                presentation: presentation,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            XCTAssertFalse(layout.showsMetrics, size.rawValue)
            XCTAssertFalse(layout.showsRetainedDataBadge, size.rawValue)
        }
    }

    private func stalePresentation(
        activity: GitTodayActivitySnapshot,
        dayIdentifier: String = "2026-07-18",
        retainedDataWrittenAt: Date? = nil,
        timeZone: TimeZone = TimeZone(identifier: "UTC")!
    ) -> TinyBuddyDisplayPresentation {
        TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(
                status: .focusing,
                stats: DailyStats(
                    dayIdentifier: dayIdentifier,
                    focusCount: 0,
                    completionCount: 0
                )
            ),
            activitySnapshot: activity,
            dataAvailability: .stale,
            timeZone: timeZone,
            retainedDataWrittenAt: retainedDataWrittenAt
        )
    }

    private func retainedActivity(
        focus: Int = 2,
        completion: Int = 3
    ) -> GitTodayActivitySnapshot {
        GitTodayActivitySnapshot(
            focusBlockCount: focus,
            commitCount: completion,
            recentProjectName: "TinyBuddy"
        )
    }

    private func instant(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }

    private func makePresentation(
        focusHistoryPublication: FocusHistoryPublication? = nil,
        snapshotStatus: PetStatus = .focusing,
        refreshStatus: GitActivityRefreshStatus? = nil,
        dataAvailability: TinyBuddyDisplayDataAvailability = .available
    ) -> TinyBuddyDisplayPresentation {
        TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(
                status: snapshotStatus,
                stats: DailyStats(dayIdentifier: "2026-07-24", focusCount: 0, completionCount: 0)
            ),
            activitySnapshot: emptyActivity,
            focusHistoryPublication: focusHistoryPublication,
            refreshStatus: refreshStatus ?? status(
                outcome: .succeeded,
                authorizedRootCount: 1,
                repositoryCount: 1
            ),
            dataAvailability: dataAvailability
        )
    }

    private func focusHistoryPublication(
        active: Bool,
        paused: Bool,
        dayState: FocusHistoryDayState,
        focusDuration: TimeInterval,
        completedSessionCount: Int
    ) -> FocusHistoryPublication {
        let dayIdentifier = "2026-07-24"
        let day = FocusHistoryDay(
            dayIdentifier: dayIdentifier,
            state: dayState,
            focusDuration: focusDuration,
            completedSessionCount: completedSessionCount,
            goalMinutes: nil,
            goalCompletionRate: nil,
            isGoalMet: nil
        )
        let history = FocusHistorySnapshot(
            state: .available,
            sourceHealth: .available,
            recentDays: [day],
            currentWeek: FocusHistoryWeek(
                startDayIdentifier: dayIdentifier,
                endDayIdentifier: dayIdentifier,
                state: .available,
                focusDuration: focusDuration,
                completedSessionCount: completedSessionCount,
                goalCompletionRate: nil,
                goalMetDayCount: nil,
                configuredGoalDayCount: nil,
                projectDistribution: nil
            ),
            currentGoalStreakDays: nil
        )
        return FocusHistoryPublication(
            revision: 1,
            snapshot: history,
            isFocusSessionActive: active,
            isFocusSessionPaused: paused
        )
    }

    private func status(
        outcome: GitActivityRefreshOutcome,
        diagnosticReason: GitActivityRefreshDiagnosticReason? = nil,
        authorizedRootCount: Int? = nil,
        repositoryCount: Int? = nil
    ) -> GitActivityRefreshStatus {
        GitActivityRefreshStatus(
            refreshedAt: Date(),
            trigger: .launch,
            outcome: outcome,
            diagnostic: diagnosticReason.map {
                GitActivityRefreshDiagnostic(
                    source: .gitActivityRefresh,
                    stage: $0 == .authorizationRequired
                        || $0 == .authorizationInvalid
                        || $0 == .partialAuthorizationRecovery
                        ? .authorizationResolution
                        : .scriptExecution,
                    reason: $0
                )
            },
            metrics: GitActivityRefreshMetrics(
                authorizedRootCount: authorizedRootCount,
                repositoryCount: repositoryCount
            )
        )
    }
}

private final class PresentationTestClock: FocusClock, @unchecked Sendable {
    let now: Date

    var monotonic: TimeInterval {
        now.timeIntervalSinceReferenceDate
    }

    init(_ now: Date) {
        self.now = now
    }
}

private final class PresentationTestSessionStore: FocusSessionPersisting, @unchecked Sendable {
    private var sessions: [FocusSession] = []

    func load() -> [FocusSession]? {
        sessions
    }

    func save(_ sessions: [FocusSession]) -> Bool {
        self.sessions = sessions
        return true
    }
}
