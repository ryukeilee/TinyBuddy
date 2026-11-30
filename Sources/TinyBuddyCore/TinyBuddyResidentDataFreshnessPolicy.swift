import Foundation

/// Health of the *data* the resident app serves.
///
/// Residency (`TinyBuddyResidentAgentPolicy`) answers "is something running?".
/// This answers "is the day snapshot current?", which is the other half of the
/// requirement: a resident process that cannot refresh still shows today's
/// zero-activity widget, which looks healthy and is not.
public enum TinyBuddyResidentDataFreshnessState: String, Equatable, Sendable {
    /// Today's snapshot is committed and the last successful refresh is inside
    /// the freshness budget.
    case healthy
    /// Today's snapshot is committed, but the last successful refresh is older
    /// than the budget (or its timestamp cannot be trusted).
    case degraded
    /// No committed snapshot for today's day identifier. The resident source
    /// cannot present today's data at all.
    case blocked
    /// The inputs were not usable (for example an unparsable day identifier),
    /// so no honest verdict exists.
    case unknown
}

/// Everything the freshness verdict depends on. All of it is injected, so the
/// evaluation is pure and testable against a fixed clock.
public struct TinyBuddyResidentDataFreshnessInput: Equatable, Sendable {
    public let now: Date
    /// The authoritative local day identifier for "today".
    public let dayIdentifier: String
    /// When the last *successful* (`.success` or `.partial`) Git refresh
    /// finished. `nil` means no successful refresh is known.
    public let lastSuccessfulRefreshAt: Date?
    /// The currently configured throttle interval
    /// (`GitTodayActivityRefreshPolicy.cadence(for:).nextRefreshInterval`).
    /// Passed in rather than recomputed so this policy never duplicates — and
    /// can never change — the throttling rules.
    public let currentThrottleInterval: TimeInterval
    /// The committed combined snapshot's day identifier, if one exists.
    public let committedDayIdentifier: String?
    /// The committed combined snapshot's revision, if one exists. Only carried
    /// for diagnostics; revision monotonicity is the store's responsibility.
    public let committedRevision: Int?
    /// When the last day-boundary/wake checkpoint ran, if ever.
    public let lastBoundaryCheckAt: Date?

    public init(
        now: Date,
        dayIdentifier: String,
        lastSuccessfulRefreshAt: Date? = nil,
        currentThrottleInterval: TimeInterval,
        committedDayIdentifier: String? = nil,
        committedRevision: Int? = nil,
        lastBoundaryCheckAt: Date? = nil
    ) {
        self.now = now
        self.dayIdentifier = dayIdentifier
        self.lastSuccessfulRefreshAt = lastSuccessfulRefreshAt
        self.currentThrottleInterval = currentThrottleInterval
        self.committedDayIdentifier = committedDayIdentifier
        self.committedRevision = committedRevision
        self.lastBoundaryCheckAt = lastBoundaryCheckAt
    }
}

/// Why a boundary or wake check should compensate with a forced refresh.
public enum TinyBuddyResidentDataFreshnessRefreshReason: String, Equatable, Sendable {
    /// Today's snapshot is not committed yet (day rollover, or a resume after
    /// sleeping across midnight).
    case dayRollover
    /// No successful refresh is known at all.
    case missingSuccessfulRefresh
    /// The last successful refresh is older than the freshness budget.
    case staleBeyondBudget
    /// The last successful refresh missed its own throttle slot but is still
    /// inside the tolerated budget.
    case missedSchedule
}

public enum TinyBuddyResidentDataFreshnessRefreshDecision: Equatable, Sendable {
    case none
    case force(TinyBuddyResidentDataFreshnessRefreshReason)

    public var shouldForceRefresh: Bool {
        if case .force = self {
            return true
        }
        return false
    }

    public var reason: TinyBuddyResidentDataFreshnessRefreshReason? {
        if case .force(let reason) = self {
            return reason
        }
        return nil
    }
}

public struct TinyBuddyResidentDataFreshnessAssessment: Equatable, Sendable {
    public let state: TinyBuddyResidentDataFreshnessState
    public let refresh: TinyBuddyResidentDataFreshnessRefreshDecision
    /// `2 × throttle`, clamped to twice the maximum throttle interval. A
    /// refresh older than this is the "resident but not fresh" case.
    public let freshnessBudget: TimeInterval
    public let successfulRefreshAge: TimeInterval?
    public let hasCurrentDaySnapshot: Bool
    /// Whether a boundary/wake checkpoint is overdue for `now`.
    public let boundaryCheckIsDue: Bool
    public let committedRevision: Int?

