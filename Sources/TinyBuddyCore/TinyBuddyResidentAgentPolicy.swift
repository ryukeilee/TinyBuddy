import Foundation

/// Pure residency policy for the embedded user LaunchAgent.
///
/// Everything here is a decision function over plain values so the app-side
/// controller can stay a thin adapter around `SMAppService` and every rule is
/// testable without touching launchd, the file system, or the clock.
///
/// The job this policy governs is
/// `Resources/TinyBuddyApp/LaunchAgents/com.ryukeili.TinyBuddy.resident.plist`,
/// which tracks `Contents/MacOS/TinyBuddy` inside the installed bundle. The
/// app remains the only writer of the shared snapshot; residency only decides
/// whether the app is started at login and restarted after an unsuccessful
/// exit.
public enum TinyBuddyResidentAgentPolicy {
    /// Must match the plist's `Label` and its file name (minus `.plist`).
    public static let label = "com.ryukeili.TinyBuddy.resident"
    public static let plistName = "com.ryukeili.TinyBuddy.resident.plist"
    public static let bundleIdentifier = "com.ryukeili.TinyBuddy"

    /// Directory a bundle must live in for its agent registration to be
    /// durable. A build product in DerivedData must never be registered: the
    /// job would point at a temporary path that disappears on the next build.
    public static let defaultInstallDirectory = "/Applications"

    /// Mirrors `ThrottleInterval` in the plist.
    public static let restartThrottleInterval: TimeInterval = 10

    /// Restart-loop circuit breaker: this many launches inside the window
    /// means the app is crash-looping rather than being restarted usefully.
    public static let restartGuardWindow: TimeInterval = 5 * 60
    public static let restartGuardLaunchLimit = 3

    // MARK: - Registration scope

    /// Whether the bundle at `bundlePath` may own a launchd registration.
    public enum RegistrationDecision: Equatable {
        /// Register (or repair) the agent: the bundle sits in the install
        /// directory where the job's path stays valid.
        case register
        /// Remove any registration: the bundle runs from a build directory,
        /// so a registered job would point at a temporary executable.
        case unregister
    }

    public static func registrationDecision(
        bundlePath: String,
        installDirectory: String = defaultInstallDirectory
    ) -> RegistrationDecision {
        isInstalledBundlePath(bundlePath, installDirectory: installDirectory)
            ? .register
            : .unregister
    }

