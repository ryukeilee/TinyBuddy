import XCTest
@testable import TinyBuddyCore

/// Tests that the widget display presentation handles every data scenario
/// without crashing or producing undefined visual states.
final class WidgetFallbackRenderingTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private var store: TinyBuddyCombinedSnapshotStore!
    private let defaultsSuiteName = "test.fallback.\(UUID().uuidString)"
    private let dayIdentifier = "2026-07-24"
    private let staleDayIdentifier = "2026-07-23"

    override func setUp() {
        super.setUp()
        userDefaults = UserDefaults(suiteName: defaultsSuiteName)!
        userDefaults.removePersistentDomain(forName: defaultsSuiteName)
        store = TinyBuddyCombinedSnapshotStore(
            userDefaults: userDefaults,
            sharedPreferencesProvider: { nil },
            fallbackDefaults: nil,
            repairOnLoad: false
        )
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: defaultsSuiteName)
        userDefaults = nil
        store = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func stalePresentation(
        dayIdentifier: String,
        timeZone: TimeZone,
        retainedDataWrittenAt: Date? = nil
    ) -> TinyBuddyDisplayPresentation {
        TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(focusBlocks: 3, commits: 1, project: "OldProject"),
            refreshStatus: nil,
            dataAvailability: .stale,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: timeZone,
            retainedDataWrittenAt: retainedDataWrittenAt
        )
    }

    private func widgetSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: root
                .appendingPathComponent("Widget")
                .appendingPathComponent("TinyBuddyWidget")
                .appendingPathComponent("TinyBuddyWidget.swift"),
            encoding: .utf8
        )
    }

    private func block(
        in source: String,
        startingAt marker: String,
        endingAt terminator: String = "\n    }"
    ) throws -> String {
        let start = try XCTUnwrap(
            source.range(of: marker),
            "missing \"\(marker)\" in the Widget source"
        )
        let rest = source[start.upperBound...]
        let end = try XCTUnwrap(
            rest.range(of: terminator),
            "unterminated \"\(marker)\" in the Widget source"
        )
        return String(rest[..<end.lowerBound])
    }

    /// The trimmed source lines that mention `needle`, so a source assertion can
    /// pin every call site instead of an incidental occurrence count.
    private func lines(containing needle: String, in source: String) -> [String] {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains(needle) }
    }

    /// Line comments removed, so a source assertion constrains executable code
    /// instead of the prose that explains it.
    private func strippingLineComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                guard let marker = line.range(of: "//") else { return String(line) }
                return String(line[..<marker.lowerBound])
            }
            .joined(separator: "\n")
    }

    private func makeSnapshot(dayIdentifier: String, focusCount: Int = 5, completionCount: Int = 3) -> TinyBuddySnapshot {
        TinyBuddySnapshot(
            status: .idle,
            stats: DailyStats(dayIdentifier: dayIdentifier, focusCount: focusCount, completionCount: completionCount)
        )
    }

    private func makeActivity(focusBlocks: Int? = nil, commits: Int? = nil, project: String? = nil) -> GitTodayActivitySnapshot {
        GitTodayActivitySnapshot(focusBlockCount: focusBlocks, commitCount: commits, recentProjectName: project)
    }

    private func makeHistoryPublication(dayIdentifier: String) -> FocusHistoryPublication {
        let previousDay = FocusHistoryDay(
            dayIdentifier: "2026-07-23",
            state: .noSessions,
            focusDuration: 0,
            completedSessionCount: 0,
            goalMinutes: nil,
            goalCompletionRate: nil,
            isGoalMet: nil
        )
        let currentDay = FocusHistoryDay(
            dayIdentifier: dayIdentifier,
            state: .sessions,
            focusDuration: 3_600,
            completedSessionCount: 1,
            goalMinutes: nil,
            goalCompletionRate: nil,
            isGoalMet: nil
        )
        let snapshot = FocusHistorySnapshot(
            state: .available,
            sourceHealth: .available,
            recentDays: [previousDay, currentDay],
            currentWeek: FocusHistoryWeek(
                startDayIdentifier: "2026-07-20",
                endDayIdentifier: dayIdentifier,
                state: .available,
                focusDuration: 3_600,
                completedSessionCount: 1,
                goalCompletionRate: nil,
                goalMetDayCount: nil,
                configuredGoalDayCount: nil,
                projectDistribution: nil
            ),
            currentGoalStreakDays: nil
        )
        return FocusHistoryPublication(revision: 1, snapshot: snapshot)
    }

    /// A retained publication whose persisted state still had a running
    /// session — the shape a resident data source leaves behind when the App is
    /// killed mid-session. Its stored day total is frozen; its live projection
    /// keeps growing with the wall clock.
    private func makeRunningAnchorPublication(
        dayIdentifier: String,
        storedFocusDuration: TimeInterval,
        accumulatedDuration: TimeInterval,
        capturedAt: Date
    ) -> FocusHistoryPublication {
        let day = FocusHistoryDay(
            dayIdentifier: dayIdentifier,
            state: .sessions,
            focusDuration: storedFocusDuration,
            completedSessionCount: 0,
            goalMinutes: nil,
            goalCompletionRate: nil,
            isGoalMet: nil
        )
        let snapshot = FocusHistorySnapshot(
            state: .available,
            sourceHealth: .available,
            recentDays: [day],
            currentWeek: FocusHistoryWeek(
                startDayIdentifier: "2026-07-20",
                endDayIdentifier: dayIdentifier,
                state: .available,
                focusDuration: storedFocusDuration,
                completedSessionCount: 0,
                goalCompletionRate: nil,
                goalMetDayCount: nil,
                configuredGoalDayCount: nil,
                projectDistribution: nil
            ),
            currentGoalStreakDays: nil
        )
        return FocusHistoryPublication(
            revision: 1,
            snapshot: snapshot,
            isFocusSessionActive: true,
            liveDurationAnchor: FocusHistoryLiveDurationAnchor(
                dayIdentifier: dayIdentifier,
                accumulatedDuration: accumulatedDuration,
                capturedAt: capturedAt,
                isRunning: true
            )
        )
    }

    private func verifyPresentation(
        _ presentation: TinyBuddyDisplayPresentation,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(presentation.statusTitle.isEmpty, "statusTitle must not be empty", file: file, line: line)
        XCTAssertFalse(presentation.systemImage.isEmpty, "systemImage must not be empty", file: file, line: line)
        XCTAssertGreaterThanOrEqual(presentation.focusCount, 0, "focusCount must be >= 0", file: file, line: line)
        XCTAssertGreaterThanOrEqual(presentation.completionCount, 0, "completionCount must be >= 0", file: file, line: line)
        XCTAssertFalse(presentation.focusCountText.isEmpty, "focusCountText must not be empty", file: file, line: line)
        XCTAssertFalse(presentation.completionCountText.isEmpty, "completionCountText must not be empty", file: file, line: line)
    }

    // MARK: - Available data

    func testPresentationWhenDataIsAvailable() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier, focusCount: 5, completionCount: 3),
            activitySnapshot: makeActivity(focusBlocks: 12, commits: 15, project: "TinyBuddy")
        )
        verifyPresentation(presentation)
        XCTAssertEqual(presentation.focusCount, 12, "focusCount should come from activity.focusBlockCount")
        XCTAssertEqual(presentation.completionCount, 15, "completionCount should come from activity.commitCount")
        XCTAssertNotNil(presentation.recentProjectName)
        XCTAssertNotNil(presentation.dataDateText)
    }

    func testSharedSnapshotHistoryAndRefreshKeepWidgetMetricsRenderable() throws {
        let fallback = makeSnapshot(dayIdentifier: dayIdentifier, focusCount: 0, completionCount: 0)
        let publication = makeHistoryPublication(dayIdentifier: dayIdentifier)

        let historyUpdate = store.updateFocusHistorySlice(
            publication,
            fallbackSnapshot: fallback
        )
        XCTAssertTrue(historyUpdate.didPersist)

        let historyRead = store.readValidated(expectedDayIdentifier: dayIdentifier)
        let historySnapshot = try XCTUnwrap(historyRead.snapshot)
        XCTAssertNil(historySnapshot.activitySnapshot.focusBlockCount)
        XCTAssertNil(historySnapshot.activitySnapshot.commitCount)
        let historyPresentation = TinyBuddyDisplayPresentation(
            snapshot: historySnapshot.snapshot,
            activitySnapshot: historySnapshot.activitySnapshot,
            focusHistoryPublication: historySnapshot.focusHistoryPublication
        )
        XCTAssertTrue(historyPresentation.showsActivityMetrics)
        XCTAssertTrue(
            TinyBuddyDisplayLayout(
                presentation: historyPresentation,
                environment: TinyBuddyDisplayEnvironment(size: .expanded)
            ).showsMetrics
        )

        let refreshUpdate = store.updateActivitySlice(
            makeActivity(focusBlocks: 4, commits: 6, project: "TinyBuddy"),
            activityRevision: 1,
            fallbackSnapshot: fallback
        )
        XCTAssertTrue(refreshUpdate.didPersist)

        let refreshedRead = store.readValidated(expectedDayIdentifier: dayIdentifier)
        let refreshedSnapshot = try XCTUnwrap(refreshedRead.snapshot)
        XCTAssertEqual(refreshedSnapshot.activitySnapshot.focusBlockCount, 4)
        XCTAssertEqual(refreshedSnapshot.activitySnapshot.commitCount, 6)
        XCTAssertNotNil(refreshedSnapshot.focusHistoryPublication)
        let refreshedPresentation = TinyBuddyDisplayPresentation(
            snapshot: refreshedSnapshot.snapshot,
            activitySnapshot: refreshedSnapshot.activitySnapshot,
            focusHistoryPublication: refreshedSnapshot.focusHistoryPublication
        )
        XCTAssertTrue(refreshedPresentation.showsActivityMetrics)
        XCTAssertTrue(
            TinyBuddyDisplayLayout(
                presentation: refreshedPresentation,
                environment: TinyBuddyDisplayEnvironment(size: .expanded)
            ).showsMetrics
        )
    }

    // MARK: - Stale data

    func testPresentationWithStaleData() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(focusBlocks: 3, commits: 1, project: "OldProject"),
            refreshStatus: nil,
            dataAvailability: .stale,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        verifyPresentation(presentation)
        XCTAssertNotNil(presentation.dataDateText)
        // Retained numbers are reported through their own flag: the activity
        // flag keeps meaning "today's numbers" and stays false for `.stale`.
        XCTAssertFalse(presentation.showsActivityMetrics)
        XCTAssertTrue(presentation.showsRetainedActivityMetrics)
        XCTAssertEqual(presentation.staleCutoffText, "截至 07-24")
    }

    /// The retained snapshot of another day is what a `.stale` Widget renders:
    /// its numbers stay, and the cutoff badge keeps them honest.
    func testStalePresentationRendersRetainedCombinedSnapshotNumbersWithCutoff() throws {
        let retained = makeSnapshot(dayIdentifier: staleDayIdentifier, focusCount: 2, completionCount: 1)
        let update = store.updateActivitySlice(
            makeActivity(focusBlocks: 6, commits: 9, project: "StaleProject"),
            activityRevision: 1,
            fallbackSnapshot: retained
        )
        XCTAssertTrue(update.didPersist)

        let combined = try XCTUnwrap(store.loadReadOnly())
        XCTAssertEqual(combined.dayIdentifier, staleDayIdentifier)

        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: combined.snapshot,
            activitySnapshot: combined.activitySnapshot,
            focusHistoryPublication: combined.focusHistoryPublication,
            refreshStatus: nil,
            dataAvailability: .stale,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: zone
        )

        XCTAssertEqual(presentation.state, .stale)
        XCTAssertFalse(
            presentation.showsActivityMetrics,
            "retained numbers must never be reported as today's activity metrics"
        )
        XCTAssertTrue(presentation.showsRetainedActivityMetrics)
        XCTAssertEqual(presentation.focusCount, 6)
        XCTAssertEqual(presentation.completionCount, 9)
        XCTAssertEqual(presentation.focusCountText, "6")
        XCTAssertEqual(presentation.completionCountText, "9")
        XCTAssertEqual(presentation.staleCutoffText, "截至 07-23")

        // The badge is rendered exactly where the retained numbers are: on the
        // snapshot-backed Widget at the standard text scale, and never on the
        // HUD or at the accessibility scale where the panels are hidden.
        for size in TinyBuddyDisplayLayoutSize.allCases {
            for textScale in TinyBuddyDisplayTextScale.allCases {
                let layout = TinyBuddyDisplayLayout(
                    presentation: presentation,
                    environment: TinyBuddyDisplayEnvironment(size: size, textScale: textScale)
                )
                let context = "\(size.rawValue)/\(textScale.rawValue)"
                XCTAssertEqual(
                    layout.showsRetainedDataBadge,
                    layout.showsMetrics,
                    "\(context): the cutoff badge must follow the retained numbers"
                )
                XCTAssertEqual(
                    layout.showsMetrics,
                    size != .standard && textScale == .standard,
                    "\(context): only the standard-scale Widget renders retained numbers"
                )
            }
        }
    }

    /// Without a readable day there is no honest cutoff, so the retained numbers
    /// stay hidden rather than rendering unlabelled data.
    func testStalePresentationWithoutACutoffHidesRetainedNumbers() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: "unknown-day"),
            activitySnapshot: makeActivity(focusBlocks: 6, commits: 9, project: "StaleProject"),
            refreshStatus: nil,
            dataAvailability: .stale,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )

        XCTAssertEqual(presentation.state, .stale)
        XCTAssertNil(presentation.staleCutoffText)
        XCTAssertFalse(presentation.showsRetainedActivityMetrics)
        XCTAssertFalse(presentation.showsActivityMetrics)
        for size in TinyBuddyDisplayLayoutSize.allCases {
            let layout = TinyBuddyDisplayLayout(
                presentation: presentation,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            XCTAssertFalse(layout.showsMetrics, size.rawValue)
            XCTAssertFalse(layout.showsRetainedDataBadge, size.rawValue)
        }
    }

    /// The cutoff belongs to the retained snapshot, not to the clock: only a
    /// write instant that falls on the snapshot's own local day may contribute
    /// a time, and a snapshot from another day never gets one.
    func testStaleCutoffComesFromTheRetainedSnapshotNotTheClock() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let sameDayWrite = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 7, day: 23, hour: 8, minute: 5))
        )
        let nextDayWrite = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 7, day: 24, hour: 9, minute: 30))
        )

        let sameDay = stalePresentation(
            dayIdentifier: staleDayIdentifier,
            timeZone: zone,
            retainedDataWrittenAt: sameDayWrite
        )
        XCTAssertEqual(sameDay.state, .stale)
        XCTAssertEqual(sameDay.staleCutoffText, "截至 07-23 08:05")

        let unrelatedWrite = stalePresentation(
            dayIdentifier: staleDayIdentifier,
            timeZone: zone,
            retainedDataWrittenAt: nextDayWrite
        )
        XCTAssertEqual(
            unrelatedWrite.staleCutoffText,
            "截至 07-23",
            "a write instant from another day must never be attached to retained data"
        )

        // The current clock is never a source for the badge: a snapshot that is
        // not today keeps the day-only form even when `Date()` is the write
        // instant.
        let notToday = String(
            format: "%04d-07-23",
            calendar.component(.year, from: Date()) - 1
        )
        let clockWritten = stalePresentation(
            dayIdentifier: notToday,
            timeZone: zone,
            retainedDataWrittenAt: Date()
        )
        XCTAssertEqual(clockWritten.state, .stale)
        XCTAssertTrue(clockWritten.showsRetainedActivityMetrics)
        XCTAssertEqual(clockWritten.staleCutoffText, "截至 07-23")
    }

    // MARK: - Loading data

    func testPresentationWhenDataIsLoading() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(),
            refreshStatus: nil,
            dataAvailability: .loading,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        verifyPresentation(presentation)
    }

    /// `.loading` says what it is doing and shows no numbers, so it also has no
    /// cutoff badge to show next to them.
    func testLoadingPresentationRendersNoRetainedNumbersOrBadge() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(focusBlocks: 12, commits: 15, project: "TinyBuddy"),
            refreshStatus: nil,
            dataAvailability: .loading,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )

        XCTAssertEqual(presentation.title, "正在获取今日数据")
        XCTAssertFalse(presentation.showsActivityMetrics)
        XCTAssertFalse(presentation.showsRetainedActivityMetrics)
        XCTAssertNil(presentation.staleCutoffText)
        for size in TinyBuddyDisplayLayoutSize.allCases {
            for textScale in TinyBuddyDisplayTextScale.allCases {
                let layout = TinyBuddyDisplayLayout(
                    presentation: presentation,
                    environment: TinyBuddyDisplayEnvironment(size: size, textScale: textScale)
                )
                let context = "\(size.rawValue)/\(textScale.rawValue)"
                XCTAssertFalse(layout.showsMetrics, context)
                XCTAssertFalse(layout.showsRetainedDataBadge, context)
            }
        }
    }

    // MARK: - Failed data

    func testPresentationWhenDataIsFailed() {
        let reason = TinyBuddySharedSnapshotReason.snapshotCorrupt
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(),
            refreshStatus: nil,
            dataAvailability: .failed(reason),
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        verifyPresentation(presentation)
    }

    // MARK: - Neutral (empty) data

    func testPresentationWhenDataIsNeutral() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(focusBlocks: 0, commits: 0, project: nil)
        )
        verifyPresentation(presentation)
        XCTAssertEqual(presentation.focusCount, 0)
        XCTAssertEqual(presentation.completionCount, 0)
        XCTAssertNil(presentation.recentProjectName)
        XCTAssertEqual(presentation.focusCountText, "0")
        XCTAssertEqual(presentation.completionCountText, "0")
    }

    // MARK: - No snapshot at all (nil combined read)

    func testPresentationWhenNoSnapshotExists() {
        let read = store.readValidated()
        XCTAssertNil(read.snapshot)
        let dataAvailability = TinyBuddyDisplayDataAvailability(observation: read.observation, hasSnapshot: false)
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(status: .idle, stats: DailyStats(dayIdentifier: dayIdentifier, focusCount: 0, completionCount: 0)),
            activitySnapshot: makeActivity(focusBlocks: nil, commits: nil),
            refreshStatus: nil,
            dataAvailability: dataAvailability,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        verifyPresentation(presentation)
    }

    // MARK: - Large numbers via activity (focus blocks/commits)

    func testPresentationWithLargeNumbers() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(focusBlocks: 999, commits: 888, project: "VeryLongProjectNameThatCouldOverflowTheLayout")
        )
        verifyPresentation(presentation)
        XCTAssertEqual(presentation.focusCount, 999, "focusCount from activity.focusBlockCount")
        XCTAssertEqual(presentation.completionCount, 888, "completionCount from activity.commitCount")
        XCTAssertFalse(presentation.focusCountText.isEmpty)
        XCTAssertFalse(presentation.completionCountText.isEmpty)
    }

    // MARK: - Partial activity data

    func testPresentationWithPartialActivityData() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(focusBlocks: nil, commits: 3, project: nil)
        )
        verifyPresentation(presentation)
        // When focusBlockCount is nil, focusCount should be 0
        XCTAssertEqual(presentation.focusCount, 0)
        XCTAssertEqual(presentation.completionCount, 3)
        XCTAssertNil(presentation.recentProjectName)
    }

    // MARK: - Onboarding not completed

    func testPresentationWhenOnboardingNotCompleted() {
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: dayIdentifier),
            activitySnapshot: makeActivity(),
            refreshStatus: nil,
            dataAvailability: .available,
            onboardingCompleted: false,
            locale: Locale(identifier: "zh_CN"),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        verifyPresentation(presentation)
    }

    // MARK: - Focusing state
    func testPresentationWhenStatusIsFocusing() {
        let activity = makeActivity(focusBlocks: 1, commits: 0)
        let presentation = TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(status: .focusing, stats: DailyStats(dayIdentifier: dayIdentifier, focusCount: 1, completionCount: 0)),
            activitySnapshot: activity
        )
        verifyPresentation(presentation)
        XCTAssertFalse(presentation.statusTitle.lowercased().contains("idle"), "Focusing status should not show idle title")
    }

    // MARK: - Widget view wiring for the retained cutoff badge

    /// The badge is a rendering contract, so assert it at the source level: the
    /// Widget target is outside SwiftPM and the only compile gate for this file
    /// is the Xcode Widget build.
    func testWidgetRendersRetainedCutoffBadgeFromTheSharedPresentation() throws {
        let source = try widgetSource()

        // The badge text may only come from the shared presentation, which
        // derives it from the retained snapshot's own day and write instant.
        // A Widget-formatted timestamp would misdate retained data.
        let badge = try block(in: source, startingAt: "private var retainedDataBadge: some View {")
        XCTAssertTrue(
            badge.contains(
                "if layout.showsRetainedDataBadge, let staleCutoffText = presentation.staleCutoffText {"
            ),
            "the badge must be gated by the shared layout policy and read the shared cutoff"
        )
        XCTAssertTrue(badge.contains("Text(staleCutoffText)"))
        XCTAssertFalse(badge.contains("entry.date"), "the badge must not be dated by the entry")
        XCTAssertFalse(badge.contains("Date()"), "the badge must not be dated by the clock")
        XCTAssertFalse(
            source.contains("DateFormatter"),
            "the Widget must not format its own cutoff timestamp"
        )

        // Every family and rendering-mode body renders the badge, and keeps it
        // beside the metrics the shared layout already gates.
        for body in ["simplifiedSmallBody", "simplifiedMediumBody", "smallBody", "mediumBody"] {
            let bodySource = try block(in: source, startingAt: "private var \(body): some View {")
            XCTAssertTrue(bodySource.contains("retainedDataBadge"), body)
            XCTAssertTrue(bodySource.contains("layout.showsMetrics"), "\(body): metrics stay layout-gated")
        }

        // VoiceOver must hear the cutoff together with the numbers it scopes.
        let accessibilityLabel = try block(
            in: source,
            startingAt: "private var widgetAccessibilityLabel: String {"
        )
        XCTAssertTrue(
            accessibilityLabel.contains("if let staleCutoffText = presentation.staleCutoffText {")
        )
        XCTAssertTrue(accessibilityLabel.contains("parts.append(staleCutoffText)"))
        let bottomPanelLabel = try block(
            in: source,
            startingAt: "private var mediumBodyBottomPanelLabel: String {"
        )
        XCTAssertTrue(
            bottomPanelLabel.contains("if let staleCutoffText = presentation.staleCutoffText {")
        )
        XCTAssertTrue(bottomPanelLabel.contains("parts.append(staleCutoffText)"))
    }

    /// A `.stale` panel keeps the retained day focus total, but never claims a
    /// live or current-week focus state for it, and never lets the clock move a
    /// number that belongs to a frozen snapshot.
    ///
    /// The Widget view is not part of the SwiftPM package, so the view logic is
    /// pinned at the source level here; the numeric proof that a stored total
    /// cannot advance with the evaluation instant lives in
    /// `testStaleFocusMetricCannotAdvanceWithAClock`.
    func testWidgetStaleFocusMetricComesFromTheStoredRetainedTotalOnly() throws {
        let source = try widgetSource()

        let metric = try block(in: source, startingAt: "private var focusMetricDuration: TimeInterval? {")
        let metricCode = strippingLineComments(metric)
        XCTAssertTrue(metricCode.contains("if presentation.state == .stale {"))

        // The `.stale` branch reads the publication's stored day total. It must
        // not reach for the clock-driven projection, which would add
        // `now - capturedAt` for a retained anchor that is still marked running.
        let staleBranch = try block(
            in: source,
            startingAt: "if presentation.state == .stale {",
            endingAt: "\n        }"
        )
        let staleBranchCode = strippingLineComments(staleBranch)
        XCTAssertTrue(
            staleBranchCode.contains(
                "return entry.focusHistoryPublication?.snapshot.recentDays.last?.focusDuration"
            )
        )
        XCTAssertFalse(staleBranchCode.contains("currentDayDuration"))
        XCTAssertFalse(staleBranchCode.contains("entry.date"))

        // The non-stale path keeps the live projection, and every use of the
        // clock-driven projection is that same non-stale line.
        let nonStaleReturn = "return visibleFocusHistoryPublication?.currentDayDuration(at: entry.date)"
        XCTAssertTrue(metricCode.contains(nonStaleReturn))
        let projectionSites = lines(containing: "currentDayDuration", in: metricCode)
        XCTAssertFalse(
            projectionSites.isEmpty,
            "the non-stale path must keep the live projection"
        )
        for site in projectionSites {
            XCTAssertEqual(
                site,
                nonStaleReturn,
                "only the non-stale path may project with the clock"
            )
        }

        // The live-focus summaries stay gated by the activity state, so `.stale`
        // can report the retained total without claiming a session or week.
        let visible = try block(
            in: source,
            startingAt: "private var visibleFocusHistoryPublication: FocusHistoryPublication? {"
        )
        XCTAssertTrue(visible.contains("guard presentation.state.isActivityState else { return nil }"))
    }

    /// The retained focus total is the stored value, so a retained publication
    /// whose anchor is still marked running cannot grow with the wall clock.
    func testStaleFocusMetricCannotAdvanceWithAClock() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let retainedDay = staleDayIdentifier
        let capturedAt = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 7, day: 23, hour: 9, minute: 0))
        )
        let storedFocusDuration: TimeInterval = 3_600
        let publication = makeRunningAnchorPublication(
            dayIdentifier: retainedDay,
            storedFocusDuration: storedFocusDuration,
            accumulatedDuration: 600,
            capturedAt: capturedAt
        )

        // The stale panel's number is what the Widget reads for `.stale`.
        let retainedTotal = try XCTUnwrap(publication.snapshot.recentDays.last?.focusDuration)
        XCTAssertEqual(retainedTotal, storedFocusDuration)
        XCTAssertEqual(FocusHistoryDurationFormatter.text(for: retainedTotal), "1 小时 0 分")

        // The clock-driven projection this panel deliberately avoids grows with
        // the evaluation instant and is never the stored total, so the number a
        // retained panel would otherwise show is visibly wrong at both instants
        // — which is exactly why the stale panel reports the stored total.
        let firstInstant = try XCTUnwrap(calendar.date(byAdding: .minute, value: 30, to: capturedAt))
        let laterInstant = try XCTUnwrap(calendar.date(byAdding: .hour, value: 1, to: firstInstant))
        let firstProjection = try XCTUnwrap(publication.currentDayDuration(at: firstInstant))
        let laterProjection = try XCTUnwrap(publication.currentDayDuration(at: laterInstant))
        XCTAssertGreaterThan(firstProjection, retainedTotal)
        XCTAssertGreaterThan(laterProjection, firstProjection)
        XCTAssertNotEqual(
            laterProjection,
            retainedTotal,
            "the live projection must not be the value the stale panel renders"
        )
    }

    /// The accessible description follows the same exposure gate as the view: a
    /// reader is told retained numbers only where the panel shows them next to
    /// their cutoff, and never otherwise.
    func testWidgetAccessibilityLabelFollowsTheRetainedMetricsExposureGate() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))

        // A stale snapshot whose numbers may be shown carries the cutoff the
        // label announces with them.
        let withCutoff = stalePresentation(dayIdentifier: staleDayIdentifier, timeZone: zone)
        XCTAssertEqual(withCutoff.state, .stale)
        XCTAssertEqual(withCutoff.staleCutoffText, "截至 07-23")
        XCTAssertTrue(withCutoff.showsRetainedActivityMetrics)

        // A stale snapshot without a readable day exposes no retained numbers,
        // so the label must not announce them either.
        let withoutCutoff = TinyBuddyDisplayPresentation(
            snapshot: makeSnapshot(dayIdentifier: "unknown-day"),
            activitySnapshot: makeActivity(focusBlocks: 6, commits: 9, project: "StaleProject"),
            refreshStatus: nil,
            dataAvailability: .stale,
            onboardingCompleted: true,
            locale: Locale(identifier: "zh_CN"),
            timeZone: zone
        )
        XCTAssertEqual(withoutCutoff.state, .stale)
        XCTAssertNil(withoutCutoff.staleCutoffText)
        XCTAssertFalse(withoutCutoff.showsRetainedActivityMetrics)
        XCTAssertFalse(withoutCutoff.showsActivityMetrics)

        let source = try widgetSource()
        let label = try block(
            in: source,
            startingAt: "private var widgetAccessibilityLabel: String {"
        )
        let labelCode = strippingLineComments(label)

        // The metric parts sit behind the shared exposure gate, so a state that
        // shows no numbers is also read without them.
        let gateMarker = "if presentation.showsActivityMetrics || presentation.showsRetainedActivityMetrics {"
        XCTAssertTrue(labelCode.contains(gateMarker))
        let gate = try block(in: source, startingAt: gateMarker, endingAt: "\n        }")
        let gateCode = strippingLineComments(gate)
        XCTAssertTrue(gateCode.contains("parts.append(\"今日专注 \\(focusMetricText)\")"))
        XCTAssertTrue(
            gateCode.contains("parts.append(\"今日完成 \\(presentation.completionCountText)\")")
        )

        // The honest title and the cutoff stay outside the gate: the title
        // always leads, and the cutoff is announced wherever it exists.
        XCTAssertTrue(labelCode.contains("parts.append(presentation.statusTitle)"))
        XCTAssertTrue(labelCode.contains("if let staleCutoffText = presentation.staleCutoffText {"))
        XCTAssertTrue(labelCode.contains("parts.append(staleCutoffText)"))
        XCTAssertTrue(labelCode.contains("parts.append(\"最近项目 \\(project)\")"))
    }
}
