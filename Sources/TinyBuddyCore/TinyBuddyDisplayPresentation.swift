import Foundation

public enum TinyBuddyDisplaySharedState {
    public static let onboardingStateKey = "tinybuddy.onboarding.state.v1"

    public static func onboardingCompleted(
        userDefaults: UserDefaults = TinyBuddySharedData.makeUserDefaults()
    ) -> Bool? {
        userDefaults.synchronize()
        switch userDefaults.string(forKey: onboardingStateKey) {
        case "completed":
            return true
        case "pending":
            return false
        default:
            return nil
        }
    }

    public static func saveOnboardingCompleted(
        _ isCompleted: Bool,
        userDefaults: UserDefaults = TinyBuddySharedData.makeUserDefaults()
    ) {
        userDefaults.set(
            isCompleted ? "completed" : "pending",
            forKey: onboardingStateKey
        )
        userDefaults.synchronize()
    }
}

public enum TinyBuddyDisplayState: String, CaseIterable, Equatable, Sendable {
    case loading
    case authorizationRequired
    case authorizationInvalid
    case readFailed
    case stale
    case noRepositories
    case partial
    case noActivity
    case idle
    case focusing
    case paused
    case completedToday

    /// Higher-priority states must win when more than one condition is true.
    /// This ordering is part of the cross-surface display contract.
    public var priority: Int {
        switch self {
        case .authorizationInvalid:
            return 110
        case .authorizationRequired:
            return 100
        case .readFailed:
            return 90
        case .stale:
            return 80
        case .loading:
            return 70
        case .noRepositories:
            return 60
        case .partial:
            return 50
        case .noActivity:
            return 40
        case .completedToday:
            return 30
        case .paused:
            // A current paused session is more actionable than a historical
            // completion/no-activity fallback, while data-quality states above
            // it still remain authoritative.
            return 45
        case .focusing:
            return 20
        case .idle:
            return 10
        }
    }

    public var isActivityState: Bool {
        switch self {
        case .idle, .focusing, .paused, .completedToday, .noActivity, .partial:
            return true
        case .loading, .authorizationRequired, .authorizationInvalid,
                .readFailed, .stale, .noRepositories:
            return false
        }
    }
}

public enum TinyBuddyDisplayDataAvailability: Equatable, Sendable {
    case available
    case loading
    case stale
    case failed(TinyBuddySharedSnapshotReason?)

    public init(
        observation: TinyBuddySharedSnapshotObservation?,
        hasSnapshot: Bool
    ) {
        guard let observation else {
            self = hasSnapshot ? .available : .loading
            return
        }
        if observation.recovery == .rereadSucceeded || observation.recovery == .rebuilt {
            self = .available
        } else if observation.reason == .staleData {
            self = .stale
        } else {
            self = .failed(observation.reason)
        }
    }
}

public enum TinyBuddyDisplayAccentRole: String, Equatable, Sendable {
    case neutral
    case focus
    case success
    case warning
    case error
    case loading
}

public enum TinyBuddyDisplayAction: String, Equatable, Sendable {
    case chooseDirectories
    case reauthorize
    case addDirectory
    case rescan
}

public struct TinyBuddyDisplayPresentation: Equatable, Sendable {
    /// Compatibility shape for callers that only need the historical mood.
    public enum DisplayState: Equatable, Sendable {
        case idle
        case focusing
        case paused
        case completed
        case active
    }

    public enum StatusTitleSource: Equatable, Sendable {
        case snapshot
        case gitTodayActivity
    }

    public static let projectNameCharacterLimit = 24

