import OSLog
import SwiftUI
import TinyBuddyCore
import WidgetKit

private typealias HUDTheme = TinyBuddyHUDTheme

struct TinyBuddyEntry: TimelineEntry {
    let date: Date
    let presentation: TinyBuddyDisplayPresentation
    let focusSessionSnapshot: FocusSessionDerivedSnapshot?
    let focusHistoryPublication: FocusHistoryPublication?
    /// The calibration generation at the time this entry was built.
    /// Tracked so the Widget can detect when time was recalibrated
    /// (timezone change, clock adjustment, DST) between timeline reloads.
    let calibrationGeneration: Int64

    init(
        date: Date,
        presentation: TinyBuddyDisplayPresentation,
        focusSessionSnapshot: FocusSessionDerivedSnapshot? = nil,
        focusHistoryPublication: FocusHistoryPublication? = nil,
        calibrationGeneration: Int64 = 0
    ) {
        self.date = date
        self.presentation = presentation
        self.focusSessionSnapshot = focusSessionSnapshot
        self.focusHistoryPublication = focusHistoryPublication
        self.calibrationGeneration = calibrationGeneration
    }
}

struct TinyBuddyProvider: TimelineProvider {
    private let timeEnvironment: TinyBuddyTimeEnvironment
    private let store: DailyStatsStore
    private let combinedSnapshotStore: TinyBuddyCombinedSnapshotStore
    private let refreshStatusStore: GitActivityRefreshStatusStore
    private let sharedDefaults: UserDefaults
    /// The Widget extension's own defaults domain. The bounded `.readFailed`
    /// probe budget lives here (never in the App Group shared domain) so a
    /// Widget process restart keeps the day's remaining budget.
    private let widgetDefaults: UserDefaults
    private static let logger = Logger(subsystem: "local.tinybuddy", category: "SharedSnapshot")
    private static let lastSeenCalibrationGenerationKey = "tinybuddy.widget.lastSeenCalibrationGeneration"
    private static let readFailureProbeDayKey = "tinybuddy.widget.readFailureProbe.day.v1"
    private static let readFailureProbeCountKey = "tinybuddy.widget.readFailureProbe.count.v1"

    private let configStore: TinyBuddyConfigStore

    init() {
        let timeEnvironment = TinyBuddyTimeEnvironment()
        self.timeEnvironment = timeEnvironment
        self.store = DailyStatsStore(timeEnvironment: timeEnvironment)
        self.combinedSnapshotStore = TinyBuddyCombinedSnapshotStore(repairOnLoad: false)
        self.refreshStatusStore = GitActivityRefreshStatusStore(
            timeEnvironment: timeEnvironment
        )
        self.sharedDefaults = TinyBuddySharedData.makeUserDefaults()
        self.widgetDefaults = UserDefaults.standard
        self.configStore = TinyBuddyConfigStore()
    }

    /// Returns the current calibration generation from the shared continuity
    /// record, or 0 if no record exists.
    private static func currentCalibrationGeneration(
        userDefaults: UserDefaults = TinyBuddySharedData.makeUserDefaults()
    ) -> Int64 {
        TinyBuddyTimeContinuityRecord.currentCalibrationGeneration(
            userDefaults: userDefaults
        )
    }

