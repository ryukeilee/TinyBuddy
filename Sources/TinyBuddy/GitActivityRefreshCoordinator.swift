import AppKit
import Foundation
import OSLog
import TinyBuddyCore
import WidgetKit
import Darwin

extension Notification.Name {
    static let gitActivityRefreshStatusDidChange = Notification.Name("TinyBuddy.gitActivityRefreshStatusDidChange")
    static let gitActivityRefreshDidStart = Notification.Name("TinyBuddy.gitActivityRefreshDidStart")
    static let gitActivityRefreshRequested = Notification.Name("TinyBuddy.gitActivityRefreshRequested")
    static let gitActivitySnapshotDidChange = Notification.Name("TinyBuddy.gitActivitySnapshotDidChange")
    static let gitScanRootAuthorizationRequested = Notification.Name("TinyBuddy.gitScanRootAuthorizationRequested")
    static let tinyBuddyTimeEnvironmentDidChange = Notification.Name("TinyBuddy.timeEnvironmentDidChange")
    static let tinyBuddyTimeRecalibrationRequired = Notification.Name("TinyBuddy.timeRecalibrationRequired")
}

enum TinyBuddyLifecycleNotification {
    static let generationKey = "TinyBuddy.lifecycleGeneration"
    static let sequenceKey = "TinyBuddy.lifecycleNotificationSequence"
}

enum GitRefreshScriptOutcome: String, Equatable {
    case success
    case partial
    case skipped
    case failed
    case unknown

    init(metricsValue: String) {
        self = Self(rawValue: metricsValue) ?? .unknown
    }
}

struct GitRefreshScriptMetrics: Equatable {
    let repositoryCount: Int?
    let invalidRepositoryCount: Int?
    let refreshOutcome: GitRefreshScriptOutcome?
    let cacheHitCount: Int?
    let reflogUnchangedSkipCount: Int?
    let recomputedRepositoryCount: Int?
    let retainedRepositoryCount: Int?
    let sharedDataWritten: Bool?

    init(
        repositoryCount: Int?,
        invalidRepositoryCount: Int? = nil,
        refreshOutcome: GitRefreshScriptOutcome? = nil,
        cacheHitCount: Int?,
        reflogUnchangedSkipCount: Int?,
        recomputedRepositoryCount: Int?,
        retainedRepositoryCount: Int? = nil,
        sharedDataWritten: Bool?
    ) {
        self.repositoryCount = repositoryCount
        self.invalidRepositoryCount = invalidRepositoryCount
        self.refreshOutcome = refreshOutcome
        self.cacheHitCount = cacheHitCount
        self.reflogUnchangedSkipCount = reflogUnchangedSkipCount
        self.recomputedRepositoryCount = recomputedRepositoryCount
        self.retainedRepositoryCount = retainedRepositoryCount
        self.sharedDataWritten = sharedDataWritten
    }
}

struct GitRefreshScriptResult {
    let standardOutput: String
    let standardError: String
    let metrics: GitRefreshScriptMetrics?
}

struct GitRefreshTimeScopeLease: Equatable {
    let token: String
    let fileURL: URL?
}

struct GitRefreshScriptResultParser {
    static let metricsPrefix = "TINYBUDDY_REFRESH_METRICS\t"

    static func parseMetrics(from standardOutput: String) -> GitRefreshScriptMetrics? {
        let metricsLine = standardOutput
            .split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix(metricsPrefix) }
            .map(String.init)

        guard let metricsLine else {
            return nil
        }

        let payload = String(metricsLine.dropFirst(metricsPrefix.count))
        var values: [String: String] = [:]
        for field in payload.split(separator: "\t") {
            let parts = field.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                continue
            }
            values[parts[0]] = parts[1]
        }

        return GitRefreshScriptMetrics(
            repositoryCount: values["repository_count"].flatMap(Int.init),
            invalidRepositoryCount: values["invalid_repository_count"].flatMap(Int.init),
            refreshOutcome: values["refresh_outcome"].map(GitRefreshScriptOutcome.init(metricsValue:)),
            cacheHitCount: values["cache_hit_count"].flatMap(Int.init),
            reflogUnchangedSkipCount: values["reflog_unchanged_skip_count"].flatMap(Int.init),
            recomputedRepositoryCount: values["recomputed_repository_count"].flatMap(Int.init),
            retainedRepositoryCount: values["retained_repository_count"].flatMap(Int.init),
            sharedDataWritten: values["shared_data_written"].flatMap { value in
                switch value {
                case "1":
                    return true
                case "0":
                    return false
                default:
                    return nil
                }
            }
        )
    }

    static func outputWithoutMetricsLine(_ standardOutput: String) -> String {
        standardOutput
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix(metricsPrefix) }
            .map(String.init)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class GitRefreshScriptExecutionController: @unchecked Sendable {
    private let lock = NSLock()
    private weak var process: Process?
    private var cancellationRequested = false

    func register(_ process: Process) {
        lock.lock()
        self.process = process
        cancellationRequested = false
        lock.unlock()
    }

    func shouldStart(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.process === process && !cancellationRequested
    }

    func clear(_ process: Process) {
        lock.lock()
        if self.process === process {
            self.process = nil
            cancellationRequested = false
        }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let process = self.process
        cancellationRequested = process != nil
        lock.unlock()

        guard let process, process.isRunning else {
            return
        }
        process.terminate()
    }
}

private struct GitRefreshScriptExecutionError: LocalizedError {
    let terminationStatus: Int32
    let standardOutput: String
    let standardError: String
    let metrics: GitRefreshScriptMetrics?

    var errorDescription: String? {
        "refresh script exited with status \(terminationStatus)"
    }
}

final class GitActivityRefreshCoordinator: @unchecked Sendable {
    typealias ScriptRunner = @Sendable (
        URL,
        [URL],
        [String],
        [String],
        TinyBuddyTimeContext,
        GitRefreshTimeScopeLease
    ) throws -> GitRefreshScriptResult
    typealias ScriptURLProvider = () -> URL?
    typealias AuthorizedRootsProvider = () -> GitScanRootAccessResult
    typealias ExclusionRulesProvider = () -> [String]
    typealias DiagnosticRecorder = (GitActivityRefreshDiagnostic, GitTodayActivityRefreshTrigger) -> Void
    typealias TimeScopePublisher = (String) -> URL?
    typealias ActivityCommitHook = () -> Void
    typealias ActivityDidCommitHook = @Sendable (
        _ previous: GitTodayActivitySnapshot?,
        _ current: GitTodayActivitySnapshot
    ) -> Void
    typealias PowerStateProvider = () -> TinyBuddyPowerState
    typealias RepositoryDiscoveryCacheInvalidator = () -> Void
    typealias RepositoryChangeMonitorFactory = (
        _ changeHandler: @escaping (GitRepositoryChangeImpact) -> Void
    ) -> GitRepositoryChangeMonitoring
    typealias ResidentFreshnessInputProvider = () -> (
        committedDayIdentifier: String?,
        committedRevision: Int?,
        lastBoundaryCheckAt: Date?
    )

    private enum PendingRefreshKind: Int {
        case wake
        case repositoryChange
        case manual
        case authorization
    }

    private struct PendingRefreshRequest {
        let kind: PendingRefreshKind
        let trigger: GitTodayActivityRefreshTrigger
        let requestedAt: Date
    }

    /// Identifies one concrete script execution.  A lifecycle generation is
    /// necessary for time/sleep invalidation, but it is not enough when a
    /// configuration or authorization change replaces a still-running scan in
    /// the same lifecycle.  The per-execution identifier keeps a late result
    /// from publishing status, snapshots, or a Widget reload after its
    /// replacement has been requested.
    private struct RefreshExecution: Equatable {
        let identifier: UInt64
        let lifecycleGeneration: Int
        let continuityGenerationAtStart: Int64
    }

    private struct RefreshActivityContent: Equatable {
        let focusBlockCount: Int
        let commitCount: Int
        let recentProjectName: String?

        init(_ snapshot: GitTodayActivitySnapshot?) {
            focusBlockCount = max(0, snapshot?.focusBlockCount ?? 0)
            commitCount = max(0, snapshot?.commitCount ?? 0)
            let projectName = snapshot?.recentProjectName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            recentProjectName = projectName?.isEmpty == false ? projectName : nil
        }
    }

    private struct StableWidgetPresentation: Equatable {
        let transitionIdentity: String
        let message: String
        let actionTitle: String?
        let focusCountText: String
        let completionCountText: String
        let recentProjectName: String?
        let dataDateText: String?
        let showsActivityMetrics: Bool

        init(_ presentation: TinyBuddyDisplayPresentation) {
            transitionIdentity = presentation.transitionIdentity
            message = presentation.message
            actionTitle = presentation.actionTitle
            focusCountText = presentation.focusCountText
            completionCountText = presentation.completionCountText
            recentProjectName = presentation.recentProjectName
            dataDateText = presentation.dataDateText
            showsActivityMetrics = presentation.showsActivityMetrics
        }
    }

    private struct PublishedWidgetContent: Equatable {
        let dayIdentifier: String
        let presentation: StableWidgetPresentation

        init(
            dayIdentifier: String,
            snapshot: TinyBuddySnapshot,
            refreshStatus: GitActivityRefreshStatus?,
            activitySnapshot: GitTodayActivitySnapshot,
            timeContext: TinyBuddyTimeContext
        ) {
            self.dayIdentifier = dayIdentifier
            presentation = StableWidgetPresentation(TinyBuddyDisplayPresentation(
                snapshot: snapshot,
                activitySnapshot: activitySnapshot,
                refreshStatus: refreshStatus,
                dataAvailability: refreshStatus == nil ? .loading : .available,
                locale: Locale(identifier: timeContext.signature.localeIdentifier),
                timeZone: timeContext.timeZone
            ))
        }
    }

    private enum ActivityCommitPreparation {
        case failed(GitActivityRefreshDiagnostic)
        case prepared(
            didPublishSnapshot: Bool,
            didChangeWidgetActivity: Bool,
            previousActivity: GitTodayActivitySnapshot?,
            currentActivity: GitTodayActivitySnapshot
        )
    }

    private let activityStore: GitTodayActivityStore
    private let dailyStatsStore: DailyStatsStore
    private let combinedSnapshotStore: TinyBuddyCombinedSnapshotStore
    private let refreshStatusStore: GitActivityRefreshStatusStore
    private let widgetReloader: () throws -> Void
    private let sharedSnapshotDiagnosticRecorder: TinyBuddySharedSnapshotDiagnosticRecorder
    private let scriptRunner: ScriptRunner
    private let cancelScript: () -> Void
    private let scriptURLProvider: ScriptURLProvider
    private let authorizedRootsProvider: AuthorizedRootsProvider
    private let exclusionRulesProvider: ExclusionRulesProvider
    private let gitCommandExecutor: GitCommandExecutor?
    private let timeEnvironment: TinyBuddyTimeEnvironment
    private let monotonicTimeProvider: () -> TimeInterval
    /// Runs `work` after `delay` seconds. Production uses the main queue; tests
    /// inject a deterministic scheduler so queued directory-recovery retries
    /// fire on virtual time instead of real time.
    private let scheduleAfterDelay: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    private let continuityRecordProvider: () -> TinyBuddyTimeContinuityRecord
    private let powerStateProvider: PowerStateProvider
    private let timeScopePublisher: TimeScopePublisher
    private let beforeActivityCommit: ActivityCommitHook
    private let activityDidCommit: ActivityDidCommitHook
    private let projectDiscoveryCommit: @Sendable (_ completeScan: Bool) -> Void
    private let repositoryChangeMonitorFactory: RepositoryChangeMonitorFactory?
    private let repositoryDiscoveryCacheInvalidator: RepositoryDiscoveryCacheInvalidator
    private let residentFreshnessInputProvider: ResidentFreshnessInputProvider
    private let workspaceNotificationCenter: NotificationCenter
    private let statusNotificationCenter: NotificationCenter
    private let diagnosticRecorder: DiagnosticRecorder
    private let refreshInterval: TimeInterval
    private let minimumRefreshSpacing: TimeInterval
    private let wakeRefreshCoalescingInterval: TimeInterval
    private let immediateRefreshCoalescingInterval: TimeInterval
    private let repositoryChangeDebounceInterval: TimeInterval
    private let repositoryMonitoringStartDelay: TimeInterval
    private let foregroundActivationRefreshDelay: TimeInterval
    private let minimumPowerStateRefreshInterval: TimeInterval
    private let clockDiscontinuityTolerance: TimeInterval
    private let refreshQueue = DispatchQueue(label: "TinyBuddy.GitActivityRefresh", qos: .utility)
    private let activityCommitLock = NSLock()