    public let state: TinyBuddyDisplayState
    public let title: String
    public let message: String
    /// Non-blocking notice about a failed Git refresh that did not prevent
    /// reading the expected local day's snapshot. It never replaces the
    /// data-driven state and never hides activity metrics; it only appends
    /// context to `message` and makes the message visible on compact Widget
    /// layouts that normally hide it for activity states.
    public let refreshNotice: String?
    /// The snapshot read-failure reason, when `dataAvailability` was `.failed`.
    /// The Widget passes it to the timeline policy so only transient read
    /// failures get bounded in-day self-healing probes.
    public let readFailureReason: TinyBuddySharedSnapshotReason?
    public let systemImage: String
    public let accentRole: TinyBuddyDisplayAccentRole
    public let action: TinyBuddyDisplayAction?
    public let actionTitle: String?
    public let expression: String
    public let statusTitle: String
    public let statusDisplayTitle: String
    public let focusCount: Int
    public let completionCount: Int
    public let focusCountText: String
    public let completionCountText: String
    public let recentProjectName: String?
    public let dataDateText: String?
    /// The retained snapshot's own cutoff, for example `截至 07-18 08:00`.
    ///
    /// Non-nil exactly while a `.stale` presentation exposes retained metric
    /// numbers (`showsRetainedActivityMetrics`), so a reader never sees stale
    /// numbers without knowing which moment they belong to. The text is
    /// derived from the displayed snapshot's own day and, when it belongs to
    /// that same local day, from a supplied write instant. It never
    /// substitutes `now`: a stale snapshot is by definition not today's, so a
    /// current-time stamp would misdate it.
    public let staleCutoffText: String?
    /// Whether a `.stale` presentation exposes the retained snapshot's numbers.
    ///
    /// This is deliberately separate from `showsActivityMetrics`: that flag
    /// describes today's activity state, and it stays false for `.stale` so no
    /// surface can mistake retained data for current data. Only the surfaces
    /// that render the retained cutoff alongside the numbers opt in, which
    /// keeps `.stale` numbers and their cutoff inseparable.
    public let showsRetainedActivityMetrics: Bool
    public let showsActivityMetrics: Bool
    public let isRefreshing: Bool
    public let displayState: DisplayState
    /// Optional focus goal progress. When present, all surfaces show it identically.
    public let goalProgress: FocusGoalProgress?

    /// Whether a failed refresh is being reported as a non-blocking notice
    /// instead of replacing usable data with a data-quality state.
    public var hasRefreshNotice: Bool {
        refreshNotice != nil
    }

    /// Drives only semantic cross-fades. Refresh timestamps and repeated
    /// publications deliberately do not change this identity.
    public var transitionIdentity: String {
        [
            state.rawValue,
            displayState.identity,
            title,
            systemImage,
            accentRole.rawValue,
            action?.rawValue ?? "none"
        ].joined(separator: "|")
    }

    /// Compact Widget-side history context. It follows the same resolved state
    /// as the main title, so stale or unavailable snapshots cannot imply that
    /// a retained focus publication is current.
    public func focusSessionSummary(
        publication: FocusHistoryPublication?,
        at now: Date
    ) -> String? {
        guard state.isActivityState,
              let publication,
              let day = publication.snapshot.recentDays.last else {
            return nil
        }

        let duration = FocusHistoryDurationFormatter.text(
            for: publication.currentDayDuration(at: now)
        )
        if state == .focusing, publication.isFocusSessionActive {
            return "正在专注 · 今日累计 \(duration)"
        }
        if state == .paused, publication.isFocusSessionPaused {
            return "专注已暂停 · 今日累计 \(duration)"
        }

        switch day.state {
        case .sessions:
            let completedCount = day.completedSessionCount.map { " · 已完成 \($0) 段" } ?? ""
            return "今日专注 \(duration)\(completedCount)"
        case .noSessions:
            return "今日暂无专注"
        case .unknown:
            return nil
        }
    }