    func placeholder(in context: Context) -> TinyBuddyEntry {
        let timeContext = currentTimeContext()
        return entry(
            at: timeContext.now,
            snapshot: TinyBuddySnapshot(
                status: .idle,
                stats: DailyStats(dayIdentifier: "2026-07-01", focusCount: 0, completionCount: 0)
            ),
            activitySnapshot: GitTodayActivitySnapshot(
                focusBlockCount: 0,
                commitCount: 0,
                recentProjectName: "TinyBuddy"
            ),
            refreshStatus: GitActivityRefreshStatus(
                refreshedAt: timeContext.now,
                trigger: .launch,
                outcome: .succeeded,
                metrics: GitActivityRefreshMetrics(authorizedRootCount: 1, repositoryCount: 1)
            ),
            dataAvailability: .available,
            timeContext: timeContext
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (TinyBuddyEntry) -> Void) {
        completion(makeEntry(for: currentTimeContext()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TinyBuddyEntry>) -> Void) {
        let timeContext = currentTimeContext()
        let entry = makeEntry(for: timeContext)
        let rolloverContext = makeTimeContext(
            at: timeContext.nextDayBoundary,
            basedOn: timeContext
        )
        var entries = [entry]
        let rolloverEntry: TinyBuddyEntry?
        if let rolloverContext {
            let built = makeRolloverEntry(for: rolloverContext)
            rolloverEntry = built
            entries.append(built)
        } else {
            rolloverEntry = nil
        }
        // Shared-data writers explicitly reload this timeline when its semantic
        // content changes. A prebuilt midnight entry prevents yesterday's data
        // from surviving across the local-day boundary without creating a
        // periodic WidgetKit wakeup when nothing changed.
        //
        // State-aware self-scheduling complements those push reloads: a live
        // focus session advances its whole-minute elapsed metric on the
        // Widget's own cadence, a stale/loading snapshot self-heals toward
        // the authoritative combined snapshot, a genuine read failure probes
        // on a bounded 5/20/80-minute ladder (at most three probes per local
        // day, persisted in the Widget's own defaults), and a neutral
        // placeholder entry (no activity fields, no focus-history publication
        // — the prebuilt rollover and first-launch fallback) re-reads the
        // snapshot on the recovery cadence so committed data starts rendering
        // even when the app-side reload is missing or failed. Stable states
        // with data stay on `.never` so an unchanged Widget never asks for a
        // periodic wakeup.
        let readFailureProbeState = storedReadFailureProbeState(
            dayIdentifier: timeContext.dayIdentifier
        )
        let readFailureProbeCountUsed = readFailureProbeState.probeCount(
            on: timeContext.dayIdentifier
        )
        var nextRefreshDate = TinyBuddyWidgetTimelinePolicy.nextRefreshDate(
            state: entry.presentation.state,
            isFocusSessionActive: entry.focusHistoryPublication?.isFocusSessionActive == true,
            isFocusSessionPaused: entry.focusHistoryPublication?.isFocusSessionPaused == true,
            hasRenderableData: entryHasRenderableData(entry),
            readFailureReason: entry.presentation.readFailureReason,
            readFailureProbeCountUsed: readFailureProbeCountUsed,
            now: timeContext.now,
            dayBoundary: timeContext.nextDayBoundary
        )
        if nextRefreshDate != nil,
           entry.presentation.state == .readFailed,
           entry.focusHistoryPublication?.isFocusSessionActive != true,
           entry.focusHistoryPublication?.isFocusSessionPaused != true {
            // A read failure scheduled one probe from the bounded ladder. The
            // budget is keyed by the local day, so it resets at the boundary
            // and a repeated Widget reload with unchanged state can only
            // consume the remaining probes, never create an endless cadence.
            saveReadFailureProbeState(
                readFailureProbeState.recordingProbe(on: timeContext.dayIdentifier)
            )
        }
        if nextRefreshDate == nil,
           let rolloverEntry,
           let probe = TinyBuddyWidgetTimelinePolicy.nextRolloverProbeDate(
               dayBoundary: timeContext.nextDayBoundary,
               hasRenderableData: entryHasRenderableData(rolloverEntry)
           ) {
            // The rollover entry is a neutral placeholder for the next day.
            // Re-probe shortly after the boundary so the new day's committed
            // snapshot replaces it without depending on an app-side reload.
            nextRefreshDate = probe
        }
        if let nextRefreshDate {
            Self.logger.notice(
                "timeline self-scheduled state=\(entry.presentation.state.rawValue, privacy: .public) refresh=\(nextRefreshDate.timeIntervalSince(timeContext.now), privacy: .public)s readFailureProbes=\(readFailureProbeCountUsed, privacy: .public)"
            )
        }
        let timeline: Timeline<TinyBuddyEntry>
        if let nextRefreshDate {
            timeline = Timeline(entries: entries, policy: .after(nextRefreshDate))
        } else {
            timeline = Timeline(entries: entries, policy: .never)
        }
        completion(timeline)
    }

    /// Whether an entry carries data the Widget view can render: a Git
    /// activity field (even zero) or a focus-history publication. A neutral
    /// placeholder entry (prebuilt rollover, first-launch fallback, or a
    /// pet-slice-only snapshot) has neither and must self-schedule a
    /// re-read instead of relying on app-side push reloads.
    private func entryHasRenderableData(_ entry: TinyBuddyEntry) -> Bool {
        entry.presentation.showsActivityMetrics
            || entry.focusHistoryPublication != nil
    }

    /// Loads the persisted `.readFailed` probe budget for `dayIdentifier` from
    /// the Widget extension's own defaults domain. A stored budget from an
    /// earlier local day is ignored by `probeCount(on:)`, which resets the
    /// ladder for the new day.
    private func storedReadFailureProbeState(
        dayIdentifier: String
    ) -> TinyBuddyWidgetReadFailureProbeState {
        TinyBuddyWidgetReadFailureProbeState(
            dayIdentifier: widgetDefaults.string(
                forKey: Self.readFailureProbeDayKey
            ) ?? dayIdentifier,
            probeCount: widgetDefaults.integer(
                forKey: Self.readFailureProbeCountKey
            )
        )
    }

    private func saveReadFailureProbeState(
        _ state: TinyBuddyWidgetReadFailureProbeState
    ) {
        widgetDefaults.set(state.dayIdentifier, forKey: Self.readFailureProbeDayKey)
        widgetDefaults.set(state.probeCount, forKey: Self.readFailureProbeCountKey)
    }

    /// The prebuilt entry that owns the local-day boundary. It never reads the
    /// combined snapshot, because the new day's committed snapshot cannot exist
    /// yet, so it must not claim `.available` either: an available neutral
    /// snapshot resolves to `.idle` and renders "待机", which reads as "nothing
    /// to do today" instead of "today's data is not read yet". `.loading` keeps
    /// the placeholder honest, stays inside the renderable-data contract that
    /// drives the post-midnight re-probe, and schedules the same bounded
    /// recovery cadence until a real publication or this day's snapshot lands.
    private func makeRolloverEntry(for timeContext: TinyBuddyTimeContext) -> TinyBuddyEntry {
        let continuity = TinyBuddyTimeContinuityRecord.load(
            userDefaults: sharedDefaults
        )
        return entry(
            at: timeContext.now,
            snapshot: neutralSnapshot(dayIdentifier: timeContext.dayIdentifier),
            activitySnapshot: neutralActivitySnapshot,
            refreshStatus: nil,
            dataAvailability: .loading,
            timeContext: timeContext,
            calibrationGeneration: continuity.calibrationGeneration
        )
    }

    private func makeEntry(for timeContext: TinyBuddyTimeContext) -> TinyBuddyEntry {
        let expectedDayIdentifier = timeContext.dayIdentifier
        let refreshStatus = refreshStatusStore.load().flatMap { status in
            status.isForDisplayDay(in: timeContext) ? status : nil
        }

        let configVersion = configStore.loadConfigVersion()
        let configState: String
        if let configVersion {
            configState = "loaded version=\(configVersion)"
        } else {
            configState = "unavailable"
        }
        Self.logger.notice("app config \(configState, privacy: .public)")

        // Check time continuity.  If the calibration generation advanced since
        // the last timeline build, a time-environment change occurred that may
        // affect data staleness.
        let continuity = TinyBuddyTimeContinuityRecord.load(
            userDefaults: sharedDefaults
        )
        let lastSeenGeneration = sharedDefaults.value(
            forKey: Self.lastSeenCalibrationGenerationKey
        ) as? Int64 ?? 0
        if continuity.calibrationGeneration != lastSeenGeneration {
            Self.logger.notice(
                "time recalibrated generation=\(continuity.calibrationGeneration, privacy: .public) lastSeen=\(lastSeenGeneration, privacy: .public) day=\(continuity.lastObservedDayIdentifier, privacy: .public) zone=\(continuity.lastObservedTimeZoneIdentifier, privacy: .public)"
            )
            sharedDefaults.set(
                continuity.calibrationGeneration,
                forKey: Self.lastSeenCalibrationGenerationKey
            )
        }

        let combinedRead = combinedSnapshotStore.readValidated(
            expectedDayIdentifier: expectedDayIdentifier
        )
        if let observation = combinedRead.observation {
            Self.logger.error(
                "shared snapshot id=\(observation.identifier, privacy: .public) phase=\(observation.phase.rawValue, privacy: .public) reason=\(observation.reason.rawValue, privacy: .public) recovery=\(observation.recovery.rawValue, privacy: .public) attempt=\(observation.attemptCount, privacy: .public)"
            )
        }
        if let combinedSnapshot = combinedRead.snapshot {
            Self.logger.notice(
                "snapshot consumed schema=\(TinyBuddyCombinedSnapshotStore.currentSchemaVersion, privacy: .public) revision=\(combinedSnapshot.revision, privacy: .public) day=\(combinedSnapshot.dayIdentifier, privacy: .public)"
            )
            return entry(
                at: timeContext.now,
                snapshot: combinedSnapshot.snapshot,
                activitySnapshot: combinedSnapshot.activitySnapshot,
                refreshStatus: refreshStatus,
                dataAvailability: TinyBuddyDisplayDataAvailability(
                    observation: combinedRead.observation,
                    hasSnapshot: true
                ),
                timeContext: timeContext,
                focusSessionSnapshot: combinedSnapshot.focusSessionSnapshot,
                focusHistoryPublication: combinedSnapshot.focusHistoryPublication,
                calibrationGeneration: continuity.calibrationGeneration
            )
        }

        if let observation = combinedRead.observation,
           observation.reason == .staleData,
           let retainedSnapshot = combinedSnapshotStore.loadReadOnly(
               minimumDayIdentifier: expectedDayIdentifier
           ) ?? combinedSnapshotStore.loadReadOnly() {
            return entry(
                at: timeContext.now,
                snapshot: retainedSnapshot.snapshot,
                activitySnapshot: retainedSnapshot.activitySnapshot,
                refreshStatus: refreshStatus,
                dataAvailability: .stale,
                timeContext: timeContext,
                focusSessionSnapshot: retainedSnapshot.focusSessionSnapshot,
                focusHistoryPublication: retainedSnapshot.focusHistoryPublication,
                calibrationGeneration: continuity.calibrationGeneration
            )
        }

        // Post-upgrade self-healing: when the primary app is still rebuilding
        // state after a version upgrade, accept any valid snapshot regardless
        // of day to avoid showing a blank neutral state while the first
        // refresh is in flight.
        if TinyBuddyVersionUpgradeTracker.isPostUpgradeRebuildRequired(),
           let anySnapshot = combinedSnapshotStore.loadReadOnly() {
            Self.logger.notice(
                "widget self-healing accepted any-day snapshot day=\(anySnapshot.dayIdentifier, privacy: .public) revision=\(anySnapshot.revision, privacy: .public)"
            )
            return entry(
                at: timeContext.now,
                snapshot: anySnapshot.snapshot,
                activitySnapshot: anySnapshot.activitySnapshot,
                refreshStatus: refreshStatus,
                dataAvailability: .stale,
                timeContext: timeContext,
                focusSessionSnapshot: anySnapshot.focusSessionSnapshot,
                focusHistoryPublication: anySnapshot.focusHistoryPublication,
                calibrationGeneration: continuity.calibrationGeneration
            )
        }

        if let observation = combinedRead.observation,
           observation.reason == .staleData || observation.reason == .snapshotCorrupt {
            let fallbackSnapshot = store.loadSnapshot()
            return entry(
                at: timeContext.now,
                snapshot: fallbackSnapshot.stats.dayIdentifier == expectedDayIdentifier
                    ? fallbackSnapshot
                    : neutralSnapshot(dayIdentifier: expectedDayIdentifier),
                activitySnapshot: neutralActivitySnapshot,
                refreshStatus: refreshStatus,
                dataAvailability: TinyBuddyDisplayDataAvailability(
                    observation: observation,
                    hasSnapshot: false
                ),
                timeContext: timeContext,
                calibrationGeneration: continuity.calibrationGeneration
            )
        }

        return entry(
            at: timeContext.now,
            snapshot: neutralSnapshot(dayIdentifier: expectedDayIdentifier),
            activitySnapshot: neutralActivitySnapshot,
            refreshStatus: refreshStatus,
            dataAvailability: TinyBuddyDisplayDataAvailability(
                observation: combinedRead.observation,
                hasSnapshot: false
            ),
            timeContext: timeContext,
            calibrationGeneration: continuity.calibrationGeneration
        )
    }

    private func entry(
        at date: Date,
        snapshot: TinyBuddySnapshot,
        activitySnapshot: GitTodayActivitySnapshot,
        refreshStatus: GitActivityRefreshStatus?,
        dataAvailability: TinyBuddyDisplayDataAvailability,
        timeContext: TinyBuddyTimeContext,
        focusSessionSnapshot: FocusSessionDerivedSnapshot? = nil,
        focusHistoryPublication: FocusHistoryPublication? = nil,
        calibrationGeneration: Int64 = 0
    ) -> TinyBuddyEntry {
        TinyBuddyEntry(
            date: date,
            presentation: TinyBuddyDisplayPresentation(
                snapshot: snapshot,
                activitySnapshot: activitySnapshot,
                focusHistoryPublication: focusHistoryPublication,
                refreshStatus: refreshStatus,
                dataAvailability: dataAvailability,
                onboardingCompleted: TinyBuddyDisplaySharedState.onboardingCompleted(
                    userDefaults: sharedDefaults
                ) ?? true,
                locale: Locale(identifier: timeContext.signature.localeIdentifier),
                timeZone: timeContext.timeZone
            ),
            focusSessionSnapshot: focusSessionSnapshot,
            focusHistoryPublication: focusHistoryPublication,
            calibrationGeneration: calibrationGeneration
        )
    }

    private var neutralActivitySnapshot: GitTodayActivitySnapshot {
        GitTodayActivitySnapshot(
            focusBlockCount: nil,
            commitCount: nil,
            recentProjectName: nil
        )
    }

    private func neutralSnapshot(dayIdentifier: String) -> TinyBuddySnapshot {
        TinyBuddySnapshot(
            status: .idle,
            stats: DailyStats(dayIdentifier: dayIdentifier, focusCount: 0, completionCount: 0)
        )
    }

    private func currentTimeContext() -> TinyBuddyTimeContext {
        if let context = timeEnvironment.capture() {
            return context
        }
        let timeZone = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return TinyBuddyTimeContext(
            now: Date(timeIntervalSince1970: 0),
            timeZone: timeZone,
            locale: Locale(identifier: "en_US_POSIX"),
            sourceCalendar: calendar
        )!
    }

    private func makeTimeContext(
        at date: Date,
        basedOn context: TinyBuddyTimeContext
    ) -> TinyBuddyTimeContext? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = context.timeZone
        return TinyBuddyTimeContext(
            now: date,
            timeZone: context.timeZone,
            locale: Locale(identifier: context.signature.localeIdentifier),
            sourceCalendar: calendar
        )
    }
}

struct TinyBuddyWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var widgetRenderingMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.colorScheme) private var colorScheme

    let entry: TinyBuddyEntry

    private var presentation: TinyBuddyDisplayPresentation {
        entry.presentation
    }

    private var visibleFocusHistoryPublication: FocusHistoryPublication? {
        guard presentation.state.isActivityState else { return nil }
        return entry.focusHistoryPublication
    }

    private var focusSessionSummary: String? {
        presentation.focusSessionSummary(
            publication: visibleFocusHistoryPublication,
            at: entry.date
        )
    }

    private var focusWeekSummary: String? {
        guard let publication = visibleFocusHistoryPublication,
              let duration = publication.currentWeekDuration(at: entry.date) else {
            return nil
        }
        let minutes = Int(duration / 60)
        return "本周 \(minutes / 60) 小时 \(minutes % 60) 分"
    }

    /// Today's primary metric is elapsed time from the same authoritative
    /// publication as the App. Git focus-block counts never substitute for it.
    private var focusMetricDuration: TimeInterval? {
        if presentation.state == .stale {
            // A `.stale` panel renders the retained snapshot's completion
            // count, so it keeps that same snapshot's retained day focus total
            // rather than pairing a real number with `未知`. The retained total
            // is the publication's *stored* value, not its live projection:
            // `currentDayDuration(at:)` adds `now - capturedAt` while the
            // retained publication's anchor was still running, and a retained
            // snapshot's anchor can stay running when the App was killed
            // mid-session. Projecting it would let the wall clock advance — and
            // never bound — a number that belongs to a frozen moment. The
            // live-focus summaries stay hidden for this state for the same
            // reason: the stored total may be reported, a claim about the
            // current session or week may not.
            return entry.focusHistoryPublication?.snapshot.recentDays.last?.focusDuration
        }
        return visibleFocusHistoryPublication?.currentDayDuration(at: entry.date)
    }

    /// The cutoff a `.stale` panel's retained numbers belong to, for example
    /// `截至 07-18 08:05`. The text comes only from the shared presentation, so
    /// it is always derived from the retained snapshot's own day and write
    /// instant — never from `entry.date`, the clock, or a locally formatted
    /// timestamp. The presentation decides presence; the layout repeats that
    /// decision so every size and text scale renders it with the numbers.
    @ViewBuilder
    private var retainedDataBadge: some View {
        if layout.showsRetainedDataBadge, let staleCutoffText = presentation.staleCutoffText {
            Text(staleCutoffText)
                .font(.caption2)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private var focusMetricText: String {
        FocusHistoryDurationFormatter.text(for: focusMetricDuration)
    }

    private var focusMetricIsKnown: Bool {
        focusMetricDuration != nil
    }

    private var displayEnvironment: TinyBuddyDisplayEnvironment {
        TinyBuddyDisplayEnvironment(
            size: family == .systemMedium ? .expanded : .compact,
            textScale: dynamicTypeSize.isAccessibilitySize ? .accessibility : .standard,
            increasedContrast: colorSchemeContrast == .increased,
            reduceMotion: accessibilityReduceMotion,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    private var usesSimplifiedRendering: Bool {
        widgetRenderingMode == .accented || widgetRenderingMode == .vibrant
    }

    private var layout: TinyBuddyDisplayLayout {
        TinyBuddyDisplayLayout(presentation: presentation, environment: displayEnvironment)
    }

    private var statusAccent: Color {
        HUDTheme.statusAccent(
            for: presentation.accentRole,
            colorScheme: colorScheme,
            increasedContrast: layout.usesEnhancedContrast
        )
    }

    private var primaryText: Color {
        HUDTheme.primaryTextColor(
            for: colorScheme,
            increasedContrast: layout.usesEnhancedContrast
        )
    }

    private var secondaryText: Color {
        HUDTheme.secondaryTextColor(
            for: colorScheme,
            increasedContrast: layout.usesEnhancedContrast
        )
    }

    private var panelFill: LinearGradient {
        HUDTheme.panelFill(
            for: colorScheme,
            increasedContrast: layout.usesEnhancedContrast
        )
    }

    var body: some View {
        Group {
            if usesSimplifiedRendering {
                switch family {
                case .systemMedium:
                    simplifiedMediumBody
                default:
                    simplifiedSmallBody
                }
            } else {
                switch family {
                case .systemMedium:
                    mediumBody
                default:
                    smallBody
                }
            }
        }
        .containerBackground(for: .widget) {
            HUDTheme.backgroundFill(
                for: colorScheme,
                increasedContrast: layout.usesEnhancedContrast
            )
        }
        .transaction { transaction in
            if layout.allowsMotion == false {
                transaction.disablesAnimations = true
            }
        }
        .accessibilityLabel(widgetAccessibilityLabel)
    }

    /// macOS desktop widgets can use accented or vibrant rendering, which
    /// removes the container background and flattens custom colors. Keep that
    /// presentation legible by avoiding the full-color reactor, gradients,
    /// and low-opacity text used by the HUD-style layout.
    private var simplifiedSmallBody: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("TINYBUDDY")
                .font(.caption2.weight(.bold).monospaced())
                .accessibilityHidden(true)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: presentation.systemImage)
                    .font(.headline.weight(.semibold))
                    .accessibilityHidden(true)
                Text(presentation.statusTitle)
                    .font(.headline.weight(.heavy))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }

            if layout.showsMessage {
                Text(presentation.message)
                    .font(.caption)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }

            if layout.showsMetrics {
                HStack(alignment: .top, spacing: 12) {
                    simplifiedMetric(title: "今日专注", value: focusMetricText)
                    simplifiedMetric(title: "今日完成", value: presentation.completionCountText)
                }
            }

            retainedDataBadge
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(12)
    }

    private var simplifiedMediumBody: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("TINYBUDDY")
                    .font(.caption2.weight(.bold).monospaced())
                    .accessibilityHidden(true)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: presentation.systemImage)
                        .font(.title3.weight(.semibold))
                        .accessibilityHidden(true)
                    Text(presentation.statusTitle)
                        .font(.title3.weight(.heavy))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                }

                if layout.showsMessage {
                    Text(presentation.message)
                        .font(.caption)
                        .lineLimit(2)
                }

                if let focusSessionSummary {
                    Text(focusSessionSummary)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }

                if layout.showsProject, let recentProjectName = presentation.recentProjectName {
                    Text(recentProjectName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                retainedDataBadge
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if layout.showsMetrics {
                VStack(alignment: .leading, spacing: 10) {
                    simplifiedMetric(title: "今日专注", value: focusMetricText)
                    simplifiedMetric(title: "今日完成", value: presentation.completionCountText)
                }
            }
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(14)
    }

    private func simplifiedMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
            Text(value)
                .font(.title3.weight(.heavy))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private var widgetAccessibilityLabel: String {
        var parts = ["TinyBuddy"]
        parts.append(presentation.statusTitle)
        // The cutoff scopes the retained numbers, so it is read ahead of them:
        // VoiceOver must never announce retained metrics without the moment
        // they belong to.
        if let staleCutoffText = presentation.staleCutoffText {
            parts.append(staleCutoffText)
        }
        // The metric parts follow the same exposure gate as the view: a reader
        // must never be read numbers the panel does not show. That also means a
        // `.stale` snapshot without a cutoff announces no retained numbers at
        // all, because no surface exposes them next to it.
        if presentation.showsActivityMetrics || presentation.showsRetainedActivityMetrics {
            if focusMetricIsKnown {
                parts.append("今日专注 \(focusMetricText)")
            } else if !focusMetricIsKnown {
                parts.append("今日专注未知")
            }
            if presentation.completionCount > 0 {
                parts.append("今日完成 \(presentation.completionCountText)")
            }
        }
        if let project = presentation.recentProjectName {
            parts.append("最近项目 \(project)")
        }
        return parts.joined(separator: "，")
    }

    private var smallBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if layout.showsExpression {
                    TinyBuddyArcReactorCore(showsLabel: false)
                        .scaleEffect(0.58)
                        .frame(width: 56, height: 56)
                        .overlay {
                            Text(presentation.expression)
                                .font(.caption2.weight(.heavy))
                                .foregroundStyle(HUDTheme.darkMetal.opacity(0.82))
                                .lineLimit(1)
                                .minimumScaleFactor(0.72)
                        }
                }

                statusContent(compact: true)
            }

            if layout.showsMetrics {
                metrics
            }

            retainedDataBadge
                .foregroundStyle(secondaryText)

            if layout.showsDataDate, let dataDateText = presentation.dataDateText {
                Text(dataDateText)
                    .font(.caption2)
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(12)
    }

    private var mediumBody: some View {
        HStack(alignment: .center, spacing: 10) {
            if layout.showsExpression {
                TinyBuddyArcReactorCore()
                    .frame(width: 94, height: 94)
            }

            VStack(alignment: .leading, spacing: 7) {
                statusContent(compact: false)

                if layout.showsMetrics {
                    metrics
                }

                retainedDataBadge
                    .foregroundStyle(secondaryText)

                if layout.showsProject || layout.showsDataDate {
                    HStack(spacing: 8) {
                        if layout.showsProject, let recentProjectName = presentation.recentProjectName {
                            Text(recentProjectName)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(primaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .layoutPriority(1)
                        }

                        if layout.showsDataDate, let dataDateText = presentation.dataDateText {
                            Text(dataDateText)
                                .font(.caption2)
                                .foregroundStyle(secondaryText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(panelFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(
                                HUDTheme.panelBorder(
                                    for: colorScheme,
                                    increasedContrast: layout.usesEnhancedContrast
                                ),
                                lineWidth: 1
                            )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(mediumBodyBottomPanelLabel)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(12)
    }

    private func statusContent(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            if layout.showsBrandLabel {
                Text("TINYBUDDY")
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(secondaryText)
                    .accessibilityHidden(true)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: presentation.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(statusAccent)
                    .accessibilityHidden(true)

                Text(presentation.statusTitle)
                    .font(compact ? .headline.weight(.heavy) : .title3.weight(.heavy))
                    .foregroundStyle(statusAccent)
                    .lineLimit(layout.titleLineLimit)
                    .minimumScaleFactor(0.72)
                    .layoutPriority(2)
            }

            if layout.showsMessage {
                Text(presentation.message)
                    .font(.caption)
                    .foregroundStyle(secondaryText)
                    .lineLimit(layout.messageLineLimit)
                    .layoutPriority(1)
            }
            if let focusSessionSummary {
                Text(focusSessionSummary)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
            }
            if !compact, let focusWeekSummary {
                Text(focusWeekSummary)
                    .font(.caption2)
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var metrics: some View {
        if layout.stacksMetricsVertically {
            VStack(spacing: 6) {
                metric(title: "今日专注", value: focusMetricText)
                metric(title: "今日完成", value: presentation.completionCountText)
            }
        } else {
            HStack(spacing: 6) {
                metric(title: "今日专注", value: focusMetricText)
                metric(title: "今日完成", value: presentation.completionCountText)
            }
        }
    }

    private func metric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.semibold).monospaced())
                .foregroundStyle(secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .font(.title3.weight(.heavy))
                .foregroundStyle(primaryText)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .background(panelFill)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(statusAccent.opacity(layout.usesEnhancedContrast ? 0.76 : 0.42), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) \(value)")
    }

    private func panelLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospaced())
            .foregroundStyle(secondaryText)
    }

    private var mediumBodyBottomPanelLabel: String {
        var parts: [String] = []
        if let project = presentation.recentProjectName {
            parts.append("最近项目：\(project)")
        }
        if let date = presentation.dataDateText {
            parts.append("\(date)")
        }
        if let staleCutoffText = presentation.staleCutoffText {
            parts.append(staleCutoffText)
        }
        return parts.joined(separator: "，")
    }
}

struct TinyBuddyWidget: Widget {
    let kind = "TinyBuddyWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: TinyBuddyProvider()) { entry in
            TinyBuddyWidgetView(entry: entry)
        }
        .configurationDisplayName("TinyBuddy")
        .description("显示当前宠物状态和今日专注统计。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct TinyBuddyWidgetBundle: WidgetBundle {
    var body: some Widget {
        TinyBuddyWidget()
    }
}

#if DEBUG
struct TinyBuddyWidgetView_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            TinyBuddyWidgetView(entry: previewEntry(status: .idle, focusCount: 2, completionCount: 1))
                .previewContext(WidgetPreviewContext(family: .systemSmall))
                .previewDisplayName("Small")

            TinyBuddyWidgetView(
                entry: previewEntry(
                    status: .focusing,
                    focusCount: 5,
                    completionCount: 3,
                    activitySnapshot: GitTodayActivitySnapshot(
                        focusBlockCount: 4,
                        commitCount: 7,
                        recentProjectName: "TinyBuddy"
                    )
                )
            )
            .previewContext(WidgetPreviewContext(family: .systemMedium))
            .previewDisplayName("Medium HUD")

            TinyBuddyWidgetView(
                entry: previewEntry(
                    status: .completedOnce,
                    focusCount: 3,
                    completionCount: 8,
                    activitySnapshot: GitTodayActivitySnapshot(
                        focusBlockCount: 3,
                        commitCount: 8,
                        recentProjectName: "TinyBuddyDesktopWidgetPrototype"
                    )
                )
            )
            .previewContext(WidgetPreviewContext(family: .systemMedium))
            .previewDisplayName("Medium Long Project")
        }
    }

    private static func previewEntry(
        status: PetStatus,
        focusCount: Int,
        completionCount: Int,
        activitySnapshot: GitTodayActivitySnapshot = GitTodayActivitySnapshot(
            focusBlockCount: 0,
            commitCount: 0,
            recentProjectName: nil
        )
    ) -> TinyBuddyEntry {
        let date = Date()
        return TinyBuddyEntry(
            date: date,
            presentation: TinyBuddyDisplayPresentation(
                snapshot: TinyBuddySnapshot(
                    status: status,
                    stats: DailyStats(
                        dayIdentifier: "2026-07-01",
                        focusCount: focusCount,
                        completionCount: completionCount
                    )
                ),
                activitySnapshot: activitySnapshot,
                refreshStatus: GitActivityRefreshStatus(
                    refreshedAt: date,
                    trigger: .launch,
                    outcome: .succeeded,
                    metrics: GitActivityRefreshMetrics(authorizedRootCount: 1, repositoryCount: 1)
                ),
                locale: Locale(identifier: "zh_CN"),
                timeZone: .current
            )
        )
    }
}
#endif