    private var timer: Timer?
    private var dayBoundaryTimer: Timer?
    private var repositoryChangeDebounceTimer: Timer?
    private var repositoryMonitoringStartTimer: Timer?
    private var foregroundActivationRefreshTimer: Timer?
    private var repositoryChangeMonitor: GitRepositoryChangeMonitoring?
    private var workspaceNotificationObservers: [NSObjectProtocol] = []
    private var isStarted = false
    private var lifecycleGeneration = 0
    private var lifecycleNotificationSequence = 0
    private var activityCommitGeneration = 0
    private var activityCommitRefreshIdentifier: UInt64?
    private var nextRefreshExecutionIdentifier: UInt64 = 0
    private var activeRefreshExecution: RefreshExecution?
    private var activeTimeContext: TinyBuddyTimeContext
    private var currentTimeScopeToken = UUID().uuidString
    private var currentTimeScopeFileURL: URL?
    private var needsWakeRevalidation = false
    private var isApplicationActive = false
    private var isInterfaceVisible = true
    private var powerState = TinyBuddyPowerState(
        isOnBatteryPower: false,
        isLowPowerModeEnabled: false
    )
    private var isRefreshing: Bool {
        activeRefreshExecution != nil
    }
    private var repositoryDiscoveryRescanPending = false
    private var repositoryDiscoveryInvalidatedPaths = Set<String>()
    private var isPeriodicRefreshSuspended = false
    private var scheduledRefreshInterval: TimeInterval?
    private var lastSuccessfulRefreshAt: Date?
    private var unchangedRefreshStreak = 0
    private var lastRefreshAttemptMonotonicTime: TimeInterval?
    private var lastRefreshFailureMonotonicTime: TimeInterval?
    private var lastWakeRefreshMonotonicTime: TimeInterval?
    private var lastImmediateRefreshMonotonicTime: TimeInterval?
    private var lastPowerStateRefreshMonotonicTime: TimeInterval?
    private var didReloadWidgetDuringCurrentRefresh = false
    private var lastWidgetContent: PublishedWidgetContent
    private var pendingRefreshRequest: PendingRefreshRequest?
    private var directoryRecoveryRemainingAttempts = 0
    private var hasExhaustedDirectoryRecovery = false
    /// Advanced whenever a refresh succeeds while recovery retries are queued.
    /// A queued retry that observes a newer generation was cancelled by that
    /// success and must neither decrement the (already reset) budget nor mark
    /// recovery as exhausted.
    private var directoryRecoveryGeneration = 0