    public init(
        snapshot: TinyBuddySnapshot,
        activitySnapshot: GitTodayActivitySnapshot,
        focusHistoryPublication: FocusHistoryPublication? = nil,
        refreshStatus: GitActivityRefreshStatus? = nil,
        dataAvailability: TinyBuddyDisplayDataAvailability = .available,
        isRefreshing: Bool = false,
        onboardingCompleted: Bool = true,
        locale: Locale = Locale(identifier: "zh_CN"),
        timeZone: TimeZone = .current,
        retainedDataWrittenAt: Date? = nil
    ) {
        let focusCount = max(0, activitySnapshot.focusBlockCount ?? 0)
        let completionCount = max(0, activitySnapshot.commitCount ?? 0)
        let hasActivitySnapshot = activitySnapshot.focusBlockCount != nil
            || activitySnapshot.commitCount != nil
        // The Widget's primary focus metric comes from the authoritative
        // history publication, not the Git activity slice. Keep a valid
        // history-only snapshot renderable when the optional Git fields have
        // not been published yet.
        let hasFocusHistoryMetric = focusHistoryPublication?
            .snapshot.recentDays.last?.focusDuration != nil
        let state = Self.resolveState(
            snapshot: snapshot,
            focusCount: focusCount,
            completionCount: completionCount,
            hasActivitySnapshot: hasActivitySnapshot,
            focusHistoryPublication: focusHistoryPublication,
            refreshStatus: refreshStatus,
            dataAvailability: dataAvailability,
            isRefreshing: isRefreshing,
            onboardingCompleted: onboardingCompleted
        )
        // A `.stale` presentation renders the retained snapshot's numbers, so
        // it must also carry the cutoff those numbers belong to. When the day
        // identifier cannot be parsed there is nothing honest to show next to
        // the numbers, so the retained metrics stay hidden instead of
        // rendering them unlabelled.
        let retainedCutoffText = Self.staleCutoffText(
            state: state,
            dayIdentifier: snapshot.stats.dayIdentifier,
            writtenAt: retainedDataWrittenAt ?? refreshStatus?.refreshedAt,
            timeZone: timeZone
        )
        let showsRetainedActivityMetrics = Self.showsRetainedActivityMetrics(
            state: state,
            hasRenderableMetrics: hasActivitySnapshot || hasFocusHistoryMetric,
            hasRetainedCutoff: retainedCutoffText != nil
        )
        let showsActivityMetrics = Self.showsActivityMetrics(
            state: state,
            hasRenderableMetrics: hasActivitySnapshot || hasFocusHistoryMetric
        )
        let content = Self.content(
            for: state,
            readFailureReason: Self.readFailureReason(from: dataAvailability),
            refreshStatus: refreshStatus,
            onboardingCompleted: onboardingCompleted,
            exposesRetainedMetrics: showsRetainedActivityMetrics
        )
        let refreshNotice = Self.refreshNotice(
            for: state,
            refreshStatus: refreshStatus,
            dataAvailability: dataAvailability
        )
        let displayState = Self.displayState(
            snapshot: snapshot,
            focusCount: focusCount,
            completionCount: completionCount,
            hasActivitySnapshot: hasActivitySnapshot,
            focusHistoryPublication: focusHistoryPublication
        )
        let recentProjectName = Self.normalizedProjectName(
            activitySnapshot.recentProjectName
        )

        self.state = state
        self.title = content.title
        self.message = refreshNotice.map { "\(content.message) \($0)" } ?? content.message
        self.refreshNotice = refreshNotice
        self.readFailureReason = Self.readFailureReason(from: dataAvailability)
        self.systemImage = content.systemImage
        self.accentRole = content.accentRole
        self.action = content.action
        self.actionTitle = content.actionTitle
        self.expression = Self.expression(for: state, displayState: displayState)
        self.statusTitle = content.title
        self.statusDisplayTitle = Self.statusDisplayTitle(
            statusTitle: content.title,
            recentProjectName: recentProjectName
        )
        self.focusCount = focusCount
        self.completionCount = completionCount
        self.focusCountText = Self.metricText(focusCount, locale: locale)
        self.completionCountText = Self.metricText(completionCount, locale: locale)
        self.recentProjectName = recentProjectName
        self.dataDateText = Self.dataDateText(snapshot.stats.dayIdentifier)
        self.staleCutoffText = showsRetainedActivityMetrics ? retainedCutoffText : nil
        self.showsRetainedActivityMetrics = showsRetainedActivityMetrics
        self.showsActivityMetrics = showsActivityMetrics
        self.isRefreshing = isRefreshing
        self.displayState = displayState
        self.goalProgress = nil
    }

    /// Compatibility initializer. New App, HUD and Widget code should use the
    /// full initializer above so data quality and refresh state stay unified.
    public init(
        snapshot: TinyBuddySnapshot,
        focusCountOverride: Int? = nil,
        completionCountOverride: Int? = nil,
        recentProjectName: String? = nil,
        statusTitleSource: StatusTitleSource = .snapshot
    ) {
        let activitySnapshot: GitTodayActivitySnapshot
        switch statusTitleSource {
        case .snapshot:
            activitySnapshot = GitTodayActivitySnapshot(
                focusBlockCount: focusCountOverride ?? snapshot.stats.focusCount,
                commitCount: completionCountOverride ?? snapshot.stats.completionCount,
                recentProjectName: recentProjectName
            )
        case .gitTodayActivity:
            activitySnapshot = GitTodayActivitySnapshot(
                focusBlockCount: focusCountOverride ?? 0,
                commitCount: completionCountOverride ?? 0,
                recentProjectName: recentProjectName
            )
        }

        self.init(snapshot: snapshot, activitySnapshot: activitySnapshot)
    }