    /// True when `bundlePath` is a `.app` bundle directly inside
    /// `installDirectory`. Symlinked or non-standardized input is compared
    /// after standardization so `//Applications/./TinyBuddy.app/` matches.
    public static func isInstalledBundlePath(
        _ bundlePath: String,
        installDirectory: String = defaultInstallDirectory
    ) -> Bool {
        guard !bundlePath.isEmpty, !installDirectory.isEmpty else { return false }
        let normalizedBundle = NSString(string: bundlePath).standardizingPath
        let normalizedDirectory = NSString(string: installDirectory).standardizingPath
        guard normalizedBundle.hasSuffix(".app") else { return false }

        let parent = (normalizedBundle as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != "/" else { return false }
        // Standardizing both sides makes a trailing slash on the install
        // directory irrelevant while still requiring an exact parent match.
        return parent == normalizedDirectory
    }

    // MARK: - Registration repair

    /// Only a registration that is provably wrong is repaired, and only once:
    /// `.notFound`/`.error` mean the system lost (or rejected) the record, and
    /// a recorded bundle path that differs from the running bundle means an
    /// upgrade or a move left the job pointing at the previous bundle.
    /// `.requiresApproval` is the user's decision and is never retried
    /// automatically.
    public static func shouldRepairRegistration(
        status: TinyBuddyResidentAgentStatus,
        registeredBundlePath: String?,
        currentBundlePath: String
    ) -> Bool {
        switch status {
        case .notFound, .error:
            return true
        case .requiresApproval, .unavailable:
            // `.requiresApproval` is the user's decision and `.unavailable`
            // means the service could not be built at all; neither is a stale
            // record that a re-registration could fix.
            return false
        case .enabled, .notRegistered:
            guard let registeredBundlePath, !registeredBundlePath.isEmpty else {
                return false
            }
            return !sameBundlePath(registeredBundlePath, currentBundlePath)
        }
    }

    /// Compares two bundle paths using the app-group registry convention
    /// (standardized, case-insensitive) so a spelling difference never
    /// triggers a needless unregister/register cycle.
    public static func sameBundlePath(_ lhs: String, _ rhs: String) -> Bool {
        let left = NSString(string: lhs).standardizingPath
        let right = NSString(string: rhs).standardizingPath
        return left.compare(right, options: [.caseInsensitive]) == .orderedSame
    }

    // MARK: - Restart-loop circuit breaker

    public enum RestartGuardDecision: Equatable {
        /// Residency is healthy: the current launch is within the budget.
        case proceed(launchCountInWindow: Int)
        /// Too many launches inside the window: treat the app as crash-looping.
        case blocked(launchCountInWindow: Int)
    }

    /// Counts the current launch together with the previously recorded ones
    /// that fall inside `window`. The current launch is what tips the count, so
    /// three launches inside five minutes trip the guard on the third one.
    public static func restartGuardDecision(
        previousLaunchTimestamps: [Date],
        now: Date,
        window: TimeInterval = restartGuardWindow,
        launchLimit: Int = restartGuardLaunchLimit
    ) -> RestartGuardDecision {
        let effectiveLimit = max(1, launchLimit)
        let lowerBound = now.addingTimeInterval(-max(0, window))
        let attemptsInWindow = previousLaunchTimestamps.filter {
            $0 >= lowerBound && $0 <= now
        }.count
        let launchCountInWindow = attemptsInWindow + 1
        return launchCountInWindow >= effectiveLimit
            ? .blocked(launchCountInWindow: launchCountInWindow)
            : .proceed(launchCountInWindow: launchCountInWindow)
    }

    /// Keeps only the timestamps that can still matter for the next decision,
    /// bounded to the window so the persisted record never grows without limit.
    public static func prunedLaunchTimestamps(
        _ timestamps: [Date],
        now: Date,
        window: TimeInterval = restartGuardWindow
    ) -> [Date] {
        let lowerBound = now.addingTimeInterval(-max(0, window))
        return timestamps.filter { $0 >= lowerBound && $0 <= now }.sorted()
    }

    // MARK: - Exit semantics

    /// How the current process is ending.
    public enum TerminationCause: Equatable {
        /// Menu Quit, `NSApp.terminate`, the SIGTERM-to-graceful bridge used by
        /// installers and reset, and the restart-guard halt. Exits 0, so
        /// `KeepAlive = { SuccessfulExit = false }` never revives it: "Quit"
        /// means quit, and the next login starts the app again.
        case graceful
        /// Handing supervision to launchd. The process still exits 0 — launchd
        /// only reacts to the exit status of the job's *own* child, so the job
        /// is started explicitly before this process finishes. Distinguished
        /// from `.graceful` only so the record does not claim a user quit.
        case handover
        case uncaughtSignal
        case watchdog
    }

    /// What launchd does with *this* process after it exits, given
    /// `KeepAlive = { SuccessfulExit = false }`.
    public enum RelaunchExpectation: Equatable {
        /// Exit status 0: launchd does not start the job again until it is
        /// loaded again (login) or started explicitly.
        case noRelaunch
        /// Non-zero exit or fatal signal: launchd restarts the job's child
        /// after `ThrottleInterval`.
        case relaunchAfterThrottle
    }

    public static func relaunchExpectation(
        for cause: TerminationCause
    ) -> RelaunchExpectation {
        switch cause {
        case .graceful, .handover:
            return .noRelaunch
        case .uncaughtSignal, .watchdog:
            return .relaunchAfterThrottle
        }
    }

    /// The process exit status a cause produces. Only a non-zero status makes
    /// launchd revive the job's own child, so every intentional end exits 0.
    public static func exitStatus(for cause: TerminationCause) -> Int32 {
        switch cause {
        case .graceful, .handover:
            return 0
        case .uncaughtSignal, .watchdog:
            return 1
        }
    }

    /// The data-source state to persist right before the process ends, or nil
    /// when the end was not a user decision. `stoppedByUser` is what lets the
    /// Widget and diagnostics explain a stale snapshot instead of guessing.
    public static func recordedDataSourceState(
        for cause: TerminationCause
    ) -> TinyBuddyResidencyRecord.DataSourceState? {
        switch cause {
        case .graceful:
            return .stoppedByUser
        case .handover, .uncaughtSignal, .watchdog:
            return nil
        }
    }

    /// An intentional exit ends the restart-loop sequence: only an unbroken run
    /// of unexpected restarts counts toward the guard. Without this, an install
    /// followed by a relaunch and a second install could look like a crash
    /// loop.
    public static func clearsRestartWindow(for cause: TerminationCause) -> Bool {
        switch cause {
        case .graceful, .handover:
            return true
        case .uncaughtSignal, .watchdog:
            return false
        }
    }

    // MARK: - Supervision handover

    /// launchd supervises only the instance it spawned. Registering the agent
    /// from an already-running app therefore leaves that app unsupervised: the
    /// `RunAtLoad` spawn appears, sees a live primary, exits 0 as a secondary,
    /// and the job goes back to `exited`. The same holds for every manual
    /// launch after a graceful quit, because a successful exit does not restart
    /// the job.
    public enum HandoverDecision: Equatable {
        /// Already the job's own child: nothing to do.
        case runUnderAgent
        /// Exit non-zero once so launchd re-starts the app under the job.
        case handOverToAgent
        /// Keep running without supervision; the reason is logged and recorded.
        case runUnsupervised(reason: String)
    }

    /// Spacing that bounds a handover loop if a launch ever fails to report
    /// itself as the job's child.
    public static let handoverRetryInterval: TimeInterval = 5 * 60

    public static func handoverDecision(
        launchSource: TinyBuddyResidencyRecord.LaunchSource,
        agentStatus: TinyBuddyResidentAgentStatus,
        lastHandoverAt: Date?,
        now: Date,
        retryInterval: TimeInterval = handoverRetryInterval
    ) -> HandoverDecision {
        guard launchSource != .agent else { return .runUnderAgent }
        guard agentStatus == .enabled else {
            return .runUnsupervised(reason: "agent-not-enabled")
        }
        if let lastHandoverAt,
           now.timeIntervalSince(lastHandoverAt) < max(0, retryInterval) {
            return .runUnsupervised(reason: "handover-recently-attempted")
        }
        return .handOverToAgent
    }

    // MARK: - Launch source

    /// Where this process came from. launchd sets `XPC_SERVICE_NAME` to the job
    /// label for a job it started — including the login-time `RunAtLoad` spawn
    /// — while LaunchServices launches carry
    /// `application.<bundle-id>.<uuid>`. A parent of pid 1 is *not* a signal:
    /// LaunchServices launches are also parented by launchd.
    public static func launchSource(
        xpcServiceName: String?
    ) -> TinyBuddyResidencyRecord.LaunchSource {
        guard let xpcServiceName, !xpcServiceName.isEmpty else { return .unknown }
        return xpcServiceName == label ? .agent : .user
    }
}