    public var isFresh: Bool {
        state == .healthy
    }

    /// Stable, path-free `key=value` line for logs and exported diagnostics.
    public var sanitizedDiagnosticLine: String {
        let age = successfulRefreshAge.map { String(Int($0.rounded())) } ?? "none"
        let revision = committedRevision.map(String.init) ?? "none"
        return "freshness=\(state.rawValue) daySnapshot=\(hasCurrentDaySnapshot ? "committed" : "missing")"
            + " age=\(age) budget=\(Int(freshnessBudget.rounded()))"
            + " revision=\(revision) refreshDecision=\(refresh.reason?.rawValue ?? "none")"
    }
}

/// Pure policy for "resident ≠ fresh": the day snapshot's commit timing, the
/// boundary/wake checkpoint cadence, and the health verdict surfaced in
/// diagnostics.
///
/// The throttling rules themselves live in `GitTodayActivityRefreshPolicy` and
/// are deliberately *read only* here: this policy receives the current
/// interval and never derives, raises, or lowers it.
public enum TinyBuddyResidentDataFreshnessPolicy {
    /// A successful refresh older than `freshnessBudgetMultiplier × throttle`
    /// is degraded. Two missed slots is the point where the Widget is plainly
    /// showing yesterday's shape while the process claims to be running.
    public static let freshnessBudgetMultiplier: TimeInterval = 2

    /// After a wake, today's day identifier must be committed inside this
    /// window. Sleep cannot satisfy the throttle cadence, so this is the
    /// documented wake contract instead of "5 分钟保证".
    public static let wakeConformanceWindow: TimeInterval = 30

    /// A timestamp this far in the future is treated as untrustworthy (clock
    /// jump) rather than as extra-fresh data. Matches the development
    /// interruption scene's tolerance.
    public static let futureSkewTolerance: TimeInterval = 5 * 60

    /// The largest throttle the budget is allowed to scale with.
    public static var maximumThrottleInterval: TimeInterval {
        GitTodayActivityRefreshPolicy.maximumRefreshInterval
    }

    public static func evaluate(
        _ input: TinyBuddyResidentDataFreshnessInput
    ) -> TinyBuddyResidentDataFreshnessAssessment {
        guard TinyBuddyTimeContext.isValidDayIdentifier(input.dayIdentifier) else {
            return TinyBuddyResidentDataFreshnessAssessment(
                state: .unknown,
                refresh: .none,
                freshnessBudget: freshnessBudget(forThrottle: input.currentThrottleInterval),
                successfulRefreshAge: nil,
                hasCurrentDaySnapshot: false,
                boundaryCheckIsDue: false,
                committedRevision: input.committedRevision
            )
        }

        let throttle = boundedThrottle(input.currentThrottleInterval)
        let budget = freshnessBudget(forThrottle: throttle)
        let hasCurrentDaySnapshot = input.committedDayIdentifier == input.dayIdentifier
        let age = input.lastSuccessfulRefreshAt.map { input.now.timeIntervalSince($0) }

        return TinyBuddyResidentDataFreshnessAssessment(
            state: state(
                hasCurrentDaySnapshot: hasCurrentDaySnapshot,
                successfulRefreshAge: age,
                freshnessBudget: budget
            ),
            refresh: refreshDecision(age: age, hasCurrentDaySnapshot: hasCurrentDaySnapshot, throttle: throttle, budget: budget),
            freshnessBudget: budget,
            successfulRefreshAge: age,
            hasCurrentDaySnapshot: hasCurrentDaySnapshot,
            boundaryCheckIsDue: boundaryCheckIsDue(
                lastBoundaryCheckAt: input.lastBoundaryCheckAt,
                now: input.now,
                throttle: throttle,
                hasCurrentDaySnapshot: hasCurrentDaySnapshot
            ),
            committedRevision: input.committedRevision
        )
    }

    /// Whether a boundary/wake checkpoint has to run now. A missing current-day
    /// snapshot or an overdue checkpoint makes today's rollover evidence
    /// unreliable, so the app must re-run it instead of trusting a stale
    /// timestamp.
    public static func boundaryCheckIsDue(
        lastBoundaryCheckAt: Date?,
        now: Date,
        currentThrottleInterval: TimeInterval,
        hasCurrentDaySnapshot: Bool
    ) -> Bool {
        boundaryCheckIsDue(
            lastBoundaryCheckAt: lastBoundaryCheckAt,
            now: now,
            throttle: boundedThrottle(currentThrottleInterval),
            hasCurrentDaySnapshot: hasCurrentDaySnapshot
        )
    }