    private static func resolveState(
        snapshot: TinyBuddySnapshot,
        focusCount: Int,
        completionCount: Int,
        hasActivitySnapshot: Bool,
        focusHistoryPublication: FocusHistoryPublication?,
        refreshStatus: GitActivityRefreshStatus?,
        dataAvailability: TinyBuddyDisplayDataAvailability,
        isRefreshing: Bool,
        onboardingCompleted: Bool
    ) -> TinyBuddyDisplayState {
        switch refreshStatus?.diagnostic?.reason {
        case .authorizationInvalid:
            return .authorizationInvalid
        case .authorizationRequired:
            return .authorizationRequired
        default:
            break
        }

        if onboardingCompleted == false {
            return .authorizationRequired
        }

        // `.readFailed` is reserved for a genuine shared-snapshot read failure:
        // an unreadable App Group, a payload that cannot be decoded, an
        // unsupported schema, or a payload that failed validation. A failed Git
        // refresh is never a read failure, not even when the snapshot is stale
        // or still loading, because the refresh status and the combined
        // snapshot are persisted separately: the refresh can fail over a
        // snapshot that was read successfully, and a stale or loading snapshot
        // proves nothing about whether today's payload is readable. Those
        // cases keep their data-quality state below (`stale`/`loading`, which
        // never render activity metrics) and report the refresh failure through
        // `refreshNotice`.
        switch dataAvailability {
        case .failed:
            return .readFailed
        case .stale, .loading, .available:
            break
        }

        switch dataAvailability {
        case .stale:
            return .stale
        case .loading:
            return .loading
        case .available, .failed:
            break
        }

        // A refresh never replaces already-usable content with a transient
        // loading state. Loading is reserved for the initial unavailable phase.
        if isRefreshing, hasActivitySnapshot == false {
            return .loading
        }

        // Repository counts come from the refresh itself, so a failed refresh
        // cannot prove an empty directory layout. Only a non-failed scan may
        // turn metrics into `.noRepositories`; otherwise the usable snapshot
        // stays data-driven (with the refresh notice).
        if refreshStatus?.outcome != .failed,
           refreshStatus?.metrics?.authorizedRootCount ?? 0 > 0,
           refreshStatus?.metrics?.repositoryCount == 0 {
            return .noRepositories
        }

        // Partial state: only show when data is truly partially available.
        // When `dataAvailability == .available` and we have real activity
        // data, the data is fully usable — show the real activity state.
        // Exception: .partialAuthorizationRecovery always shows partial
        // because the user needs to re-authorize regardless of data state.
        let diagnosticReason = refreshStatus?.diagnostic?.reason
        if diagnosticReason == .partialAuthorizationRecovery {
            return .partial
        }
        if refreshStatus?.outcome == .partial
            || diagnosticReason == .partialRecovery {
            // Only stay .partial when data is not fully usable.
            // If the combined snapshot is healthy and activity data exists,
            // treat as normal activity state (the partial coverage is a
            // transient issue that doesn't affect available data).
            if dataAvailability != .available || !hasActivitySnapshot {
                return .partial
            }
        }

        // A paused focus session is an authoritative activity state, not an
        // idle/completed fallback. It is resolved only after data-quality
        // states so a corrupt, stale, or loading snapshot remains explicit.
        if focusHistoryPublication?.isFocusSessionPaused == true {
            return .paused
        }

        if hasActivitySnapshot,
           focusCount == 0,
           completionCount == 0 {
            return focusHistoryPublication?.isFocusSessionActive == true
                ? .focusing
                : .noActivity
        }

        if hasActivitySnapshot {
            if completionCount > 0 {
                return .completedToday
            }
            if focusCount > 0 {
                return .focusing
            }
        }

        switch snapshot.status {
        case .idle:
            return .idle
        case .focusing:
            return .focusing
        case .completedOnce:
            return .completedToday
        }
    }

    private static func displayState(
        snapshot: TinyBuddySnapshot,
        focusCount: Int,
        completionCount: Int,
        hasActivitySnapshot: Bool,
        focusHistoryPublication: FocusHistoryPublication?
    ) -> DisplayState {
        if focusHistoryPublication?.isFocusSessionPaused == true {
            return .paused
        }

        guard hasActivitySnapshot else {
            switch snapshot.status {
            case .idle:
                return .idle
            case .focusing:
                return .focusing
            case .completedOnce:
                return .completed
            }
        }

        if hasActivitySnapshot,
           focusCount == 0,
           completionCount == 0,
           focusHistoryPublication?.isFocusSessionActive == true {
            return .focusing
        }

        switch (focusCount > 0, completionCount > 0) {
        case (false, false):
            return .idle
        case (true, false):
            return .focusing
        case (false, true):
            return .completed
        case (true, true):
            return .active
        }
    }