    private static let schedulingLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.ryukeili.TinyBuddy",
        category: "RefreshScheduling"
    )

    init(
        activityStore: GitTodayActivityStore = GitTodayActivityStore(),
        dailyStatsStore: DailyStatsStore = DailyStatsStore(),
        combinedSnapshotStore: TinyBuddyCombinedSnapshotStore? = nil,
        refreshStatusStore: GitActivityRefreshStatusStore = GitActivityRefreshStatusStore(),
        gitScanRootStore: GitScanRootAuthorizationStore = GitScanRootAuthorizationStore(),
        refreshInterval: TimeInterval = 5 * 60,
        minimumRefreshSpacing: TimeInterval = 60,
        scheduleAfterDelay: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        },
        widgetReloader: @escaping () throws -> Void = {
            TinyBuddyWidgetReloadCoordinator.shared.requestReload()
        },
        scriptURLProvider: @escaping ScriptURLProvider = GitActivityRefreshCoordinator.locateRefreshScript,
        scriptRunner: ScriptRunner? = nil,
        cancelScript: @escaping () -> Void = {},
        authorizedRootsProvider: AuthorizedRootsProvider? = nil,
        exclusionRulesProvider: @escaping ExclusionRulesProvider = { [] },
        timeEnvironment: TinyBuddyTimeEnvironment? = nil,
        dateProvider: @escaping () -> Date = Date.init,
        monotonicTimeProvider: @escaping () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        },
        powerStateProvider: @escaping PowerStateProvider = {
            TinyBuddyPowerState.current()
        },
        timeScopePublisher: TimeScopePublisher? = nil,
        beforeActivityCommit: @escaping ActivityCommitHook = {},
        activityDidCommit: @escaping ActivityDidCommitHook = { _, _ in },
        projectDiscoveryCommit: @escaping @Sendable (_ completeScan: Bool) -> Void = { _ in },
        repositoryChangeMonitorFactory: RepositoryChangeMonitorFactory? = nil,
        repositoryDiscoveryCacheInvalidator: @escaping RepositoryDiscoveryCacheInvalidator = GitActivityRefreshCoordinator.invalidateRepositoryDiscoveryCache,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        statusNotificationCenter: NotificationCenter = .default,
        diagnosticRecorder: @escaping DiagnosticRecorder = GitActivityRefreshCoordinator.logDiagnostic(_:trigger:),
        sharedSnapshotDiagnosticRecorder: TinyBuddySharedSnapshotDiagnosticRecorder = .shared,
        gitCommandExecutor: GitCommandExecutor? = nil,
        wakeRefreshCoalescingInterval: TimeInterval = 5,
        immediateRefreshCoalescingInterval: TimeInterval = 5,
        repositoryChangeDebounceInterval: TimeInterval = 5,
        repositoryMonitoringStartDelay: TimeInterval = 5,
        foregroundActivationRefreshDelay: TimeInterval = 5,
        minimumPowerStateRefreshInterval: TimeInterval = 30,
        clockDiscontinuityTolerance: TimeInterval = 5,
        continuityRecordProvider: @escaping () -> TinyBuddyTimeContinuityRecord = {
            TinyBuddyTimeContinuityRecord.load()
        },
        residentFreshnessInputProvider: ResidentFreshnessInputProvider? = nil
    ) {
        var adapterCalendar = Calendar.autoupdatingCurrent
        adapterCalendar.timeZone = .autoupdatingCurrent
        let resolvedTimeEnvironment = timeEnvironment ?? TinyBuddyTimeEnvironment(
            calendar: adapterCalendar,
            dateProvider: dateProvider
        )
        let initialTimeContext = resolvedTimeEnvironment.capture()
            ?? GitActivityRefreshCoordinator.fallbackTimeContext
        self.activityStore = activityStore
        self.dailyStatsStore = dailyStatsStore
        let resolvedCombinedSnapshotStore = combinedSnapshotStore ?? dailyStatsStore.makeCombinedSnapshotStore()
        self.combinedSnapshotStore = resolvedCombinedSnapshotStore
        self.residentFreshnessInputProvider = residentFreshnessInputProvider ?? {
            let residencyRecordStore = TinyBuddyResidencyRecordStore()
            let snapshot = resolvedCombinedSnapshotStore.readValidated().snapshot
            return (
                committedDayIdentifier: snapshot?.dayIdentifier,
                committedRevision: snapshot.flatMap { Int(exactly: $0.revision) },
                lastBoundaryCheckAt: residencyRecordStore.loadRecord()?.lastBoundaryCheckAt
            )
        }
        self.refreshStatusStore = refreshStatusStore
        self.refreshInterval = refreshInterval
        self.minimumRefreshSpacing = minimumRefreshSpacing
        self.widgetReloader = widgetReloader
        self.sharedSnapshotDiagnosticRecorder = sharedSnapshotDiagnosticRecorder
        self.scriptURLProvider = scriptURLProvider
        if let scriptRunner {
            self.scriptRunner = scriptRunner
            let originalCancel = cancelScript
            let executor = gitCommandExecutor
            self.cancelScript = {
                executor?.cancelAll()
                originalCancel()
            }
        } else {
            let executionController = GitRefreshScriptExecutionController()
            let executor = gitCommandExecutor
            self.scriptRunner = { scriptURL, rootURLs, exclusions, invalidatedRoots, timeContext, timeScopeLease in
                try GitActivityRefreshCoordinator.runScript(
                    at: scriptURL,
                    scanningRoots: rootURLs,
                    excluding: exclusions,
                    invalidatingDiscoveryUnder: invalidatedRoots,
                    timeContext: timeContext,
                    timeScopeLease: timeScopeLease,
                    executionController: executionController
                )
            }
            self.cancelScript = {
                executor?.cancelAll()
                executionController.cancel()
            }
        }
        self.gitCommandExecutor = gitCommandExecutor
        self.authorizedRootsProvider = authorizedRootsProvider ?? gitScanRootStore.accessAuthorizedRootResult
        self.exclusionRulesProvider = exclusionRulesProvider
        self.timeEnvironment = resolvedTimeEnvironment
        self.monotonicTimeProvider = monotonicTimeProvider
        self.scheduleAfterDelay = scheduleAfterDelay
        self.powerStateProvider = powerStateProvider
        self.timeScopePublisher = timeScopePublisher
            ?? GitActivityRefreshCoordinator.publishTimeScopeToken
        self.beforeActivityCommit = beforeActivityCommit
        self.activityDidCommit = activityDidCommit
        self.projectDiscoveryCommit = projectDiscoveryCommit
        self.repositoryChangeMonitorFactory = repositoryChangeMonitorFactory
        self.repositoryDiscoveryCacheInvalidator = repositoryDiscoveryCacheInvalidator
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.statusNotificationCenter = statusNotificationCenter
        self.diagnosticRecorder = diagnosticRecorder
        self.wakeRefreshCoalescingInterval = wakeRefreshCoalescingInterval
        self.immediateRefreshCoalescingInterval = immediateRefreshCoalescingInterval
        self.repositoryChangeDebounceInterval = repositoryChangeDebounceInterval
        self.repositoryMonitoringStartDelay = max(0, repositoryMonitoringStartDelay)
        self.foregroundActivationRefreshDelay = max(0, foregroundActivationRefreshDelay)
        self.minimumPowerStateRefreshInterval = max(0, minimumPowerStateRefreshInterval)
        self.clockDiscontinuityTolerance = clockDiscontinuityTolerance
        self.continuityRecordProvider = continuityRecordProvider
        self.activeTimeContext = initialTimeContext
        let initialRefreshStatus = refreshStatusStore.load()
        if initialRefreshStatus?.outcome.countsAsSuccessfulRefresh == true {
            self.lastSuccessfulRefreshAt = initialRefreshStatus?.refreshedAt
        }
        self.lastWidgetContent = PublishedWidgetContent(
            dayIdentifier: initialTimeContext.dayIdentifier,
            snapshot: dailyStatsStore.loadSnapshot(),
            refreshStatus: initialRefreshStatus,
            activitySnapshot: activityStore.loadTodaySnapshot(),
            timeContext: initialTimeContext
        )
    }

    func start(
        isApplicationActive: Bool = true,
        isInterfaceVisible: Bool = true,
        powerState: TinyBuddyPowerState? = nil
    ) {
        guard !isStarted else {
            return
        }

        isStarted = true
        isPeriodicRefreshSuspended = false
        if let context = timeEnvironment.capture() {
            activeTimeContext = context
        }
        renewTimeScopeLease()
        registerWorkspaceNotificationsIfNeeded()
        self.isApplicationActive = isApplicationActive
        self.isInterfaceVisible = isInterfaceVisible
        if let powerState {
            self.powerState = powerState
        }
        lastPowerStateRefreshMonotonicTime = monotonicTimeProvider()
        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
        scheduleDayBoundaryTimer()
        refresh(trigger: .launch, force: true)
    }

    func handleDidBecomeActive() {
        isApplicationActive = true
        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
        if needsWakeRevalidation {
            requestWakeRefresh(trigger: .becameActive)
            return
        }
        if revalidateTimeContextIfNeeded(trigger: .becameActive) {
            return
        }
        scheduleForegroundActivationRefresh()
    }

    func handleDidResignActive() {
        isApplicationActive = false
        foregroundActivationRefreshTimer?.invalidate()
        foregroundActivationRefreshTimer = nil
        dropPendingRefreshRequests(ofKinds: [.wake, .repositoryChange])
        repositoryChangeDebounceTimer?.invalidate()
        repositoryChangeDebounceTimer = nil
        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
    }

    func handleInterfaceVisibilityChanged(isVisible: Bool) {
        guard isInterfaceVisible != isVisible else {
            return
        }

        isInterfaceVisible = isVisible
        if !isVisible {
            foregroundActivationRefreshTimer?.invalidate()
            foregroundActivationRefreshTimer = nil
            dropPendingRefreshRequests(ofKinds: [.repositoryChange])
            repositoryChangeDebounceTimer?.invalidate()
            repositoryChangeDebounceTimer = nil
        }
        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
        if isVisible, isApplicationActive {
            scheduleForegroundActivationRefresh()
        }
    }

    func handlePowerStateChanged(_ state: TinyBuddyPowerState) {
        lastPowerStateRefreshMonotonicTime = monotonicTimeProvider()
        guard adoptPowerState(state) else {
            return
        }
        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
    }

    func handleReopen() {
        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
        if revalidateTimeContextIfNeeded(trigger: .reopen) {
            return
        }
        refresh(trigger: .reopen)
    }

    func handleTimeEnvironmentChanged(_ context: TinyBuddyTimeContext) {
        let monotonicTime = monotonicTimeProvider()
        guard shouldRevalidateTimeContext(context, at: monotonicTime) else {
            return
        }
        invalidateTimeEnvironment(
            adopting: context,
            trigger: .timeEnvironmentChanged,
            monotonicTime: monotonicTime
        )
    }

    func handleWillSleep() {
        needsWakeRevalidation = true
        advanceLifecycleGeneration()
        let hadActiveRefresh = isRefreshing
        invalidateActiveRefreshExecution()
        timer?.invalidate()
        timer = nil
        scheduledRefreshInterval = nil
        dayBoundaryTimer?.invalidate()
        dayBoundaryTimer = nil
        repositoryChangeDebounceTimer?.invalidate()
        repositoryChangeDebounceTimer = nil
        repositoryMonitoringStartTimer?.invalidate()
        repositoryMonitoringStartTimer = nil
        foregroundActivationRefreshTimer?.invalidate()
        foregroundActivationRefreshTimer = nil
        pendingRefreshRequest = nil
        repositoryChangeMonitor?.stop()
        renewTimeScopeLease()
        cancelScript()
        // The cancelled execution's start notification already moved the HUD
        // into a refreshing state, but no result will ever be published for
        // it. Emit a terminal status change (without a new status object) so
        // consumers clear the in-flight marker and fall back to the last
        // trusted status instead of staying stuck on "refreshing" until a
        // post-wake refresh completes.
        if hadActiveRefresh {
            statusNotificationCenter.post(
                name: .gitActivityRefreshStatusDidChange,
                object: nil,
                userInfo: nextLifecycleNotificationUserInfo()
            )
        }
    }

    func handleConfigChanged() {
        isPeriodicRefreshSuspended = false
        repositoryChangeMonitor?.stop()
        updateRepositoryChangeMonitoring()
        // A queued manual/repository-change request was captured against the
        // pre-change configuration. The replacement refresh below already
        // fulfills that intent with current inputs, so the obsolete request
        // must not be re-executed after the replacement completes.
        pendingRefreshRequest = nil
        if isRefreshing {
            invalidateActiveRefreshExecution()
            cancelScript()
        }
        _ = refresh(trigger: .reopen, force: true, bypassFailureBackoff: true)
    }

    func handleConfigStrategyChanged() {
        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
    }

    func handleAuthorizationChanged() {
        isPeriodicRefreshSuspended = false
        repositoryChangeMonitor?.stop()
        updateRepositoryChangeMonitoring()
        scheduleTimerIfNeeded(forceReschedule: true)
        // A queued manual/repository-change request predates the new
        // authorization set. The replacement refresh below scans the updated
        // roots immediately, so the obsolete queued request must not trigger
        // an additional follow-up refresh once the replacement completes.
        pendingRefreshRequest = nil
        if isRefreshing {
            invalidateActiveRefreshExecution()
            cancelScript()
        }
        _ = refresh(trigger: .reopen, force: true, bypassFailureBackoff: true)
    }

    func handleManualRefresh() {
        let monotonicTime = monotonicTimeProvider()
        if isRefreshing {
            enqueuePendingRefresh(
                kind: .manual,
                trigger: .reopen,
                requestedAt: activeTimeContext.now
            )
            return
        }
        if let lastImmediateRefreshMonotonicTime,
           monotonicTime - lastImmediateRefreshMonotonicTime >= 0,
           monotonicTime - lastImmediateRefreshMonotonicTime < immediateRefreshCoalescingInterval {
            return
        }
        lastImmediateRefreshMonotonicTime = monotonicTime
        _ = refresh(trigger: .reopen, force: true, bypassFailureBackoff: true)
    }

    func handleRepositoryContentsChanged(impact: GitRepositoryChangeImpact? = nil) {
        guard currentCadence.allowsRepositoryEventListening else {
            return
        }

        if let impact, impact.requiresRepositoryDiscoveryRescan {
            repositoryDiscoveryRescanPending = true
            repositoryDiscoveryInvalidatedPaths.formUnion(impact.affectedRepositoryPaths)
        }
        unchangedRefreshStreak = 0
        repositoryChangeDebounceTimer?.invalidate()
        let debounceTimer = Timer(timeInterval: repositoryChangeDebounceInterval, repeats: false) {
            [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isStarted else {
                    return
                }
                self.repositoryChangeDebounceTimer = nil
                self.requestRepositoryChangeRefresh()
            }
        }
        repositoryChangeDebounceTimer = debounceTimer
        RunLoop.main.add(debounceTimer, forMode: .common)
    }

    func handleDidWake() {
        requestWakeRefresh(trigger: .didWake)
    }

    func handleScreensDidWake() {
        requestWakeRefresh(trigger: .screensDidWake)
    }

    func handleSessionDidBecomeActive() {
        requestWakeRefresh(trigger: .sessionDidBecomeActive)
    }

    func stop() {
        isStarted = false
        advanceLifecycleGeneration()
        renewTimeScopeLease()
        isApplicationActive = false
        invalidateActiveRefreshExecution()
        timer?.invalidate()
        timer = nil
        scheduledRefreshInterval = nil
        dayBoundaryTimer?.invalidate()
        dayBoundaryTimer = nil
        repositoryChangeDebounceTimer?.invalidate()
        repositoryChangeDebounceTimer = nil
        repositoryMonitoringStartTimer?.invalidate()
        repositoryMonitoringStartTimer = nil
        foregroundActivationRefreshTimer?.invalidate()
        foregroundActivationRefreshTimer = nil
        repositoryChangeMonitor?.stop()
        repositoryChangeMonitor = nil
        workspaceNotificationObservers.forEach(workspaceNotificationCenter.removeObserver)
        workspaceNotificationObservers.removeAll()
        didReloadWidgetDuringCurrentRefresh = false
        pendingRefreshRequest = nil
        needsWakeRevalidation = false
        cancelScript()
    }

    deinit {
        stop()
    }

    var isPeriodicRefreshScheduled: Bool {
        timer != nil
    }

    var currentScheduledRefreshInterval: TimeInterval? {
        scheduledRefreshInterval
    }

    var repositoryChangeMonitorIsRunning: Bool {
        repositoryChangeMonitor?.isRunning == true
    }

    var isRepositoryMonitoringStartScheduled: Bool {
        repositoryMonitoringStartTimer != nil
    }

    var isForegroundActivationRefreshScheduled: Bool {
        foregroundActivationRefreshTimer != nil
    }

    var currentUnchangedRefreshStreak: Int {
        unchangedRefreshStreak
    }

    var workspaceNotificationObserverCount: Int {
        workspaceNotificationObservers.count
    }

    private var currentCadence: GitTodayActivityRefreshCadence {
        GitTodayActivityRefreshPolicy.cadence(
            for: GitTodayActivityRefreshCadenceConditions(
                isApplicationActive: isApplicationActive,
                isInterfaceVisible: isInterfaceVisible,
                isOnBatteryPower: powerState.isOnBatteryPower,
                isLowPowerModeEnabled: powerState.isLowPowerModeEnabled,
                unchangedRefreshStreak: unchangedRefreshStreak
            )
        )
    }

    @discardableResult
    private func announceResidentFreshnessCheckpoint(
        trigger: TinyBuddyResidentDataFreshnessCheckpoint.Trigger,
        timeContext: TinyBuddyTimeContext
    ) -> TinyBuddyResidentDataFreshnessAssessment {
        let persistedStatus = refreshStatusStore.load()
        if persistedStatus?.outcome.countsAsSuccessfulRefresh == true {
            lastSuccessfulRefreshAt = persistedStatus?.refreshedAt
        }
        let committedInputs = residentFreshnessInputProvider()
        let assessment = TinyBuddyResidentDataFreshnessPolicy.evaluate(
            TinyBuddyResidentDataFreshnessInput(
                now: timeContext.now,
                dayIdentifier: timeContext.dayIdentifier,
                lastSuccessfulRefreshAt: lastSuccessfulRefreshAt,
                currentThrottleInterval: scheduledRefreshInterval ?? refreshInterval,
                committedDayIdentifier: committedInputs.committedDayIdentifier,
                committedRevision: committedInputs.committedRevision,
                lastBoundaryCheckAt: committedInputs.lastBoundaryCheckAt
            )
        )
        let checkpoint = TinyBuddyResidentDataFreshnessCheckpoint(
            trigger: trigger,
            dayIdentifier: timeContext.dayIdentifier,
            assessment: assessment
        )
        var userInfo: [AnyHashable: Any] = checkpoint.userInfo
        userInfo.merge(nextLifecycleNotificationUserInfo()) { _, updated in updated }
        statusNotificationCenter.post(
            name: TinyBuddyResidentDataFreshnessCheckpoint.notificationName,
            object: nil,
            userInfo: userInfo
        )
        return assessment
    }

    private func scheduleTimerIfNeeded(forceReschedule: Bool = false) {
        guard isStarted, !isRefreshing, !isPeriodicRefreshSuspended else {
            return
        }

        let interval = currentCadence.nextRefreshInterval
        if !forceReschedule, timer != nil, scheduledRefreshInterval == interval {
            return
        }

        timer?.invalidate()
        let refreshTimer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isStarted else {
                    return
                }
                self.timer = nil
                self.scheduledRefreshInterval = nil
                self.handleTimerFired()
            }
        }
        timer = refreshTimer
        scheduledRefreshInterval = interval
        RunLoop.main.add(refreshTimer, forMode: .common)
    }

    private func scheduleDayBoundaryTimer() {
        dayBoundaryTimer?.invalidate()
        let interval = max(0.1, activeTimeContext.nextDayBoundary.timeIntervalSince(activeTimeContext.now))
        let boundaryTimer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                let context = self.timeEnvironment.capture() ?? self.activeTimeContext
                self.invalidateTimeEnvironment(
                    adopting: context,
                    trigger: .timeEnvironmentChanged,
                    monotonicTime: self.monotonicTimeProvider(),
                    checkpointTrigger: .dayBoundary
                )
            }
        }
        dayBoundaryTimer = boundaryTimer
        RunLoop.main.add(boundaryTimer, forMode: .common)
    }

    private func handleTimerFired() {
        if refreshPowerStateIfNeeded() {
            updateRepositoryChangeMonitoring()
        }
        if revalidateTimeContextIfNeeded(trigger: .timer) {
            return
        }
        if !refresh(trigger: .timer) {
            scheduleTimerIfNeeded(forceReschedule: true)
        }
    }

    private func scheduleForegroundActivationRefresh() {
        foregroundActivationRefreshTimer?.invalidate()
        foregroundActivationRefreshTimer = nil
        guard isApplicationActive, isInterfaceVisible else {
            return
        }

        guard foregroundActivationRefreshDelay > 0 else {
            _ = refresh(trigger: .becameActive)
            return
        }
        guard isStarted else {
            return
        }
        let activationTimer = Timer(
            timeInterval: foregroundActivationRefreshDelay,
            repeats: false
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.foregroundActivationRefreshTimer = nil
                guard self.isStarted,
                      self.isApplicationActive,
                      self.isInterfaceVisible else {
                    return
                }
                if self.revalidateTimeContextIfNeeded(trigger: .becameActive) {
                    return
                }
                _ = self.refresh(trigger: .becameActive)
            }
        }
        foregroundActivationRefreshTimer = activationTimer
        RunLoop.main.add(activationTimer, forMode: .common)
    }

    private func registerWorkspaceNotificationsIfNeeded() {
        guard workspaceNotificationObservers.isEmpty else {
            return
        }

        workspaceNotificationObservers = [
            workspaceNotificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleDidWake()
            },
            workspaceNotificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleScreensDidWake()
            },
            workspaceNotificationCenter.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleSessionDidBecomeActive()
            }
        ]
    }

    private func requestWakeRefresh(trigger: GitTodayActivityRefreshTrigger) {
        let context = timeEnvironment.capture() ?? activeTimeContext
        if !needsWakeRevalidation {
            _ = announceResidentFreshnessCheckpoint(trigger: .wake, timeContext: context)
        }

        if needsWakeRevalidation,
           refreshPowerStateIfNeeded(force: true) {
            scheduleTimerIfNeeded(forceReschedule: true)
            updateRepositoryChangeMonitoring()
        }
        if needsWakeRevalidation {
            needsWakeRevalidation = false
            let monotonicTime = monotonicTimeProvider()
            if shouldRevalidateTimeContext(context, at: monotonicTime) {
                invalidateTimeEnvironment(
                    adopting: context,
                    trigger: trigger,
                    monotonicTime: monotonicTime,
                    checkpointTrigger: .wake
                )
                return
            }
            if isStarted {
                scheduleDayBoundaryTimer()
                scheduleTimerIfNeeded(forceReschedule: true)
                updateRepositoryChangeMonitoring()
            }
            _ = announceResidentFreshnessCheckpoint(trigger: .wake, timeContext: context)
        }

        guard isApplicationActive else {
            return
        }
        if revalidateTimeContextIfNeeded(trigger: trigger) {
            return
        }

        let monotonicTime = monotonicTimeProvider()

        if isRefreshing {
            enqueuePendingRefresh(
                kind: .wake,
                trigger: trigger,
                requestedAt: activeTimeContext.now
            )
            return
        }

        if let lastWakeRefreshMonotonicTime,
           monotonicTime - lastWakeRefreshMonotonicTime >= 0,
           monotonicTime - lastWakeRefreshMonotonicTime < wakeRefreshCoalescingInterval {
            return
        }

        if refresh(trigger: trigger, force: true) {
            lastWakeRefreshMonotonicTime = monotonicTime
        }
    }

    private func finishRefresh(
        _ refreshExecution: RefreshExecution,
        succeeded: Bool
    ) {
        guard activeRefreshExecution == refreshExecution else {
            return
        }
        invalidateActiveRefreshExecution()
        didReloadWidgetDuringCurrentRefresh = false
        if succeeded {
            directoryRecoveryRemainingAttempts = 0
            hasExhaustedDirectoryRecovery = false
            // Any retry already scheduled by a prior failure is now obsolete:
            // it must not consume the reset budget or mark recovery exhausted.
            directoryRecoveryGeneration &+= 1
        }

        if let pendingRequest = pendingRefreshRequest {
            pendingRefreshRequest = nil
            // Wake and repository-change requests are opportunistic and are
            // dropped while the app is inactive. A manual request carries
            // explicit user intent captured during an active refresh, so it
            // must still run after the in-flight refresh completes even if
            // the app moved to the background in the meantime.
            let canRunWhileInactive = pendingRequest.kind == .authorization
                || pendingRequest.kind == .manual
            if isApplicationActive || canRunWhileInactive {
                let monotonicTime = monotonicTimeProvider()
                let shouldDropCoalescedWake = pendingRequest.kind == .wake
                    && succeeded
                    && lastWakeRefreshMonotonicTime.map {
                        monotonicTime - $0 >= 0
                            && monotonicTime - $0 < wakeRefreshCoalescingInterval
                    } == true
                    && activeTimeContext.now.timeIntervalSince(pendingRequest.requestedAt) >= 0

                if !shouldDropCoalescedWake {
                    let bypassFailureBackoff = pendingRequest.kind == .authorization
                        || pendingRequest.kind == .manual
                    if refresh(
                        trigger: pendingRequest.trigger,
                        force: true,
                        bypassFailureBackoff: bypassFailureBackoff
                    ) {
                        if pendingRequest.kind == .wake {
                            lastWakeRefreshMonotonicTime = monotonicTime
                        } else if pendingRequest.kind == .manual
                            || pendingRequest.kind == .repositoryChange {
                            lastImmediateRefreshMonotonicTime = monotonicTime
                        }
                        return
                    }
                }
            }
        }

        scheduleTimerIfNeeded(forceReschedule: true)
        updateRepositoryChangeMonitoring()
    }

    private func enqueuePendingRefresh(
        kind: PendingRefreshKind,
        trigger: GitTodayActivityRefreshTrigger,
        requestedAt: Date
    ) {
        if let current = pendingRefreshRequest {
            if current.kind.rawValue > kind.rawValue {
                return
            }
            if current.kind == kind {
                pendingRefreshRequest = PendingRefreshRequest(
                    kind: kind,
                    trigger: current.trigger,
                    requestedAt: min(current.requestedAt, requestedAt)
                )
                return
            }
        }
        pendingRefreshRequest = PendingRefreshRequest(
            kind: kind,
            trigger: trigger,
            requestedAt: requestedAt
        )
    }

    private func dropPendingRefreshRequests(ofKinds kinds: Set<PendingRefreshKind>) {
        guard let pendingRefreshRequest, kinds.contains(pendingRefreshRequest.kind) else {
            return
        }
        self.pendingRefreshRequest = nil
    }

    private func requestRepositoryChangeRefresh() {
        guard isApplicationActive, isInterfaceVisible,
              currentCadence.allowsRepositoryEventListening else {
            return
        }

        if isRefreshing {
            enqueuePendingRefresh(
                kind: .repositoryChange,
                trigger: .timer,
                requestedAt: activeTimeContext.now
            )
            return
        }

        let monotonicTime = monotonicTimeProvider()
        if let lastImmediateRefreshMonotonicTime,
           monotonicTime - lastImmediateRefreshMonotonicTime >= 0,
           monotonicTime - lastImmediateRefreshMonotonicTime < immediateRefreshCoalescingInterval {
            return
        }
        lastImmediateRefreshMonotonicTime = monotonicTime
        _ = refresh(trigger: .timer, force: true)
    }

    @discardableResult
    private func refresh(
        trigger: GitTodayActivityRefreshTrigger,
        force: Bool = false,
        bypassFailureBackoff: Bool = false
    ) -> Bool {
        let timeContext = timeEnvironment.capture() ?? activeTimeContext
        let monotonicTime = monotonicTimeProvider()

        guard bypassFailureBackoff || shouldRetryAfterFailure(at: monotonicTime) else {
            return false
        }
        guard force || shouldRefresh(at: monotonicTime) else {
            return false
        }
        guard !isRefreshing else {
            return false
        }

        if currentTimeScopeFileURL == nil {
            renewTimeScopeLease()
        }
        guard currentTimeScopeFileURL != nil else {
            lastRefreshAttemptMonotonicTime = monotonicTime
            lastRefreshFailureMonotonicTime = monotonicTime
            let diagnostic = GitActivityRefreshDiagnostic(
                source: .gitActivityRefresh,
                stage: .scriptExecution,
                reason: .scriptExecutionFailed
            )
            recordRefreshStatus(
                refreshedAt: timeContext.now,
                trigger: trigger,
                outcome: .failed,
                diagnostic: diagnostic,
                metrics: GitActivityRefreshMetrics(
                    durationMilliseconds: 0,
                    widgetReloaded: false,
                    reason: diagnostic.stableIdentifier
                )
            )
            return false
        }

        guard let scriptURL = scriptURLProvider() else {
            lastRefreshAttemptMonotonicTime = monotonicTime
            lastRefreshFailureMonotonicTime = monotonicTime
            let diagnostic = GitActivityRefreshDiagnostic(
                source: .gitActivityRefresh,
                stage: .scriptLookup,
                reason: .scriptMissing
            )
            recordRefreshStatus(
                refreshedAt: timeContext.now,
                trigger: trigger,
                outcome: .failed,
                diagnostic: diagnostic,
                metrics: GitActivityRefreshMetrics(
                    durationMilliseconds: 0,
                    widgetReloaded: false,
                    reason: diagnostic.stableIdentifier
                )
            )
            return false
        }

        let accessResult = authorizedRootsProvider()
        let scopedRoots = accessResult.roots
        let authorizedRootURLs = scopedRoots.map(\.url)
        if accessResult.issue == .authorizationInvalid,
           authorizedRootURLs.isEmpty {
            isPeriodicRefreshSuspended = false
            lastRefreshAttemptMonotonicTime = monotonicTime
            lastRefreshFailureMonotonicTime = monotonicTime
            if !hasExhaustedDirectoryRecovery && directoryRecoveryRemainingAttempts == 0 {
                directoryRecoveryRemainingAttempts = 3
            }
            let diagnostic = diagnostic(for: accessResult.issue)
            recordRefreshStatus(
                refreshedAt: timeContext.now,
                trigger: trigger,
                outcome: .failed,
                diagnostic: diagnostic,
                metrics: GitActivityRefreshMetrics(
                    durationMilliseconds: 0,
                    authorizedRootCount: 0,
                    widgetReloaded: false,
                    reason: diagnostic.stableIdentifier
                )
            )
            scopedRoots.forEach { $0.stopAccessing() }
            scheduleRecoveryRetryIfNeeded(at: monotonicTime)
            return false
        }

        guard !authorizedRootURLs.isEmpty else {
            isPeriodicRefreshSuspended = true
            timer?.invalidate()
            timer = nil
            scheduledRefreshInterval = nil
            repositoryMonitoringStartTimer?.invalidate()
            repositoryMonitoringStartTimer = nil
            repositoryChangeMonitor?.stop()
            let diagnostic = diagnostic(for: accessResult.issue)
            recordRefreshStatus(
                refreshedAt: timeContext.now,
                trigger: trigger,
                outcome: .skipped,
                diagnostic: diagnostic,
                metrics: GitActivityRefreshMetrics(
                    durationMilliseconds: 0,
                    authorizedRootCount: 0,
                    widgetReloaded: false,
                    reason: diagnostic.stableIdentifier
                )
            )
            scopedRoots.forEach { $0.stopAccessing() }
            return false
        }

        let invalidatedRootPaths = repositoryDiscoveryInvalidatedPaths.sorted()
        if repositoryDiscoveryRescanPending && invalidatedRootPaths.isEmpty {
            repositoryDiscoveryCacheInvalidator()
        }
        repositoryDiscoveryRescanPending = false
        repositoryDiscoveryInvalidatedPaths.removeAll()

        isPeriodicRefreshSuspended = false
        let refreshExecution = beginRefreshExecution()
        timer?.invalidate()
        timer = nil
        scheduledRefreshInterval = nil
        didReloadWidgetDuringCurrentRefresh = false
        statusNotificationCenter.post(
            name: .gitActivityRefreshDidStart,
            object: nil,
            userInfo: nextLifecycleNotificationUserInfo()
        )
        lastRefreshAttemptMonotonicTime = monotonicTime
        let lifecycleGeneration = refreshExecution.lifecycleGeneration
        let scriptRunner = self.scriptRunner
        let timeScopeLease = GitRefreshTimeScopeLease(
            token: currentTimeScopeToken,
            fileURL: currentTimeScopeFileURL
        )
        let exclusionRules = exclusionRulesProvider()

        refreshQueue.async { [weak self] in
            var didStopAccessingRoots = false
            defer {
                if !didStopAccessingRoots {
                    scopedRoots.forEach { $0.stopAccessing() }
                }
            }

            do {
                let executionIsCurrent = self?.isRefreshExecutionEligibleForCommit(
                    refreshExecution
                ) == true
                guard executionIsCurrent else {
                    return
                }
                let result = try scriptRunner(
                    scriptURL,
                    authorizedRootURLs,
                    exclusionRules,
                    invalidatedRootPaths,
                    timeContext,
                    timeScopeLease
                )
                scopedRoots.forEach { $0.stopAccessing() }
                didStopAccessingRoots = true
                let scriptOutcome = result.metrics?.refreshOutcome
                let commitPreparation: ActivityCommitPreparation?
                if scriptOutcome == .failed || scriptOutcome == .unknown || scriptOutcome == .skipped {
                    commitPreparation = nil
                } else {
                    let lifecycleIsCurrent = DispatchQueue.main.sync { [weak self] in
                        self?.isRefreshExecutionCurrent(refreshExecution) == true
                    }
                    guard lifecycleIsCurrent else {
                        return
                    }
                    let completionContext: TinyBuddyTimeContext? = DispatchQueue.main.sync { [weak self] in
                        guard let self else {
                            return nil
                        }
                        return self.validatedCompletionContext(
                            for: timeContext,
                            startedAtMonotonicTime: monotonicTime,
                            continuityGenerationAtStart: refreshExecution.continuityGenerationAtStart
                        )
                    }
                    guard let completionContext else {
                        DispatchQueue.main.async { [weak self] in
                            self?.handleDetectedTimeDiscontinuity(trigger: trigger)
                        }
                        return
                    }
                    self?.beforeActivityCommit()
                    guard let self,
                          let currentCommitPreparation = self.prepareActivityCommitIfCurrent(
                              refreshExecution: refreshExecution,
                              lifecycleGeneration: lifecycleGeneration,
                              refreshedAt: completionContext.now,
                              expectedDayIdentifier: completionContext.dayIdentifier
                          ) else {
                        return
                    }
                    commitPreparation = currentCommitPreparation
                }
                DispatchQueue.main.async { [weak self] in
                    self?.completeRefresh(
                        result: result,
                        commitPreparation: commitPreparation,
                        accessIssue: accessResult.issue,
                        authorizedRootCount: authorizedRootURLs.count,
                        trigger: trigger,
                        startedWith: timeContext,
                        startedAtMonotonicTime: monotonicTime,
                        lifecycleGeneration: lifecycleGeneration,
                        refreshExecution: refreshExecution
                    )
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.completeFailedRefresh(
                        error: error,
                        authorizedRootCount: authorizedRootURLs.count,
                        trigger: trigger,
                        startedWith: timeContext,
                        startedAtMonotonicTime: monotonicTime,
                        lifecycleGeneration: lifecycleGeneration,
                        refreshExecution: refreshExecution
                    )
                }
            }
        }

        return true
    }

    private func completeRefresh(
        result: GitRefreshScriptResult,
        commitPreparation: ActivityCommitPreparation?,
        accessIssue: GitScanRootAccessIssue?,
        authorizedRootCount: Int,
        trigger: GitTodayActivityRefreshTrigger,
        startedWith timeContext: TinyBuddyTimeContext,
        startedAtMonotonicTime: TimeInterval,
        lifecycleGeneration: Int,
        refreshExecution: RefreshExecution
    ) {
        guard isRefreshExecutionCurrent(refreshExecution),
              refreshExecution.lifecycleGeneration == lifecycleGeneration else {
            return
        }
        guard let completionContext = validatedCompletionContext(
            for: timeContext,
            startedAtMonotonicTime: startedAtMonotonicTime,
            continuityGenerationAtStart: refreshExecution.continuityGenerationAtStart
        ) else {
            handleDetectedTimeDiscontinuity(trigger: trigger)
            return
        }

        let completedAtMonotonicTime = monotonicTimeProvider()
        let scriptOutcome = result.metrics?.refreshOutcome
        if scriptOutcome == .failed || scriptOutcome == .unknown {
            let diagnostic = GitActivityRefreshDiagnostic(
                source: .gitActivityRefresh,
                stage: .scriptExecution,
                reason: .scriptExecutionFailed
            )
            lastRefreshFailureMonotonicTime = completedAtMonotonicTime
            recordRefreshStatus(
                refreshedAt: completionContext.now,
                trigger: trigger,
                outcome: .failed,
                diagnostic: diagnostic,
                metrics: makeMetrics(
                    startedAtMonotonicTime: startedAtMonotonicTime,
                    finishedAtMonotonicTime: completedAtMonotonicTime,
                    authorizedRootCount: authorizedRootCount,
                    scriptMetrics: result.metrics,
                    widgetReloaded: false,
                    diagnostic: diagnostic
                )
            )
            finishRefresh(refreshExecution, succeeded: false)
            return
        }

        let hasPartialRecovery = accessIssue == .authorizationInvalid
            || scriptOutcome == .partial
            || (scriptOutcome == nil && (result.metrics?.invalidRepositoryCount ?? 0) > 0)
        if scriptOutcome == .skipped {
            let diagnostic = hasPartialRecovery
                ? partialRecoveryDiagnostic(
                    hasInvalidAuthorization: accessIssue == .authorizationInvalid
                )
                : nil
            recordRefreshStatus(
                refreshedAt: completionContext.now,
                trigger: trigger,
                outcome: hasPartialRecovery ? .partial : .skipped,
                diagnostic: diagnostic,
                metrics: makeMetrics(
                    startedAtMonotonicTime: startedAtMonotonicTime,
                    finishedAtMonotonicTime: completedAtMonotonicTime,
                    authorizedRootCount: authorizedRootCount,
                    scriptMetrics: result.metrics,
                    widgetReloaded: false,
                    diagnostic: diagnostic
                )
            )
            lastRefreshFailureMonotonicTime = nil
            updateUnchangedRefreshStreak(
                after: refreshChange(
                    for: result.metrics,
                    didChangePublishedWidgetActivity: false
                )
            )
            finishRefresh(refreshExecution, succeeded: true)
            return
        }

        guard let commitPreparation else {
            return
        }
        guard validatedCompletionContext(
            for: timeContext,
            startedAtMonotonicTime: startedAtMonotonicTime,
            continuityGenerationAtStart: refreshExecution.continuityGenerationAtStart
        ) != nil else {
            handleDetectedTimeDiscontinuity(trigger: trigger)
            return
        }

        let didPublishCommittedSnapshot: Bool
        let didChangePublishedWidgetActivity: Bool
        let previousActivity: GitTodayActivitySnapshot?
        let currentActivity: GitTodayActivitySnapshot
        switch commitPreparation {
        case .failed(let diagnostic):
            lastRefreshFailureMonotonicTime = completedAtMonotonicTime
            recordRefreshStatus(
                refreshedAt: completionContext.now,
                trigger: trigger,
                outcome: .failed,
                diagnostic: diagnostic,
                metrics: makeMetrics(
                    startedAtMonotonicTime: startedAtMonotonicTime,
                    finishedAtMonotonicTime: completedAtMonotonicTime,
                    authorizedRootCount: authorizedRootCount,
                    scriptMetrics: result.metrics,
                    widgetReloaded: false,
                    diagnostic: diagnostic
                )
            )
            finishRefresh(refreshExecution, succeeded: false)
            return
        case .prepared(
            let didPublishSnapshot,
            let didChangeWidgetActivity,
            let committedPreviousActivity,
            let committedCurrentActivity
        ):
            didPublishCommittedSnapshot = didPublishSnapshot
            didChangePublishedWidgetActivity = didChangeWidgetActivity
            previousActivity = committedPreviousActivity
            currentActivity = committedCurrentActivity
        }

        if didPublishCommittedSnapshot {
            statusNotificationCenter.post(
                name: .gitActivitySnapshotDidChange,
                object: nil,
                userInfo: nextLifecycleNotificationUserInfo()
            )
        }
        let refreshOutcome: GitActivityRefreshOutcome = hasPartialRecovery ? .partial : .succeeded
        let diagnostic = hasPartialRecovery
            ? partialRecoveryDiagnostic(
                hasInvalidAuthorization: accessIssue == .authorizationInvalid
            )
            : nil
        let baseMetrics = makeMetrics(
            startedAtMonotonicTime: startedAtMonotonicTime,
            finishedAtMonotonicTime: completedAtMonotonicTime,
            authorizedRootCount: authorizedRootCount,
            scriptMetrics: result.metrics,
            widgetReloaded: false,
            diagnostic: diagnostic
        )
        recordRefreshStatus(
            refreshedAt: completionContext.now,
            trigger: trigger,
            outcome: refreshOutcome,
            diagnostic: diagnostic,
            metrics: baseMetrics
        )
        updateUnchangedRefreshStreak(
            after: refreshChange(
                for: result.metrics,
                didChangePublishedWidgetActivity: didChangePublishedWidgetActivity
            )
        )
        lastRefreshFailureMonotonicTime = nil
        projectDiscoveryCommit(!hasPartialRecovery)
        activityDidCommit(previousActivity, currentActivity)
        finishRefresh(refreshExecution, succeeded: true)
    }

    private func completeFailedRefresh(
        error: Error,
        authorizedRootCount: Int,
        trigger: GitTodayActivityRefreshTrigger,
        startedWith timeContext: TinyBuddyTimeContext,
        startedAtMonotonicTime: TimeInterval,
        lifecycleGeneration: Int,
        refreshExecution: RefreshExecution
    ) {
        guard isRefreshExecutionCurrent(refreshExecution),
              refreshExecution.lifecycleGeneration == lifecycleGeneration else {
            return
        }
        guard let completionContext = validatedCompletionContext(
            for: timeContext,
            startedAtMonotonicTime: startedAtMonotonicTime,
            continuityGenerationAtStart: refreshExecution.continuityGenerationAtStart
        ) else {
            handleDetectedTimeDiscontinuity(trigger: trigger)
            return
        }

        let scriptMetrics = (error as? GitRefreshScriptExecutionError)?.metrics
        if let scriptError = error as? GitRefreshScriptExecutionError {
            NSLog(
                "TinyBuddy: git refresh script failure %@",
                Self.scriptFailureSummary(
                    terminationStatus: scriptError.terminationStatus,
                    standardOutput: scriptError.standardOutput,
                    standardError: scriptError.standardError
                )
            )
        }
        let diagnostic = GitActivityRefreshDiagnostic(
            source: .gitActivityRefresh,
            stage: .scriptExecution,
            reason: .scriptExecutionFailed
        )
        let completedAtMonotonicTime = monotonicTimeProvider()
        lastRefreshFailureMonotonicTime = completedAtMonotonicTime
        recordRefreshStatus(
            refreshedAt: completionContext.now,
            trigger: trigger,
            outcome: .failed,
            diagnostic: diagnostic,
            metrics: makeMetrics(
                startedAtMonotonicTime: startedAtMonotonicTime,
                finishedAtMonotonicTime: completedAtMonotonicTime,
                authorizedRootCount: authorizedRootCount,
                scriptMetrics: scriptMetrics,
                widgetReloaded: false,
                diagnostic: diagnostic
            )
        )
        finishRefresh(refreshExecution, succeeded: false)
    }

    private func prepareActivityCommit(
        refreshedAt: Date,
        expectedDayIdentifier: String
    ) -> ActivityCommitPreparation {
        let currentActivityRead = activityStore.loadTodaySnapshotRead()
        let currentSnapshot = currentActivityRead.snapshot
        guard currentSnapshot.focusBlockCount != nil,
              currentSnapshot.commitCount != nil else {
            return .failed(
                GitActivityRefreshDiagnostic(
                    source: .gitActivityRefresh,
                    stage: .activitySnapshotLoad,
                    reason: .refreshedActivityUnavailable
                )
            )
        }

        let fallbackSnapshot = dailyStatsStore.loadSnapshot()
        // The expected day is captured on the main thread by the caller and
        // passed down: `prepareActivityCommit` runs on the refresh queue while
        // `activeTimeContext` may be replaced on the main thread, so reading it
        // here would be an unsynchronized cross-thread access.
        guard fallbackSnapshot.stats.dayIdentifier == expectedDayIdentifier else {
            return .failed(
                GitActivityRefreshDiagnostic(
                    source: .gitActivityRefresh,
                    stage: .activitySnapshotLoad,
                    reason: .refreshedActivityUnavailable
                )
            )
        }
        let previouslyCommittedRead = combinedSnapshotStore.readValidated(
            expectedDayIdentifier: expectedDayIdentifier
        )
        previouslyCommittedRead.observation.map(sharedSnapshotDiagnosticRecorder.record)
        if let observation = previouslyCommittedRead.observation,
           observation.reason == .versionIncompatible
            || observation.reason == .appGroupUnavailable
            || observation.reason == .sandboxReadDenied {
            return .failed(combinedSnapshotCommitDiagnostic())
        }

        let recoverableReadFault: TinyBuddySharedSnapshotObservation?
        if let observation = previouslyCommittedRead.observation,
           previouslyCommittedRead.snapshot == nil,
           observation.reason == .snapshotCorrupt || observation.reason == .staleData {
            recoverableReadFault = observation
        } else {
            recoverableReadFault = nil
        }
        let previouslyCommittedSnapshot = previouslyCommittedRead.snapshot
        let previouslyPublishedActivity = previouslyCommittedSnapshot?.activitySnapshot
        let combinedUpdate = combinedSnapshotStore.updateActivitySlice(
            currentSnapshot,
            activityRevision: currentActivityRead.trustedRevision,
            fallbackSnapshot: fallbackSnapshot
        )
        let didReachCommittedCheckpoint: Bool
        switch combinedUpdate.outcome {
        case .saved:
            didReachCommittedCheckpoint = combinedUpdate.didPersist
        case .alreadyCurrent:
            didReachCommittedCheckpoint = true
        case .rejectedStaleActivity,
             .rejectedInvalidActivityRevision,
             .versionIncompatible,
             .revisionExhausted,
             .persistenceFailed:
            didReachCommittedCheckpoint = false
        }
        guard didReachCommittedCheckpoint else {
            combinedUpdate.observation.map(sharedSnapshotDiagnosticRecorder.record)
            return .failed(combinedSnapshotCommitDiagnostic())
        }

        let committedReadAfterUpdate = combinedSnapshotStore.readValidated(
            expectedDayIdentifier: expectedDayIdentifier
        )
        committedReadAfterUpdate.observation.map(sharedSnapshotDiagnosticRecorder.record)
        guard let committedSnapshotAfterUpdate = committedReadAfterUpdate.snapshot else {
            if committedReadAfterUpdate.observation == nil {
                sharedSnapshotDiagnosticRecorder.record(
                    phase: .snapshotWrite,
                    reason: .persistenceFailed,
                    recovery: .stopped
                )
            }
            return .failed(combinedSnapshotCommitDiagnostic())
        }
        if let recoverableReadFault {
            sharedSnapshotDiagnosticRecorder.record(
                phase: .snapshotRead,
                reason: recoverableReadFault.reason,
                recovery: combinedUpdate.didPersist ? .rebuilt : .rereadSucceeded,
                attemptCount: recoverableReadFault.attemptCount + 1
            )
        }

        let didPublishCommittedSnapshot = previouslyCommittedSnapshot != committedSnapshotAfterUpdate
        if didPublishCommittedSnapshot {
            mirrorActivitySnapshotToStandardDefaults(currentSnapshot, refreshedAt: refreshedAt)
        }
        return .prepared(
            didPublishSnapshot: didPublishCommittedSnapshot,
            didChangeWidgetActivity: RefreshActivityContent(previouslyPublishedActivity)
                != RefreshActivityContent(committedSnapshotAfterUpdate.activitySnapshot),
            previousActivity: previouslyPublishedActivity,
            currentActivity: committedSnapshotAfterUpdate.activitySnapshot
        )
    }

    /// Serializes the final semantic commit with lifecycle and execution
    /// invalidation. A time/configuration change that wins this lock advances
    /// or replaces the active execution before an old refresh can write; a
    /// commit that wins completes atomically before invalidation is published,
    /// after which its completion notification is discarded.
    private func prepareActivityCommitIfCurrent(
        refreshExecution: RefreshExecution,
        lifecycleGeneration: Int,
        refreshedAt: Date,
        expectedDayIdentifier: String
    ) -> ActivityCommitPreparation? {
        activityCommitLock.lock()
        defer { activityCommitLock.unlock() }

        guard activityCommitGeneration == lifecycleGeneration,
              activityCommitRefreshIdentifier == refreshExecution.identifier else {
            return nil
        }
        return prepareActivityCommit(
            refreshedAt: refreshedAt,
            expectedDayIdentifier: expectedDayIdentifier
        )
    }

    private func beginRefreshExecution() -> RefreshExecution {
        nextRefreshExecutionIdentifier &+= 1
        if nextRefreshExecutionIdentifier == 0 {
            nextRefreshExecutionIdentifier = 1
        }
        let refreshExecution = RefreshExecution(
            identifier: nextRefreshExecutionIdentifier,
            lifecycleGeneration: lifecycleGeneration,
            continuityGenerationAtStart: continuityRecordProvider().calibrationGeneration
        )
        activeRefreshExecution = refreshExecution
        activityCommitLock.lock()
        activityCommitGeneration = refreshExecution.lifecycleGeneration
        activityCommitRefreshIdentifier = refreshExecution.identifier
        activityCommitLock.unlock()
        return refreshExecution
    }

    private func invalidateActiveRefreshExecution() {
        let invalidatedIdentifier = activeRefreshExecution?.identifier
        activeRefreshExecution = nil
        activityCommitLock.lock()
        if activityCommitRefreshIdentifier == invalidatedIdentifier {
            activityCommitRefreshIdentifier = nil
        }
        activityCommitLock.unlock()
    }

    private func isRefreshExecutionCurrent(_ refreshExecution: RefreshExecution) -> Bool {
        activeRefreshExecution == refreshExecution
            && lifecycleGeneration == refreshExecution.lifecycleGeneration
    }

    private func isRefreshExecutionEligibleForCommit(
        _ refreshExecution: RefreshExecution
    ) -> Bool {
        activityCommitLock.lock()
        defer { activityCommitLock.unlock() }
        return activityCommitGeneration == refreshExecution.lifecycleGeneration
            && activityCommitRefreshIdentifier == refreshExecution.identifier
    }

    private func advanceLifecycleGeneration() {
        activityCommitLock.lock()
        lifecycleGeneration &+= 1
        activityCommitGeneration = lifecycleGeneration
        activityCommitLock.unlock()
    }

    private func combinedSnapshotCommitDiagnostic() -> GitActivityRefreshDiagnostic {
        GitActivityRefreshDiagnostic(
            source: .gitActivityRefresh,
            stage: .combinedSnapshotCommit,
            reason: .combinedSnapshotCommitFailed
        )
    }

    private func shouldRefresh(at monotonicTime: TimeInterval) -> Bool {
        guard let lastRefreshAttemptMonotonicTime else {
            return true
        }

        let elapsed = monotonicTime - lastRefreshAttemptMonotonicTime
        return elapsed < 0 || elapsed >= minimumRefreshSpacing
    }

    private func shouldRetryAfterFailure(at monotonicTime: TimeInterval) -> Bool {
        guard let lastRefreshFailureMonotonicTime else {
            return true
        }

        if !hasExhaustedDirectoryRecovery, directoryRecoveryRemainingAttempts > 0 {
            let elapsed = monotonicTime - lastRefreshFailureMonotonicTime
            return elapsed < 0 || elapsed >= minimumRefreshSpacing
        }

        let elapsed = monotonicTime - lastRefreshFailureMonotonicTime
        let retryInterval = max(refreshInterval, currentCadence.nextRefreshInterval)
        return elapsed < 0 || elapsed >= retryInterval
    }

    private func scheduleRecoveryRetryIfNeeded(at monotonicTime: TimeInterval) {
        guard directoryRecoveryRemainingAttempts > 0 else {
            hasExhaustedDirectoryRecovery = true
            return
        }
        directoryRecoveryRemainingAttempts -= 1
        let scheduledRemaining = directoryRecoveryRemainingAttempts
        let recoveryGeneration = directoryRecoveryGeneration
        scheduleAfterDelay(minimumRefreshSpacing) { [weak self] in
            guard let self else {
                return
            }
            // A successful refresh cancelled this retry: do not consume the
            // reset budget, reschedule, or mark recovery exhausted.
            guard self.directoryRecoveryGeneration == recoveryGeneration else {
                return
            }
            let currentMonotonicTime = self.monotonicTimeProvider()
            guard !self.isRefreshing,
                  self.shouldRetryAfterFailure(at: currentMonotonicTime) else {
                guard scheduledRemaining > 0 else {
                    self.hasExhaustedDirectoryRecovery = true
                    return
                }
                self.scheduleRecoveryRetryIfNeeded(at: currentMonotonicTime)
                return
            }
            self.refresh(trigger: .timer, force: true, bypassFailureBackoff: true)
        }
    }

    private func refreshChange(
        for metrics: GitRefreshScriptMetrics?,
        didChangePublishedWidgetActivity: Bool
    ) -> GitTodayActivityRefreshChange {
        if didChangePublishedWidgetActivity || metrics?.sharedDataWritten == true {
            return .changed
        }
        if metrics?.sharedDataWritten == false {
            return .unchanged
        }
        if metrics?.recomputedRepositoryCount == 0,
           metrics?.repositoryCount != nil {
            return .unchanged
        }
        return .unknown
    }

    private func updateUnchangedRefreshStreak(
        after result: GitTodayActivityRefreshChange
    ) {
        unchangedRefreshStreak = GitTodayActivityRefreshPolicy.updatedUnchangedRefreshStreak(
            currentStreak: unchangedRefreshStreak,
            result: result
        )
    }

    @discardableResult
    private func refreshPowerStateIfNeeded(force: Bool = false) -> Bool {
        let monotonicTime = monotonicTimeProvider()
        if !force,
           let lastPowerStateRefreshMonotonicTime,
           monotonicTime - lastPowerStateRefreshMonotonicTime >= 0,
           monotonicTime - lastPowerStateRefreshMonotonicTime
            < minimumPowerStateRefreshInterval {
            return false
        }

        lastPowerStateRefreshMonotonicTime = monotonicTime
        return adoptPowerState(powerStateProvider())
    }

    @discardableResult
    private func adoptPowerState(_ state: TinyBuddyPowerState) -> Bool {
        guard powerState != state else {
            return false
        }

        powerState = state
        if state.isOnBatteryPower || state.isLowPowerModeEnabled {
            dropPendingRefreshRequests(ofKinds: [.repositoryChange])
            repositoryChangeDebounceTimer?.invalidate()
            repositoryChangeDebounceTimer = nil
        }
        Self.schedulingLogger.info(
            "power state battery=\(state.isOnBatteryPower, privacy: .public) lowPower=\(state.isLowPowerModeEnabled, privacy: .public)"
        )
        return true
    }

    private func updateRepositoryChangeMonitoring() {
        guard shouldRunRepositoryChangeMonitor,
              repositoryChangeMonitorFactory != nil else {
            repositoryMonitoringStartTimer?.invalidate()
            repositoryMonitoringStartTimer = nil
            repositoryChangeMonitor?.stop()
            return
        }

        if repositoryChangeMonitor?.isRunning == true {
            repositoryMonitoringStartTimer?.invalidate()
            repositoryMonitoringStartTimer = nil
            return
        }
        guard repositoryMonitoringStartTimer == nil else {
            return
        }
        guard repositoryMonitoringStartDelay > 0 else {
            startRepositoryChangeMonitoringIfEligible()
            return
        }

        let startTimer = Timer(
            timeInterval: repositoryMonitoringStartDelay,
            repeats: false
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.repositoryMonitoringStartTimer = nil
                self.startRepositoryChangeMonitoringIfEligible()
            }
        }
        repositoryMonitoringStartTimer = startTimer
        RunLoop.main.add(startTimer, forMode: .common)
    }

    private var shouldRunRepositoryChangeMonitor: Bool {
        isStarted
            && !isPeriodicRefreshSuspended
            && currentCadence.allowsRepositoryEventListening
    }

    private func startRepositoryChangeMonitoringIfEligible() {
        guard shouldRunRepositoryChangeMonitor,
              let repositoryChangeMonitorFactory else {
            return
        }
        if repositoryChangeMonitor == nil {
            repositoryChangeMonitor = repositoryChangeMonitorFactory { [weak self] impact in
                DispatchQueue.main.async { [weak self] in
                    self?.handleRepositoryContentsChanged(impact: impact)
                }
            }
        }
        _ = repositoryChangeMonitor?.start()
    }

    private func revalidateTimeContextIfNeeded(
        trigger: GitTodayActivityRefreshTrigger
    ) -> Bool {
        let context = timeEnvironment.capture() ?? activeTimeContext
        let monotonicTime = monotonicTimeProvider()
        guard shouldRevalidateTimeContext(context, at: monotonicTime) else {
            activeTimeContext = context
            return false
        }
        invalidateTimeEnvironment(
            adopting: context,
            trigger: trigger,
            monotonicTime: monotonicTime
        )
        return true
    }

    private func shouldRevalidateTimeContext(
        _ context: TinyBuddyTimeContext,
        at monotonicTime: TimeInterval
    ) -> Bool {
        // The calibrator's persistence record is the single source of truth for
        // past observations.  If the continuity record is populated (non-empty
        // day), use it for comparisons.  Otherwise fall back to the in-memory
        // `activeTimeContext` to support early-lifecycle and test paths where
        // no calibrator has run yet.
        let continuity = continuityRecordProvider()
        let scopeIdentifier = context.signature.portableScopeIdentifier

        if !continuity.lastObservedDayIdentifier.isEmpty {
            if context.dayIdentifier != continuity.lastObservedDayIdentifier
                || scopeIdentifier != continuity.lastScopeIdentifier {
                return true
            }

            // Clock-jump detection using the calibrator's persisted monotonic
            // reference.  If wall-clock and monotonic elapsed times diverged
            // beyond the tolerance, something changed.
            guard continuity.lastMonotonicTime > 0,
                  continuity.lastCalibrationDate.timeIntervalSince1970 > 0 else {
                return false
            }
            let monotonicElapsed = max(0, monotonicTime - continuity.lastMonotonicTime)
            let wallElapsed = context.now.timeIntervalSince(continuity.lastCalibrationDate)
            let withinWindow = wallElapsed > 0
                && wallElapsed < 86_400
                && monotonicElapsed >= 0
                && monotonicElapsed < 86_400
            guard withinWindow else {
                return false
            }
            let drift = abs(wallElapsed - monotonicElapsed)
            return drift > clockDiscontinuityTolerance
        }

        // Calibrator has never run; fall back to own cached context.
        if context.dayIdentifier != activeTimeContext.dayIdentifier
            || context.signature != activeTimeContext.signature {
            return true
        }
        return false
    }

    private func invalidateTimeEnvironment(
        adopting context: TinyBuddyTimeContext,
        trigger: GitTodayActivityRefreshTrigger,
        monotonicTime: TimeInterval,
        checkpointTrigger: TinyBuddyResidentDataFreshnessCheckpoint.Trigger? = nil
    ) {
        advanceLifecycleGeneration()
        activeTimeContext = context
        invalidateActiveRefreshExecution()
        pendingRefreshRequest = nil
        didReloadWidgetDuringCurrentRefresh = false
        unchangedRefreshStreak = 0
        isPeriodicRefreshSuspended = false
        repositoryChangeDebounceTimer?.invalidate()
        repositoryChangeDebounceTimer = nil
        foregroundActivationRefreshTimer?.invalidate()
        foregroundActivationRefreshTimer = nil
        renewTimeScopeLease()
        cancelScript()
        if isStarted {
            scheduleTimerIfNeeded(forceReschedule: true)
            scheduleDayBoundaryTimer()
            updateRepositoryChangeMonitoring()
        }
        _ = announceResidentFreshnessCheckpoint(
            trigger: checkpointTrigger ?? .timeEnvironmentChanged,
            timeContext: context
        )
        statusNotificationCenter.post(
            name: .tinyBuddyTimeEnvironmentDidChange,
            object: context,
            userInfo: nextLifecycleNotificationUserInfo()
        )
        if !refresh(
            trigger: trigger,
            force: true,
            bypassFailureBackoff: true
        ) {
            scheduleTimerIfNeeded(forceReschedule: true)
        }
    }

    private func validatedCompletionContext(
        for startedContext: TinyBuddyTimeContext,
        startedAtMonotonicTime: TimeInterval,
        continuityGenerationAtStart: Int64
    ) -> TinyBuddyTimeContext? {
        let completionContext = timeEnvironment.capture() ?? activeTimeContext
        guard completionContext.dayIdentifier == startedContext.dayIdentifier,
              completionContext.signature == startedContext.signature else {
            return nil
        }

        // Also verify against the calibrator's continuity record.  If the
        // calibration generation advanced during script execution, the
        // calibrator detected a time change that invalidates this completion.
        let continuity = continuityRecordProvider()
        if continuity.calibrationGeneration != continuityGenerationAtStart {
            return nil
        }

        let elapsed = max(0, monotonicTimeProvider() - startedAtMonotonicTime)
        let expectedNow = startedContext.now.addingTimeInterval(elapsed)
        guard abs(completionContext.now.timeIntervalSince(expectedNow))
            <= clockDiscontinuityTolerance else {
            return nil
        }
        return completionContext
    }

    private func handleDetectedTimeDiscontinuity(
        trigger: GitTodayActivityRefreshTrigger
    ) {
        let context = timeEnvironment.capture() ?? activeTimeContext
        invalidateTimeEnvironment(
            adopting: context,
            trigger: trigger == .timer ? .timer : .timeEnvironmentChanged,
            monotonicTime: monotonicTimeProvider()
        )
    }

    private func renewTimeScopeLease() {
        currentTimeScopeToken = UUID().uuidString
        TinyBuddyTimeScopeState.shared.replaceProcessToken(currentTimeScopeToken)
        currentTimeScopeFileURL = timeScopePublisher(currentTimeScopeToken)
    }

    private func nextLifecycleNotificationUserInfo() -> [AnyHashable: Any] {
        if lifecycleNotificationSequence == Int.max {
            advanceLifecycleGeneration()
            lifecycleNotificationSequence = 0
        }
        lifecycleNotificationSequence += 1
        return [
            TinyBuddyLifecycleNotification.generationKey: lifecycleGeneration,
            TinyBuddyLifecycleNotification.sequenceKey: lifecycleNotificationSequence
        ]
    }

    private func recordRefreshStatus(
        refreshedAt: Date,
        trigger: GitTodayActivityRefreshTrigger,
        outcome: GitActivityRefreshOutcome,
        diagnostic: GitActivityRefreshDiagnostic?,
        metrics: GitActivityRefreshMetrics? = nil
    ) {
        if let diagnostic {
            diagnosticRecorder(diagnostic, trigger)
            recordSharedSnapshotObservation(for: diagnostic)
        }
        let preliminaryStatus = GitActivityRefreshStatus(
            refreshedAt: refreshedAt,
            trigger: trigger,
            outcome: outcome,
            diagnostic: diagnostic,
            metrics: metrics
        )
        // Persist the new state before asking WidgetKit to read it. This keeps
        // Timeline reloads from racing against the previous refresh status.
        refreshStatusStore.save(preliminaryStatus)
        if outcome.countsAsSuccessfulRefresh {
            lastSuccessfulRefreshAt = refreshedAt
        }

        let activitySnapshot = activityStore.loadTodaySnapshot()
        let nextWidgetContent = PublishedWidgetContent(
            dayIdentifier: activeTimeContext.dayIdentifier,
            snapshot: dailyStatsStore.loadSnapshot(),
            refreshStatus: preliminaryStatus,
            activitySnapshot: activitySnapshot,
            timeContext: activeTimeContext
        )
        let didChangeWidgetContent = nextWidgetContent != lastWidgetContent
        var didReloadForStateChange = false
        if didChangeWidgetContent {
            didReloadForStateChange = reloadWidgetForStateChange()
            if didReloadForStateChange {
                didReloadWidgetDuringCurrentRefresh = true
            }
        }
        lastWidgetContent = nextWidgetContent

        let finalMetrics = metrics.map {
            metricsByRecordingWidgetState(
                $0,
                contentChanged: didChangeWidgetContent,
                didReload: didReloadForStateChange
            )
        }
        let status = GitActivityRefreshStatus(
            refreshedAt: refreshedAt,
            trigger: trigger,
            outcome: outcome,
            diagnostic: diagnostic,
            metrics: finalMetrics
        )
        if status != preliminaryStatus {
            refreshStatusStore.save(status)
        }
        statusNotificationCenter.post(
            name: .gitActivityRefreshStatusDidChange,
            object: status,
            userInfo: nextLifecycleNotificationUserInfo()
        )
    }

    @discardableResult
    private func reloadWidgetForStateChange() -> Bool {
        do {
            try widgetReloader()
            return true
        } catch {
            sharedSnapshotDiagnosticRecorder.record(
                phase: .timelineReload,
                reason: .timelineReloadFailed,
                recovery: .stopped
            )
            return false
        }
    }

    private func metricsByRecordingWidgetState(
        _ metrics: GitActivityRefreshMetrics,
        contentChanged: Bool,
        didReload: Bool
    ) -> GitActivityRefreshMetrics {
        GitActivityRefreshMetrics(
            durationMilliseconds: metrics.durationMilliseconds,
            authorizedRootCount: metrics.authorizedRootCount,
            repositoryCount: metrics.repositoryCount,
            cacheHitCount: metrics.cacheHitCount,
            reflogUnchangedSkipCount: metrics.reflogUnchangedSkipCount,
            recomputedRepositoryCount: metrics.recomputedRepositoryCount,
            invalidRepositoryCount: metrics.invalidRepositoryCount,
            sharedDataWritten: metrics.sharedDataWritten,
            widgetContentChanged: contentChanged,
            widgetReloaded: didReload || metrics.widgetReloaded == true,
            reason: metrics.reason
        )
    }

    private func recordSharedSnapshotObservation(
        for diagnostic: GitActivityRefreshDiagnostic
    ) {
        switch diagnostic.reason {
        case .authorizationRequired, .authorizationInvalid:
            sharedSnapshotDiagnosticRecorder.record(
                phase: .gitScan,
                reason: .gitScanSkipped,
                recovery: .stopped
            )
        case .partialAuthorizationRecovery, .partialRecovery:
            sharedSnapshotDiagnosticRecorder.record(
                phase: .gitScan,
                reason: .gitScanPartial,
                recovery: .none
            )
        case .scriptMissing, .scriptExecutionFailed, .refreshedActivityUnavailable:
            sharedSnapshotDiagnosticRecorder.record(
                phase: .gitScan,
                reason: .gitScanFailed,
                recovery: .stopped
            )
        case .combinedSnapshotCommitFailed:
            // The underlying read/update path records the precise snapshot
            // observation before this user-facing status is emitted. Do not
            // overwrite an access, version, stale, or write diagnostic here.
            break
        }
    }

    private func makeMetrics(
        startedAtMonotonicTime: TimeInterval,
        finishedAtMonotonicTime: TimeInterval,
        authorizedRootCount: Int,
        scriptMetrics: GitRefreshScriptMetrics?,
        widgetReloaded: Bool,
        diagnostic: GitActivityRefreshDiagnostic?
    ) -> GitActivityRefreshMetrics {
        let duration = max(0, finishedAtMonotonicTime - startedAtMonotonicTime)
        let durationMilliseconds = Int(min(duration * 1_000, Double(Int.max)))
        return GitActivityRefreshMetrics(
            durationMilliseconds: durationMilliseconds,
            authorizedRootCount: authorizedRootCount,
            repositoryCount: scriptMetrics?.repositoryCount,
            cacheHitCount: scriptMetrics?.cacheHitCount,
            reflogUnchangedSkipCount: scriptMetrics?.reflogUnchangedSkipCount,
            recomputedRepositoryCount: scriptMetrics?.recomputedRepositoryCount,
            invalidRepositoryCount: scriptMetrics?.invalidRepositoryCount,
            sharedDataWritten: scriptMetrics?.sharedDataWritten,
            widgetReloaded: widgetReloaded,
            reason: diagnostic?.stableIdentifier
        )
    }

    private func diagnostic(for issue: GitScanRootAccessIssue?) -> GitActivityRefreshDiagnostic {
        switch issue {
        case .authorizationInvalid:
            return GitActivityRefreshDiagnostic(
                source: .gitActivityRefresh,
                stage: .authorizationResolution,
                reason: .authorizationInvalid
            )
        case .authorizationRequired, .none:
            return GitActivityRefreshDiagnostic(
                source: .gitActivityRefresh,
                stage: .authorizationResolution,
                reason: .authorizationRequired
            )
        }
    }

    private func partialRecoveryDiagnostic(
        hasInvalidAuthorization: Bool
    ) -> GitActivityRefreshDiagnostic {
        GitActivityRefreshDiagnostic(
            source: .gitActivityRefresh,
            stage: hasInvalidAuthorization ? .authorizationResolution : .scriptExecution,
            reason: hasInvalidAuthorization ? .partialAuthorizationRecovery : .partialRecovery
        )
    }

    private func mirrorActivitySnapshotToStandardDefaults(
        _ snapshot: GitTodayActivitySnapshot,
        refreshedAt: Date
    ) {
        let defaults = UserDefaults.standard
        guard let dayIdentifier = activeTimeContext.dayIdentifier(for: refreshedAt),
              dayIdentifier == activeTimeContext.dayIdentifier else {
            return
        }

        defaults.set(dayIdentifier, forKey: GitTodayFocusBlockCountStore.Key.dayIdentifier)
        defaults.set(snapshot.focusBlockCount ?? 0, forKey: GitTodayFocusBlockCountStore.Key.count)
        defaults.set(dayIdentifier, forKey: GitTodayCommitCountStore.Key.dayIdentifier)
        defaults.set(snapshot.commitCount ?? 0, forKey: GitTodayCommitCountStore.Key.count)
        defaults.set(dayIdentifier, forKey: GitTodayRecentProjectStore.Key.dayIdentifier)

        if let recentProjectName = snapshot.recentProjectName?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !recentProjectName.isEmpty {
            defaults.set(recentProjectName, forKey: GitTodayRecentProjectStore.Key.projectName)
        } else {
            defaults.removeObject(forKey: GitTodayRecentProjectStore.Key.projectName)
        }

        defaults.synchronize()
    }

    private static func locateRefreshScript() -> URL? {
        if let bundledURL = Bundle.main.url(forResource: "update_git_completion_count", withExtension: "sh") {
            return bundledURL
        }

        guard let resourceURL = Bundle.main.resourceURL else {
            return nil
        }

        let fallbackURL = resourceURL.appendingPathComponent("update_git_completion_count.sh")
        guard FileManager.default.fileExists(atPath: fallbackURL.path) else {
            return nil
        }

        return fallbackURL
    }

    private static let fallbackTimeContext: TinyBuddyTimeContext = {
        var calendar = Calendar(identifier: .gregorian)
        let timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.timeZone = timeZone
        return TinyBuddyTimeContext(
            now: Date(timeIntervalSince1970: 0),
            timeZone: timeZone,
            locale: Locale(identifier: "en_US_POSIX"),
            sourceCalendar: calendar
        )!
    }()

    private static func publishTimeScopeToken(_ token: String) -> URL? {
        guard let fileURL = TinyBuddySharedData.timeScopeTokenURL() else {
            return nil
        }
        let directoryURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            let tombstone = "invalid-\(token)\n"
            do {
                try Data(tombstone.utf8).write(to: fileURL, options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: fileURL)
            }
            try Data("\(token)\n".utf8).write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
    }

    static func invalidateRepositoryDiscoveryCache() {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: TinyBuddySharedData.appGroupIdentifier
        ) else {
            return
        }
        let cacheDirectory = containerURL
            .appendingPathComponent("Library/Preferences", isDirectory: true)
            .appendingPathComponent(".tinybuddy-git-repository-cache", isDirectory: true)
        invalidateRepositoryDiscoveryCache(at: cacheDirectory)
    }

    static func invalidateRepositoryDiscoveryCache(
        at cacheDirectory: URL,
        fileManager: FileManager = .default
    ) {
        for fileName in [
            "repositories.txt",
            "authorized-roots.txt",
            "authorized-roots.signature",
            "excluded-paths.txt"
        ] {
            try? fileManager.removeItem(at: cacheDirectory.appendingPathComponent(fileName))
        }
    }

    private static func runScript(
        at scriptURL: URL,
        scanningRoots rootURLs: [URL],
        excluding exclusionRules: [String],
        invalidatingDiscoveryUnder invalidatedRootPaths: [String],
        timeContext: TinyBuddyTimeContext,
        timeScopeLease: GitRefreshTimeScopeLease,
        executionController: GitRefreshScriptExecutionController
    ) throws -> GitRefreshScriptResult {
        let process = Process()
        executionController.register(process)
        defer { executionController.clear(process) }
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = scriptProcessArguments()
        process.currentDirectoryURL = scriptURL.deletingLastPathComponent()

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"
        environment["LC_ALL"] = "C"
        environment["TZ"] = timeContext.timeZone.identifier
        environment["TINYBUDDY_TODAY"] = timeContext.dayIdentifier
        environment["TINYBUDDY_REFRESH_EPOCH"] = String(timeContext.epochSeconds)
        environment["TINYBUDDY_TIME_SCOPE_IDENTIFIER"] = timeContext.signature.portableScopeIdentifier
        if let timeScopeFileURL = timeScopeLease.fileURL {
            environment["TINYBUDDY_TIME_SCOPE_FILE"] = timeScopeFileURL.path
            environment["TINYBUDDY_TIME_SCOPE_TOKEN"] = timeScopeLease.token
        }
        let temporaryDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TinyBuddyGitRefresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryDirectoryURL,
            withIntermediateDirectories: false
        )
        defer {
            try? FileManager.default.removeItem(at: temporaryDirectoryURL)
        }
        environment["TMPDIR"] = Self.scriptTemporaryDirectoryEnvironment(temporaryDirectoryURL)
        let userHomePath = resolvedUserHomeDirectoryPath()
        environment["TINYBUDDY_USER_HOME"] = userHomePath
        environment["TINYBUDDY_GIT_SCAN_ROOTS"] = rootURLs
            .map(\.standardizedFileURL.path)
            .joined(separator: "\n")
        environment["TINYBUDDY_GIT_EXCLUDED_PATHS"] = exclusionRules.joined(separator: "\n")
        environment["TINYBUDDY_GIT_INVALIDATED_ROOTS"] = invalidatedRootPaths.joined(separator: "\n")
        if let appGroupContainerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: TinyBuddySharedData.appGroupIdentifier
        ) {
            let preferencesDirectoryURL = appGroupContainerURL
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Preferences", isDirectory: true)
            let preferencesPlistURL = preferencesDirectoryURL
                .appendingPathComponent("\(TinyBuddySharedData.appGroupIdentifier).plist")
            environment["TINYBUDDY_APP_GROUP_CONTAINER"] = appGroupContainerURL.path
            environment["TINYBUDDY_APP_GROUP_PREFERENCES_DIR"] = preferencesDirectoryURL.path
            environment["TINYBUDDY_APP_GROUP_PREFERENCES_PLIST"] = preferencesPlistURL.path
        }
        process.environment = environment

        let standardOutputURL = temporaryDirectoryURL.appendingPathComponent("stdout")
        let standardErrorURL = temporaryDirectoryURL.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: standardOutputURL.path, contents: nil)
        FileManager.default.createFile(atPath: standardErrorURL.path, contents: nil)
        let standardOutputHandle = try FileHandle(forWritingTo: standardOutputURL)
        let standardErrorHandle = try FileHandle(forWritingTo: standardErrorURL)
        defer {
            try? standardOutputHandle.close()
            try? standardErrorHandle.close()
        }
        process.standardOutput = standardOutputHandle
        process.standardError = standardErrorHandle
        let standardInputPipe = Pipe()
        process.standardInput = standardInputPipe
        let processExited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            processExited.signal()
        }

        guard executionController.shouldStart(process) else {
            throw CancellationError()
        }
        try process.run()
        do {
            try Self.writeRefreshScriptData(
                Data(contentsOf: scriptURL),
                to: standardInputPipe.fileHandleForWriting
            )
        } catch {
            // The script exited (or never read) before consuming its stdin:
            // a closed pipe is a reported script-execution failure for this
            // refresh, never a fatal SIGPIPE for the app process.
            try? standardInputPipe.fileHandleForWriting.close()
            process.terminate()
            if processExited.wait(timeout: .now() + 2) == .timedOut {
                Darwin.kill(process.processIdentifier, SIGKILL)
                processExited.wait()
            }
            throw error
        }
        try standardInputPipe.fileHandleForWriting.close()
        let didTimeOut = processExited.wait(timeout: .now() + 120) == .timedOut
        if didTimeOut {
            process.terminate()
            if processExited.wait(timeout: .now() + 2) == .timedOut {
                Darwin.kill(process.processIdentifier, SIGKILL)
                processExited.wait()
            }
        }
        try standardOutputHandle.close()
        try standardErrorHandle.close()

        let standardOutput = String(
            data: (try? Data(contentsOf: standardOutputURL)) ?? Data(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let standardError = String(
            data: (try? Data(contentsOf: standardErrorURL)) ?? Data(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let metrics = GitRefreshScriptResultParser.parseMetrics(from: standardOutput)
        let visibleOutput = GitRefreshScriptResultParser.outputWithoutMetricsLine(standardOutput)

        guard !didTimeOut, process.terminationStatus == 0 else {
            throw GitRefreshScriptExecutionError(
                terminationStatus: didTimeOut ? 124 : process.terminationStatus,
                standardOutput: visibleOutput,
                standardError: standardError,
                metrics: metrics
            )
        }

        guard !standardError.isEmpty else {
            return GitRefreshScriptResult(
                standardOutput: visibleOutput,
                standardError: standardError,
                metrics: metrics
            )
        }

        return GitRefreshScriptResult(
            standardOutput: visibleOutput,
            standardError: standardError,
            metrics: metrics
        )
    }

    static func scriptProcessArguments() -> [String] {
        ["-s"]
    }

    /// Feeds the refresh script to `bash -s`. Throwing (instead of the
    /// non-throwing `FileHandle.write`) turns a closed stdin pipe into an
    /// ordinary error the caller reports as a failed refresh.
    static func writeRefreshScriptData(_ data: Data, to standardInput: FileHandle) throws {
        try standardInput.write(contentsOf: data)
    }

    private static func resolvedUserHomeDirectoryPath() -> String {
        if let homeDirectory = getpwuid(getuid()).map({ String(cString: $0.pointee.pw_dir) }),
           !homeDirectory.isEmpty {
            return homeDirectory
        }

        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    static func scriptFailureSummary(
        terminationStatus: Int32,
        standardOutput: String,
        standardError: String
    ) -> String {
        let combinedOutput = "\(standardOutput)\n\(standardError)".lowercased()
        let permissionDenied = combinedOutput.contains("permission denied")
            || combinedOutput.contains("operation not permitted")
        let sandboxBlocked = combinedOutput.contains("operation not permitted")
            || combinedOutput.contains("sandbox")
        let pathPresent = combinedOutput.contains("/")
        let command = [
            ("mktemp", "mktemp"),
            ("find:", "find"),
            ("date:", "date"),
            ("defaults", "defaults"),
            ("plutil", "plutil"),
            ("perl", "perl"),
            ("plistbuddy", "plistbuddy")
        ].first { combinedOutput.contains($0.0) }?.1 ?? "unknown"
        let deniedExecutable = combinedOutput
            .split(whereSeparator: { $0.isWhitespace })
            .firstIndex(where: { $0 == "operation" })
            .flatMap { operationIndex in
                combinedOutput
                    .split(whereSeparator: { $0.isWhitespace })[..<operationIndex]
                    .reversed()
                    .compactMap { token -> String? in
                        let candidate = token.trimmingCharacters(
                            in: CharacterSet(charactersIn: "\"'`()[]{}<>,:;")
                        )
                        let trustedExecutablePrefixes = [
                            "/usr/bin/",
                            "/bin/",
                            "/usr/sbin/",
                            "/sbin/",
                            "/usr/libexec/",
                            "/usr/local/bin/",
                            "/opt/homebrew/bin/",
                            "/opt/local/bin/"
                        ]
                        let pathComponents = candidate.split(
                            separator: "/",
                            omittingEmptySubsequences: true
                        )
                        guard !pathComponents.contains("..") else {
                            return nil
                        }
                        let standardizedCandidate = URL(fileURLWithPath: candidate)
                            .standardizedFileURL.path
                        guard trustedExecutablePrefixes.contains(where: standardizedCandidate.hasPrefix) else {
                            return nil
                        }
                        guard let basename = standardizedCandidate.split(separator: "/").last.map(String.init),
                              !basename.isEmpty,
                              basename.allSatisfy({ character in
                                  character.isLetter || character.isNumber
                                      || character == "." || character == "-" || character == "_"
                              }) else {
                            return nil
                        }
                        return basename
                    }
                    .first
            }
        let classifiedCommand = command != "unknown"
            ? command
            : deniedExecutable ?? "unknown"
        let resolvedCommand = classifiedCommand == "unknown" &&
            (combinedOutput.contains("bash:") || combinedOutput.range(of: #"line [0-9]+:"#, options: .regularExpression) != nil)
            ? "shell"
            : classifiedCommand

        let permission = permissionDenied ? "denied" : "unknown"
        let sandbox = sandboxBlocked ? "blocked" : "unknown"
        let path = pathPresent ? "present" : "absent"
        let error = combinedOutput.contains("operation not permitted")
            ? "operation-not-permitted"
            : combinedOutput.contains("permission denied") ? "permission-denied" : "unknown"
        let lineNumber = combinedOutput
            .range(of: #"line [0-9]+:"#, options: .regularExpression)
            .map { combinedOutput[$0].filter(\.isNumber) }
            ?? "unknown"
        return "status=\(terminationStatus) stdout_bytes=\(standardOutput.utf8.count) stderr_bytes=\(standardError.utf8.count) permission=\(permission) sandbox=\(sandbox) path=\(path) command=\(resolvedCommand) error=\(error) line=\(lineNumber)"
    }

    static func scriptTemporaryDirectoryEnvironment(_ url: URL) -> String {
        url.path.hasSuffix("/") ? url.path : "\(url.path)/"
    }

    private static func logDiagnostic(
        _ diagnostic: GitActivityRefreshDiagnostic,
        trigger: GitTodayActivityRefreshTrigger
    ) {
        NSLog(
            "TinyBuddy: git refresh diagnostic %@ for trigger %@",
            diagnostic.stableIdentifier,
            String(describing: trigger)
        )
    }
}