    private static func boundaryCheckIsDue(
        lastBoundaryCheckAt: Date?,
        now: Date,
        throttle: TimeInterval,
        hasCurrentDaySnapshot: Bool
    ) -> Bool {
        guard hasCurrentDaySnapshot else { return true }
        guard let lastBoundaryCheckAt else { return true }
        let elapsed = now.timeIntervalSince(lastBoundaryCheckAt)
        if elapsed < -futureSkewTolerance {
            return true
        }
        return elapsed >= throttle
    }

    /// The published verdict, recomputed after the snapshot-presence fact moved.
    ///
    /// A boundary or wake checkpoint is announced *before* the refresh it asks
    /// for has committed today's snapshot. An observer that re-publishes the
    /// verdict later (for example right after the rollover commit landed) must
    /// not keep reporting the pre-refresh "no snapshot for today" state, or the
    /// diagnostics line would contradict the record it just wrote. The refresh
    /// decision is kept as the checkpoint's own record of what it asked for; it
    /// is never presented as a refresh that happened.
    public static func revalidatingSnapshotPresence(
        _ assessment: TinyBuddyResidentDataFreshnessAssessment,
        hasCurrentDaySnapshot: Bool,
        committedRevision: Int?
    ) -> TinyBuddyResidentDataFreshnessAssessment {
        guard assessment.state != .unknown else { return assessment }
        return TinyBuddyResidentDataFreshnessAssessment(
            state: state(
                hasCurrentDaySnapshot: hasCurrentDaySnapshot,
                successfulRefreshAge: assessment.successfulRefreshAge,
                freshnessBudget: assessment.freshnessBudget
            ),
            refresh: assessment.refresh,
            freshnessBudget: assessment.freshnessBudget,
            successfulRefreshAge: assessment.successfulRefreshAge,
            hasCurrentDaySnapshot: hasCurrentDaySnapshot,
            boundaryCheckIsDue: assessment.boundaryCheckIsDue,
            committedRevision: committedRevision ?? assessment.committedRevision
        )
    }

    private static func state(
        hasCurrentDaySnapshot: Bool,
        successfulRefreshAge: TimeInterval?,
        freshnessBudget: TimeInterval
    ) -> TinyBuddyResidentDataFreshnessState {
        guard hasCurrentDaySnapshot else { return .blocked }
        guard let successfulRefreshAge else {
            // A committed snapshot with no successful refresh on record means
            // the data came from somewhere this record cannot vouch for.
            return .degraded
        }
        guard successfulRefreshAge >= -futureSkewTolerance else { return .degraded }
        return successfulRefreshAge > freshnessBudget ? .degraded : .healthy
    }

    private static func refreshDecision(
        age: TimeInterval?,
        hasCurrentDaySnapshot: Bool,
        throttle: TimeInterval,
        budget: TimeInterval
    ) -> TinyBuddyResidentDataFreshnessRefreshDecision {
        guard hasCurrentDaySnapshot else {
            return .force(.dayRollover)
        }
        guard let age else {
            return .force(.missingSuccessfulRefresh)
        }
        if age > budget {
            return .force(.staleBeyondBudget)
        }
        if age > throttle {
            return .force(.missedSchedule)
        }
        return .none
    }

    public static func freshnessBudget(forThrottle interval: TimeInterval) -> TimeInterval {
        boundedThrottle(interval) * freshnessBudgetMultiplier
    }

    /// Inverts ``freshnessBudget(forThrottle:)``.
    ///
    /// A checkpoint carries the budget it was evaluated with, and a verdict that
    /// is republished later needs the throttle behind that budget. Keeping the
    /// inversion here — right next to the forward mapping — is what stops the two
    /// from silently drifting if the budget ever stops being a bare scalar
    /// multiple of a clamped throttle.
    public static func throttleInterval(forBudget budget: TimeInterval) -> TimeInterval {
        guard budget.isFinite, budget > 0 else { return 1 }
        return boundedThrottle(budget / freshnessBudgetMultiplier)
    }

    private static func boundedThrottle(_ interval: TimeInterval) -> TimeInterval {
        guard interval.isFinite, interval > 0 else { return 1 }
        return min(interval, maximumThrottleInterval)
    }