    /// Returns the non-blocking refresh notice for a failed Git refresh, so the
    /// failure is never dropped and never reintroduced as a read failure.
    /// `nil` for a real read failure (its copy already states that the last
    /// trusted result is retained and names the cause and recovery) and for
    /// authorization states, which carry their own actionable copy.
    private static func refreshNotice(
        for state: TinyBuddyDisplayState,
        refreshStatus: GitActivityRefreshStatus?,
        dataAvailability: TinyBuddyDisplayDataAvailability
    ) -> String? {
        guard refreshStatus?.outcome == .failed else {
            return nil
        }

        switch dataAvailability {
        case .failed:
            return nil
        case .available:
            // Usable same-day data stays authoritative; the notice only adds
            // the refresh context.
            guard state.isActivityState else {
                return nil
            }
            return "后台刷新未完成，当前展示的是最近一次可信数据。"
        case .stale:
            // The retained snapshot belongs to another local day, so the
            // notice must not imply that the visible data is today's.
            return "后台刷新未完成，今日数据待刷新后更新。"
        case .loading:
            return "后台刷新未完成，稍后会自动重试。"
        }
    }

    /// The snapshot read-failure reason carried by a `.failed` availability.
    private static func readFailureReason(
        from dataAvailability: TinyBuddyDisplayDataAvailability
    ) -> TinyBuddySharedSnapshotReason? {
        guard case let .failed(reason) = dataAvailability else {
            return nil
        }
        return reason
    }

    /// Whether a read failure was *explicitly* denied by the App Sandbox.
    ///
    /// Only `.sandboxReadDenied` is proof of a permission cause: the reader
    /// observed a real permission error (EPERM/EACCES or a Cocoa no-permission
    /// error). Every other reason is uncertain and must not be reported as a
    /// permission denial, in particular `.appGroupUnavailable`, which folds
    /// together a missing container path and any other non-permission read
    /// error (for example a recoverable I/O failure).
    ///
    /// An unproven cause must keep the retryable copy and its retry action:
    /// neither the store nor the coordinator can prove that a later read is
    /// pointless, and dropping the affordance would remove a recovery path
    /// that may still work. The classification lives here, next to the copy
    /// that depends on it, so the HUD and the Widget never re-derive it
    /// separately.
    static func isSharedAccessExplicitlyDenied(
        _ reason: TinyBuddySharedSnapshotReason?
    ) -> Bool {
        switch reason {
        case .sandboxReadDenied?:
            return true
        case .appGroupUnavailable?, .staleData?, .snapshotCorrupt?,
             .versionIncompatible?, .invalidActivityRevision?,
             .persistenceFailed?, .timelineReloadFailed?, .gitScanFailed?,
             .gitScanPartial?, .gitScanSkipped?, .none:
            return false
        }
    }

    /// Whether a state may render today's metric numbers.
    ///
    /// `.stale` never qualifies: its numbers are retained data, reported
    /// through `showsRetainedActivityMetrics` instead. `.loading`, authorization
    /// states and `.noRepositories` never render numbers because they carry no
    /// usable snapshot at all.
    private static func showsActivityMetrics(
        state: TinyBuddyDisplayState,
        hasRenderableMetrics: Bool
    ) -> Bool {
        guard hasRenderableMetrics else {
            return false
        }
        switch state {
        case .loading, .authorizationRequired, .authorizationInvalid,
             .noRepositories, .stale:
            return false
        case .idle, .focusing, .paused, .completedToday, .noActivity,
             .partial, .readFailed:
            return true
        }
    }

    /// Whether a `.stale` presentation exposes the retained snapshot's numbers,
    /// which is only allowed together with the cutoff they belong to.
    private static func showsRetainedActivityMetrics(
        state: TinyBuddyDisplayState,
        hasRenderableMetrics: Bool,
        hasRetainedCutoff: Bool
    ) -> Bool {
        state == .stale && hasRenderableMetrics && hasRetainedCutoff
    }

    private static func content(
        for state: TinyBuddyDisplayState,
        readFailureReason: TinyBuddySharedSnapshotReason?,
        refreshStatus: GitActivityRefreshStatus?,
        onboardingCompleted: Bool,
        exposesRetainedMetrics: Bool
    ) -> (
        title: String,
        message: String,
        systemImage: String,
        accentRole: TinyBuddyDisplayAccentRole,
        action: TinyBuddyDisplayAction?,
        actionTitle: String?
    ) {
        switch state {
        case .loading:
            // The initial read phase says what it is doing instead of naming an
            // abstract "loading" condition. HUD and Widget share this title, so
            // both surfaces describe the same work in the same words.
            return (
                "正在获取今日数据",
                "正在读取已授权仓库，完成后会自动同步所有入口。",
                "arrow.triangle.2.circlepath",
                .loading,
                nil,
                nil
            )
        case .authorizationRequired:
            return (
                onboardingCompleted ? "需要仓库目录授权" : "从选择仓库目录开始",
                onboardingCompleted
                    ? "选择可读取的开发目录后即可恢复 Git 活动。"
                    : "TinyBuddy 只读取你授权目录中的 Git 元数据。",
                onboardingCompleted ? "folder.badge.questionmark" : "folder.badge.plus",
                .warning,
                .chooseDirectories,
                "选择仓库目录"
            )
        case .authorizationInvalid:
            return (
                "仓库目录授权已失效",
                "目录可能已移动、移除或被撤销；重新授权后即可恢复。",
                "lock.trianglebadge.exclamationmark",
                .warning,
                .reauthorize,
                "重新授权"
            )
        case .readFailed where isSharedAccessExplicitlyDenied(readFailureReason):
            // The reader observed a real permission error, so this branch names
            // that cause. The retry action is deliberately kept: a re-read is
            // harmless, this state cannot prove it would fail again, and the
            // copy therefore states the external recovery as the next step
            // only if the denial persists instead of claiming a retry cannot
            // work. The failure is never softened into a healthy state.
            return (
                "数据读取失败",
                "当前继续保留上次可信结果；共享数据（App Group）的读取被系统拒绝。可重试读取；若持续失败，需重新安装带正确签名和共享授权的版本，或恢复访问授权。",
                "lock.slash",
                .error,
                .rescan,
                "重试读取"
            )
        case .readFailed:
            return (
                "数据读取失败",
                "当前继续保留上次可信结果；可重试读取。",
                "exclamationmark.triangle",
                .error,
                .rescan,
                "重试读取"
            )
        case .stale:
            // The state stays `.stale`: retained numbers are never promoted to
            // current data. The copy keeps the honest headline and names the
            // retained snapshot the content came from. It deliberately does
            // not claim that numbers are rendered, because a surface may hide
            // the metrics (for example the HUD keeps its pre-existing
            // non-activity layout) while showing this same message.
            return (
                "数据已过期",
                exposesRetainedMetrics
                    ? "当前快照不属于今天；显示的是上次可信快照，刷新完成后会更新。"
                    : "当前快照不属于今天，刷新完成前不会当作今日数据展示。",
                "clock.badge.exclamationmark",
                .warning,
                .rescan,
                "刷新数据"
            )
        case .noRepositories:
            return (
                "未发现 Git 仓库",
                "已授权目录中没有可识别的 Git 仓库。",
                "folder.badge.minus",
                .warning,
                .addDirectory,
                "添加 Git 目录"
            )
        case .partial:
            let needsAuthorization = refreshStatus?.diagnostic?.reason
                == .partialAuthorizationRecovery
            return (
                needsAuthorization ? "部分仓库目录授权已失效" : "数据部分可用",
                needsAuthorization
                    ? "可用仓库已更新；重新授权后会补充其余数据。"
                    : "可用仓库已更新，异常仓库已安全跳过。",
                needsAuthorization
                    ? "lock.trianglebadge.exclamationmark"
                    : "exclamationmark.circle",
                .warning,
                needsAuthorization ? .reauthorize : .rescan,
                needsAuthorization ? "重新授权" : "重新扫描"
            )
        case .noActivity:
            return (
                "今日无活动",
                "仓库读取正常，今天还没有提交、合并或专注记录。",
                "moon.zzz",
                .neutral,
                .rescan,
                "重新扫描"
            )
        case .idle:
            return (
                "待机",
                "TinyBuddy 已准备好，随时可以进入今天的节奏。",
                "circle.dotted",
                .neutral,
                nil,
                nil
            )
        case .focusing:
            return (
                "专注中",
                "保持当前专注，今天的投入会持续累积。",
                "scope",
                .focus,
                nil,
                nil
            )
        case .paused:
            return (
                "已暂停",
                "专注已暂停，恢复后会继续累计当前时长。",
                "pause.circle.fill",
                .warning,
                nil,
                nil
            )
        case .completedToday:
            return (
                "今日完成",
                "今天已经有完成记录，可以继续推进下一项。",
                "checkmark.circle.fill",
                .success,
                nil,
                nil
            )
        }
    }