    /// Whether a post-wake checkpoint honored the wake contract: today's day
    /// identifier was observed inside `wakeConformanceWindow` of the wake.
    public static func meetsWakeConformance(
        dayIdentifier: String,
        checkedDayIdentifier: String?,
        wakeAt: Date,
        checkedAt: Date,
        window: TimeInterval = wakeConformanceWindow
    ) -> Bool {
        guard checkedDayIdentifier == dayIdentifier else { return false }
        let elapsed = checkedAt.timeIntervalSince(wakeAt)
        guard elapsed >= 0 else { return false }
        return elapsed <= max(0, window)
    }

    /// Maps the fine-grained freshness verdict onto the persisted residency
    /// state.
    ///
    /// `.blocked` and `.stoppedByUser` are latches owned by the restart guard
    /// and the termination path; freshness must never resurrect them. Freshness
    /// `.blocked` (today's snapshot is missing) maps to `.degraded` for the same
    /// reason: reusing the residency `.blocked` latch for a transient missing
    /// snapshot would permanently freeze the recorded state.
    public static func residencyState(
        for state: TinyBuddyResidentDataFreshnessState,
        preserving existing: TinyBuddyResidencyRecord.DataSourceState
    ) -> TinyBuddyResidencyRecord.DataSourceState {
        switch existing {
        case .blocked, .stoppedByUser:
            return existing
        case .healthy, .degraded, .unknown:
            switch state {
            case .healthy: return .healthy
            case .degraded: return .degraded
            case .blocked: return .degraded
            case .unknown: return .unknown
            }
        }
    }

    /// One-line diagnostics summary for the HUD/diagnostics surface. Wording
    /// lives here so app and verification read the same text.
    public static func diagnosticSummary(
        for assessment: TinyBuddyResidentDataFreshnessAssessment,
        residency: TinyBuddyResidencyRecord?
    ) -> String {
        var parts = ["数据源 \(stateTitle(assessment.state))"]
        parts.append(
            assessment.hasCurrentDaySnapshot
                ? "今日快照已提交 rev \(assessment.committedRevision.map(String.init) ?? "-")"
                : "今日快照缺失"
        )
        if let age = assessment.successfulRefreshAge {
            parts.append("最后成功刷新 \(ageText(age))")
        } else {
            parts.append("无成功刷新记录")
        }
        if let registration = residency?.agentRegistration {
            parts.append("常驻 \(registration.rawValue)")
        }
        return parts.joined(separator: " · ")
    }

    private static func stateTitle(_ state: TinyBuddyResidentDataFreshnessState) -> String {
        switch state {
        case .healthy: return "健康"
        case .degraded: return "降级"
        case .blocked: return "阻断"
        case .unknown: return "未知"
        }
    }

    private static func ageText(_ age: TimeInterval) -> String {
        let seconds = Int(max(0, age).rounded())
        if seconds < 60 {
            return "\(seconds) 秒前"
        }
        if seconds < 60 * 60 {
            return "\(seconds / 60) 分钟前"
        }
        return "\(seconds / (60 * 60)) 小时前"
    }
}

/// The boundary/wake checkpoint the refresh coordinator announces and the app
/// records.
///
/// It lives in the core module so both sides of the contract (the coordinator
/// that detects the checkpoint, the view model that persists it into
/// `tinybuddy.residency.v1`) can be built and tested independently.
public struct TinyBuddyResidentDataFreshnessCheckpoint: Equatable, Sendable {
    /// Posted on every boundary/wake checkpoint, including ones where the local
    /// day did not change: the point is the checkpoint itself, not a rollover.
    public static let notificationName = Notification.Name(
        "TinyBuddy.residentDataFreshnessCheckpoint"
    )
    public static let userInfoKey = "TinyBuddy.residentDataFreshnessCheckpoint"

    public enum Trigger: String, Equatable, Sendable {
        /// The exact-midnight timer fired.
        case dayBoundary
        /// A didWake/screensDidWake/sessionDidBecomeActive revalidation ran.
        case wake
        /// Time environment was invalidated by the calibrator or a clock change.
        case timeEnvironmentChanged
    }

    public let trigger: Trigger
    public let dayIdentifier: String
    public let assessment: TinyBuddyResidentDataFreshnessAssessment

    public init(
        trigger: Trigger,
        dayIdentifier: String,
        assessment: TinyBuddyResidentDataFreshnessAssessment
    ) {
        self.trigger = trigger
        self.dayIdentifier = dayIdentifier
        self.assessment = assessment
    }

    public var userInfo: [String: Any] {
        [Self.userInfoKey: self]
    }

    public init?(userInfo: [AnyHashable: Any]?) {
        guard let checkpoint = userInfo?[Self.userInfoKey] as? Self else {
            return nil
        }
        self = checkpoint
    }
}