    private static func expression(
        for state: TinyBuddyDisplayState,
        displayState: DisplayState
    ) -> String {
        switch state {
        case .loading:
            return "…"
        case .authorizationRequired, .authorizationInvalid:
            return "•?•"
        case .readFailed:
            return "×_×"
        case .stale:
            return "•_•"
        case .noRepositories, .noActivity, .idle:
            return "•ᴗ•"
        case .partial:
            return "•~•"
        case .focusing:
            return "–_–"
        case .paused:
            return "•_•"
        case .completedToday:
            return "★ᴗ★"
        }
    }

    private static func normalizedProjectName(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else {
            return nil
        }

        let characters = Array(trimmed)
        guard characters.count > projectNameCharacterLimit else {
            return trimmed
        }

        let visibleCount = projectNameCharacterLimit - 1
        let prefixCount = (visibleCount + 1) / 2
        let suffixCount = visibleCount - prefixCount
        return String(characters.prefix(prefixCount))
            + "…"
            + String(characters.suffix(suffixCount))
    }

    private static func statusDisplayTitle(
        statusTitle: String,
        recentProjectName: String?
    ) -> String {
        guard let recentProjectName else {
            return statusTitle
        }
        return "\(statusTitle) · \(recentProjectName)"
    }

    private static func metricText(_ value: Int, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    private static func dataDateText(_ dayIdentifier: String) -> String? {
        guard let fields = dayIdentifierFields(dayIdentifier) else {
            return nil
        }
        return "数据日期 \(fields.month)-\(fields.day)"
    }

    /// The retained snapshot's cutoff label, or `nil` when this is not a stale
    /// presentation or the snapshot's own day cannot be read.
    ///
    /// The date part always comes from the snapshot's day identifier. A clock
    /// time is appended only when `writtenAt` describes that same local day, so
    /// a newer write instant can never be attached to older data.
    private static func staleCutoffText(
        state: TinyBuddyDisplayState,
        dayIdentifier: String,
        writtenAt: Date?,
        timeZone: TimeZone
    ) -> String? {
        guard state == .stale,
              let fields = dayIdentifierFields(dayIdentifier) else {
            return nil
        }
        guard let writtenAt,
              fields.matches(writtenAt, timeZone: timeZone) else {
            return "截至 \(fields.month)-\(fields.day)"
        }
        return "截至 \(fields.monthDayTimeText(for: writtenAt, timeZone: timeZone))"
    }

    private struct DayIdentifierFields {
        let year: Int
        let month: String
        let day: String

        /// Whether `date`, read in the presentation's time zone, falls on this
        /// snapshot day.
        func matches(_ date: Date, timeZone: TimeZone) -> Bool {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let value = calendar.dateComponents([.year, .month, .day], from: date)
            return value.year == year
                && value.month == Int(month)
                && value.day == Int(day)
        }

        func monthDayTimeText(for date: Date, timeZone: TimeZone) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone
            formatter.dateFormat = "MM-dd HH:mm"
            return formatter.string(from: date)
        }
    }

    private static func dayIdentifierFields(
        _ dayIdentifier: String
    ) -> DayIdentifierFields? {
        let normalized = dayIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = normalized.split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 3,
              fields[0].count == 4,
              fields[1].count == 2,
              fields[2].count == 2,
              let year = Int(fields[0]),
              let month = Int(fields[1]),
              let day = Int(fields[2]) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components),
              calendar.dateComponents([.year, .month, .day], from: date) == components else {
            return nil
        }
        return DayIdentifierFields(
            year: year,
            month: String(fields[1]),
            day: String(fields[2])
        )
    }
}

private extension TinyBuddyDisplayPresentation.DisplayState {
    var identity: String {
        switch self {
        case .idle:
            return "idle"
        case .focusing:
            return "focusing"
        case .paused:
            return "paused"
        case .completed:
            return "completed"
        case .active:
            return "active"
        }
    }
}

public enum TinyBuddyDisplayLayoutSize: String, CaseIterable, Equatable, Sendable {
    case compact
    case standard
    case expanded
}

public enum TinyBuddyDisplayTextScale: String, CaseIterable, Equatable, Sendable {
    case standard
    case accessibility
}

public struct TinyBuddyDisplayEnvironment: Equatable, Sendable {
    public let size: TinyBuddyDisplayLayoutSize
    public let textScale: TinyBuddyDisplayTextScale
    public let increasedContrast: Bool
    public let reduceMotion: Bool
    public let lowPower: Bool

    public init(
        size: TinyBuddyDisplayLayoutSize,
        textScale: TinyBuddyDisplayTextScale = .standard,
        increasedContrast: Bool = false,
        reduceMotion: Bool = false,
        lowPower: Bool = false
    ) {
        self.size = size
        self.textScale = textScale
        self.increasedContrast = increasedContrast
        self.reduceMotion = reduceMotion
        self.lowPower = lowPower
    }
}

public struct TinyBuddyDisplayLayout: Equatable, Sendable {
    public let showsBrandLabel: Bool
    public let showsExpression: Bool
    public let showsMetrics: Bool
    public let showsProject: Bool
    public let showsMessage: Bool
    public let showsDataDate: Bool
    /// Whether the layout renders the retained-data cutoff badge of a `.stale`
    /// presentation. It is tied to the retained numbers: a badge never appears
    /// without them and they never appear without it, so it is shown exactly
    /// where `showsMetrics` reports the retained data (and at every text scale
    /// where those numbers are rendered).
    public let showsRetainedDataBadge: Bool
    public let stacksMetricsVertically: Bool
    public let usesEnhancedContrast: Bool
    public let allowsMotion: Bool
    public let titleLineLimit: Int
    public let messageLineLimit: Int

    public init(
        presentation: TinyBuddyDisplayPresentation,
        environment: TinyBuddyDisplayEnvironment
    ) {
        let accessibilityText = environment.textScale == .accessibility

        let isHUD = environment.size == .standard
        let isCompactWidget = environment.size == .compact
        let isExpandedWidget = environment.size == .expanded
        let prioritizesActivity = Self.prioritizesActivityContent(
            presentation.state
        )
        let showsPartialActivityDetails = isExpandedWidget
            && accessibilityText == false
            && presentation.state == .partial
            && presentation.showsActivityMetrics
        // Retained `.stale` numbers belong to the snapshot-backed Widget
        // surfaces only. The HUD keeps its pre-existing non-activity layout
        // (no metrics for `.stale`), so a surface that cannot show the retained
        // cutoff never shows the retained numbers either.
        let showsRetainedActivityDetails = isHUD == false
            && accessibilityText == false
            && presentation.showsRetainedActivityMetrics

        showsBrandLabel = isHUD || accessibilityText == false
        showsExpression = accessibilityText == false
        showsMetrics = isHUD
            ? presentation.showsActivityMetrics
            : accessibilityText == false
                && (prioritizesActivity || showsPartialActivityDetails || showsRetainedActivityDetails)
                && (presentation.showsActivityMetrics || presentation.showsRetainedActivityMetrics)
        showsProject = accessibilityText == false
            && presentation.recentProjectName != nil
            && (isHUD || (isExpandedWidget && (prioritizesActivity || showsPartialActivityDetails)))
        // A failed refresh that leaves usable data keeps the activity state, so
        // its non-blocking notice must stay visible on compact/expanded Widget
        // layouts that otherwise reserve the message line for data-quality
        // states. Activity metrics remain visible alongside it.
        showsMessage = isHUD
            || presentation.hasRefreshNotice
            || (prioritizesActivity == false && showsPartialActivityDetails == false)
        showsDataDate = accessibilityText == false
            && (isHUD || (isExpandedWidget && (prioritizesActivity || showsPartialActivityDetails)))
        // Numbers and their cutoff are inseparable: the badge renders exactly
        // where this layout renders the retained numbers, and nowhere else.
        showsRetainedDataBadge = presentation.staleCutoffText != nil && showsMetrics
        stacksMetricsVertically = isHUD && accessibilityText
        usesEnhancedContrast = environment.increasedContrast
        allowsMotion = environment.reduceMotion == false && environment.lowPower == false
        titleLineLimit = accessibilityText || isCompactWidget
            || (prioritizesActivity == false && showsPartialActivityDetails == false)
            ? 2
            : 1
        switch environment.size {
        case .compact:
            messageLineLimit = accessibilityText ? 1 : 2
        case .standard:
            messageLineLimit = accessibilityText ? 5 : 3
        case .expanded:
            messageLineLimit = accessibilityText || showsPartialActivityDetails ? 1 : 3
        }
    }

    private static func prioritizesActivityContent(
        _ state: TinyBuddyDisplayState
    ) -> Bool {
        switch state {
        case .idle, .focusing, .paused, .completedToday, .noActivity:
            return true
        case .loading, .authorizationRequired, .authorizationInvalid,
             .readFailed, .stale, .noRepositories, .partial:
            return false
        }
    }
}
