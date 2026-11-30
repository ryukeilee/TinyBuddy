import Foundation
import OSLog
import ServiceManagement
import TinyBuddyCore

/// Gated access to the embedded resident LaunchAgent.
///
/// Every registration goes through here so the install-path rule cannot be
/// bypassed by a second caller: a build product in DerivedData never gets a
/// launchd registration, because that job's `BundleProgram` would point at a
/// temporary executable. Unregistration is always allowed — removing a stale
/// or temporary-path registration is exactly what a build-directory launch
/// and an upgrade need.
struct TinyBuddyResidentAgentGate: Sendable {
    enum GateError: Error, Equatable {
        /// The bundle is not in the install directory, so registering would
        /// create a job pointing at a temporary path.
        case notInstalled
        case plistMissing
    }

    var status: @Sendable () -> TinyBuddyResidentAgentStatus
    var register: @Sendable () throws -> Void
    var unregister: @Sendable () throws -> Void
    /// The bundle this gate acts for. Recorded so a later launch can detect a
    /// registration that still points at a previous install location.
    var bundlePath: @Sendable () -> String
    var installDirectory: @Sendable () -> String

    func isInstalledBundle() -> Bool {
        TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
            bundlePath(),
            installDirectory: installDirectory()
        )
    }
}

extension TinyBuddyResidentAgentGate {
    /// Production gate over `SMAppService.agent(plistName:)`.
    static func live(
        bundle: Bundle = .main,
        installDirectory: String = TinyBuddyResidentAgentPolicy.defaultInstallDirectory
    ) -> TinyBuddyResidentAgentGate {
        // Capture only value types so the gate stays `Sendable`; the
        // `SMAppService` wrapper is cheap and rebuilt per call.
        let bundlePath = bundle.bundlePath
        let hasEmbeddedPlist = embeddedPlistURL(bundle: bundle) != nil
        let installDirectory = installDirectory

        return TinyBuddyResidentAgentGate(
            status: {
                guard hasEmbeddedPlist else { return .unavailable }
                return map(
                    SMAppService.agent(
                        plistName: TinyBuddyResidentAgentPolicy.plistName
                    ).status
                )
            },
            register: {
                guard hasEmbeddedPlist else { throw GateError.plistMissing }
                guard TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
                    bundlePath,
                    installDirectory: installDirectory
                ) else {
                    throw GateError.notInstalled
                }
                try SMAppService.agent(
                    plistName: TinyBuddyResidentAgentPolicy.plistName
                ).register()
            },
            unregister: {
                // Nothing can be registered when the service could not be
                // built, so removal is already done. A build product must still
                // be able to clear a stale registration, so this is not gated.
                guard hasEmbeddedPlist else { return }
                try SMAppService.agent(
                    plistName: TinyBuddyResidentAgentPolicy.plistName
                ).unregister()
            },
            bundlePath: { bundlePath },
            installDirectory: { installDirectory }
        )
    }

    static func embeddedPlistURL(bundle: Bundle) -> URL? {
        guard bundle.bundleURL.pathExtension == "app" else { return nil }
        let url = bundle.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent(TinyBuddyResidentAgentPolicy.plistName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func map(_ status: SMAppService.Status) -> TinyBuddyResidentAgentStatus {
        switch status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .error
        }
    }
}

/// Holds the process-level assertions that make residency real: App Nap and
/// automatic/sudden termination are suppressed while a token is held, and
/// released on the termination path so a quit is not fought by the runtime.
///
/// This deliberately never requests an idle-system-sleep assertion: residency
/// must not keep the Mac awake.
@MainActor
final class TinyBuddyResidentActivityHandle {
    typealias BeginActivity = @Sendable (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    typealias EndActivity = @Sendable (NSObjectProtocol) -> Void
    typealias SetAutomaticTermination = @Sendable (Bool, String) -> Void
    typealias SetSuddenTermination = @Sendable (Bool) -> Void

    private let beginActivity: BeginActivity
    private let endActivity: EndActivity
    private let setAutomaticTermination: SetAutomaticTermination
    private let setSuddenTermination: SetSuddenTermination

    private(set) var activityToken: NSObjectProtocol?
    private(set) var isHolding = false

    nonisolated static let activityReason = "TinyBuddy residency: keep refresh and day-boundary timers on schedule"
    nonisolated static let automaticTerminationReason = "TinyBuddy residency: exit only when the user quits"

    init(
        beginActivity: @escaping BeginActivity = {
            ProcessInfo.processInfo.beginActivity(options: $0, reason: $1)
        },
        endActivity: @escaping EndActivity = {
            ProcessInfo.processInfo.endActivity($0)
        },
        setAutomaticTermination: @escaping SetAutomaticTermination = { disabled, reason in
            // `ProcessInfo` owns these counters; `NSApplication` does not expose
            // them. Disabling them is the explicit intent that pairs with the
            // `beginActivity` options below.
            if disabled {
                ProcessInfo.processInfo.disableAutomaticTermination(reason)
            } else {
                ProcessInfo.processInfo.enableAutomaticTermination(reason)
            }
        },
        setSuddenTermination: @escaping SetSuddenTermination = { disabled in
            if disabled {
                ProcessInfo.processInfo.disableSuddenTermination()
            } else {
                ProcessInfo.processInfo.enableSuddenTermination()
            }
        }
    ) {
        self.beginActivity = beginActivity
        self.endActivity = endActivity
        self.setAutomaticTermination = setAutomaticTermination
        self.setSuddenTermination = setSuddenTermination
    }

    /// Idempotent: repeated calls (reopen, activation) must not stack tokens.
    func begin() {
        guard !isHolding else { return }
        isHolding = true
        setAutomaticTermination(true, Self.automaticTerminationReason)
        setSuddenTermination(true)
        activityToken = beginActivity(
            [.background, .automaticTerminationDisabled, .suddenTerminationDisabled],
            Self.activityReason
        )
    }

    /// Idempotent and safe to call from the termination path.
    func end() {
        guard isHolding else { return }
        isHolding = false
        if let activityToken {
            endActivity(activityToken)
        }
        activityToken = nil
        setSuddenTermination(false)
        setAutomaticTermination(false, Self.automaticTerminationReason)
    }
}

/// Owns the resident data source: the launchd registration, the versioned
/// residency record, the restart-loop guard, and the heartbeat that lets the
/// Widget and diagnostics explain themselves.
///
/// The controller never writes the combined snapshot. The app stays the only
/// writer; residency only guarantees the app keeps running.
@MainActor
final class TinyBuddyResidentAgentController {
    nonisolated static let label = TinyBuddyResidentAgentPolicy.label

    /// Stable, redacted log channel. `log show --predicate 'subsystem ==
    /// "local.tinybuddy" AND category == "Residency"'` is the acceptance probe.
    nonisolated static let logger = Logger(
        subsystem: "local.tinybuddy",
        category: "Residency"
    )

    nonisolated static let heartbeatInterval: TimeInterval = 60

    enum RegistrationOutcome: Equatable {
        case registered
        case alreadyEnabled
        case repaired
        case awaitingApproval
        case unregistered
        case unregisteredBuildProduct
        case skippedIntentDisabled
        case unavailable
        case failed
    }

    enum LaunchDisposition: Equatable {
        /// Continue starting up normally.
        case proceed(launchCountInWindow: Int)
        /// Too many launches inside the guard window: record the block and stop
        /// the loop instead of starting up again.
        case haltCrashLoop(launchCountInWindow: Int)
    }

    private let gate: TinyBuddyResidentAgentGate
    private let recordStore: TinyBuddyResidencyRecordStore
    private let snapshotProvider: () -> (dayIdentifier: String, revision: Int64)?
    private let now: () -> Date
    private let notificationCenter: NotificationCenter
    private let unregisterMainAppLoginItem: () throws -> Void
    private let mainAppLoginItemStatus: () -> TinyBuddyResidentAgentStatus
    private let launchdControlProbe: () -> Bool
    private let launchdTakeover: () -> Bool
    private let logger: Logger

    private(set) var record: TinyBuddyResidencyRecord?
    private var heartbeatTimer: Timer?
    private var boundaryObserver: NSObjectProtocol?

    init(
        gate: TinyBuddyResidentAgentGate,
        recordStore: TinyBuddyResidencyRecordStore = TinyBuddyResidencyRecordStore(),
        snapshotProvider: @escaping () -> (dayIdentifier: String, revision: Int64)? = { nil },
        now: @escaping () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default,
        unregisterMainAppLoginItem: @escaping () throws -> Void = {
            try SMAppService.mainApp.unregister()
        },
        mainAppLoginItemStatus: @escaping () -> TinyBuddyResidentAgentStatus = {
            TinyBuddyResidentAgentGate.map(SMAppService.mainApp.status)
        },
        launchdControlProbe: @escaping () -> Bool = {
            TinyBuddyResidentAgentController.probeLaunchdControl()
        },
        launchdTakeover: @escaping () -> Bool = {
            TinyBuddyResidentAgentController.kickstartResidentJob()
        },
        logger: Logger = TinyBuddyResidentAgentController.logger
    ) {
        self.gate = gate
        self.recordStore = recordStore
        self.snapshotProvider = snapshotProvider
        self.now = now
        self.notificationCenter = notificationCenter
        self.unregisterMainAppLoginItem = unregisterMainAppLoginItem
        self.mainAppLoginItemStatus = mainAppLoginItemStatus
        self.launchdControlProbe = launchdControlProbe
        self.launchdTakeover = launchdTakeover
        self.logger = logger
    }

    // MARK: - Launch

    /// Records the launch and applies the restart-loop guard in one step, so a
    /// crash loop is stopped by the launch that would exceed the budget.
    @discardableResult
    func prepareLaunch(
        launchSource: TinyBuddyResidencyRecord.LaunchSource
    ) -> LaunchDisposition {
        let timestamp = now()
        // Inherit the previous record's bookkeeping that this launch does not
        // re-derive. `lastHandoverAt` in particular must survive: it is what
        // bounds the supervision handover to one attempt per retry interval.
        let previousRecord = recordStore.loadRecord()
        let previous = previousRecord?.recentLaunchTimestamps ?? []
        let decision = TinyBuddyResidentAgentPolicy.restartGuardDecision(
            previousLaunchTimestamps: previous,
            now: timestamp
        )

        var merged = TinyBuddyResidentAgentPolicy.prunedLaunchTimestamps(
            previous + [timestamp],
            now: timestamp
        )
        // Keep the persisted list bounded even if an operator ships a huge
        // limit later; the guard only ever needs `launchLimit` entries.
        merged = Array(merged.suffix(max(1, TinyBuddyResidentAgentPolicy.restartGuardLaunchLimit)))

        var fresh = TinyBuddyResidencyRecord(
            instanceRole: .primary,
            launchedAt: timestamp,
            launchSource: launchSource,
            lastHeartbeatAt: timestamp,
            lastBoundaryCheckAt: previousRecord?.lastBoundaryCheckAt,
            agentRegistration: .init(status: gate.status()),
            // Not the running bundle path: `registeredBundlePath` is what the
            // launchd job was registered with. Overwriting it here would erase
            // the only evidence that an upgrade moved the bundle, making the
            // repair branch below unreachable.
            registeredBundlePath: previousRecord?.registeredBundlePath,
            launchCountInWindow: 1,
            recentLaunchTimestamps: merged,
            lastHandoverAt: previousRecord?.lastHandoverAt,
            dataSourceState: .healthy
        )

        switch decision {
        case .proceed(let launchCount):
            fresh.launchCountInWindow = launchCount
            fresh.dataSourceState = .healthy
        case .blocked(let launchCount):
            fresh.launchCountInWindow = launchCount
            fresh.dataSourceState = .blocked
        }

        attachSnapshotIdentity(to: &fresh)
        record = fresh
        recordStore.save(fresh)
        recordStore.flush()

        switch decision {
        case .proceed(let launchCount):
            logger.notice(
                "residency launch source=\(fresh.launchSource.rawValue, privacy: .public) attempts=\(launchCount, privacy: .public) role=primary agent=\(fresh.agentRegistration.rawValue, privacy: .public)"
            )
            return .proceed(launchCountInWindow: launchCount)
        case .blocked(let launchCount):
            logger.error(
                "residency restart guard tripped attempts=\(launchCount, privacy: .public) window=\(Int(TinyBuddyResidentAgentPolicy.restartGuardWindow), privacy: .public)s"
            )
            return .haltCrashLoop(launchCountInWindow: launchCount)
        }
    }

    // MARK: - Registration

    /// Single authority for the launchd registration. A bundle outside the
    /// install directory is actively unregistered; an installed bundle is
    /// registered when the user intent says so and repaired at most once.
    @discardableResult
    func synchronizeRegistration(intentEnabled: Bool) -> RegistrationOutcome {
        let currentStatus = gate.status()
        let currentBundlePath = gate.bundlePath()
        let recordedBundlePath = recordStore.loadRecord()?.registeredBundlePath

        guard gate.isInstalledBundle() else {
            // A build product must never own the job. Removing an existing
            // registration is best-effort: a failure here only means a later
            // installed launch repairs it.
            let hadRegistration = currentStatus == .enabled
                || currentStatus == .requiresApproval
            if hadRegistration {
                do {
                    try gate.unregister()
                    logger.notice("residency unregistered non-installed bundle")
                } catch {
                    logger.error("residency unregister failed for non-installed bundle")
                }
            }
            persistRegistration(
                status: gate.status(),
                bundlePath: nil,
                dataSourceState: .degraded
            )
            return hadRegistration ? .unregisteredBuildProduct : .unregistered
        }

        guard intentEnabled else {
            // The intent is off, so nothing is registered by us: only claim the
            // path when the system still reports an active registration,
            // otherwise the record would assert a job that does not exist.
            persistRegistration(
                status: currentStatus,
                bundlePath: currentStatus == .enabled ? currentBundlePath : nil,
                dataSourceState: currentStatus == .enabled ? .healthy : .degraded
            )
            return .skippedIntentDisabled
        }

        switch currentStatus {
        case .enabled:
            if TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: currentStatus,
                registeredBundlePath: recordedBundlePath,
                currentBundlePath: currentBundlePath
            ) {
                return repair(currentBundlePath: currentBundlePath)
            }
            persistRegistration(
                status: .enabled,
                bundlePath: currentBundlePath,
                dataSourceState: .healthy
            )
            logger.notice(
                "residency agent registered label=\(Self.label, privacy: .public) path=\(currentBundlePath, privacy: .public)"
            )
            return .alreadyEnabled
        case .requiresApproval:
            persistRegistration(
                status: .requiresApproval,
                bundlePath: currentBundlePath,
                dataSourceState: .degraded
            )
            logger.notice("residency agent awaiting approval label=\(Self.label, privacy: .public)")
            return .awaitingApproval
        case .notRegistered, .notFound, .error, .unavailable:
            return repair(currentBundlePath: currentBundlePath)
        }
    }

    /// One unregister+register attempt, never retried in-process. A stale
    /// registration from a replaced installation can make `register()` fail,
    /// so a failing cleanup is logged and ignored rather than fatal.
    private func repair(currentBundlePath: String) -> RegistrationOutcome {
        do {
            try? gate.unregister()
            try gate.register()
        } catch TinyBuddyResidentAgentGate.GateError.plistMissing {
            persistRegistration(status: .unavailable, bundlePath: nil, dataSourceState: .degraded)
            logger.error("residency agent unavailable reason=plist-missing")
            return .unavailable
        } catch TinyBuddyResidentAgentGate.GateError.notInstalled {
            persistRegistration(status: gate.status(), bundlePath: nil, dataSourceState: .degraded)
            logger.error("residency agent registration refused reason=not-installed")
            return .failed
        } catch {
            persistRegistration(status: .error, bundlePath: nil, dataSourceState: .degraded)
            logger.error("residency agent registration failed")
            return .failed
        }

        let repairedStatus = gate.status()
        persistRegistration(
            status: repairedStatus,
            bundlePath: currentBundlePath,
            dataSourceState: repairedStatus == .enabled ? .healthy : .degraded
        )
        logger.notice(
            "residency agent registered label=\(Self.label, privacy: .public) path=\(currentBundlePath, privacy: .public) repaired=true"
        )
        return repairedStatus == .enabled ? .repaired : .awaitingApproval
    }

    /// The pre-`SMAppService.agent` build registered the main application as a
    /// login item. Leaving it in place would let two mechanisms start the app
    /// at login, and the loser would exit as a secondary — ending the session
    /// that launchd thinks it is supervising. One-shot, best-effort.
    func migrateMainAppLoginItemIfNeeded() {
        // Only retire the legacy mechanism once the new one is confirmed: a
        // failed or approval-pending agent registration must not leave the user
        // with no start-at-login path at all.
        guard gate.status() == .enabled else { return }
        let status = mainAppLoginItemStatus()
        guard status == .enabled || status == .requiresApproval else { return }
        do {
            try unregisterMainAppLoginItem()
            logger.notice("residency migrated legacy mainApp login item to agent")
        } catch {
            logger.error("residency legacy mainApp login item removal failed")
        }
    }

    // MARK: - Heartbeat and boundary checkpoints

    /// Starts the periodic heartbeat and the day-boundary checkpoint. Both only
    /// update the residency record; they never read Git or write the snapshot.
    func startHeartbeatObservers() {
        guard heartbeatTimer == nil else { return }
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.heartbeatInterval,
            repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recordHeartbeat()
            }
        }
        timer.tolerance = Self.heartbeatInterval / 4
        heartbeatTimer = timer

        boundaryObserver = notificationCenter.addObserver(
            forName: .tinyBuddyTimeEnvironmentDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recordBoundaryCheck()
            }
        }
    }

    func stopHeartbeatObservers() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        if let boundaryObserver {
            notificationCenter.removeObserver(boundaryObserver)
        }
        boundaryObserver = nil
    }

    /// `2×heartbeat` is the tolerance the acceptance probe uses, so the stamp
    /// must move on every tick even when nothing else changed.
    func recordHeartbeat() {
        guard var current = recordStore.loadRecord() ?? record else { return }
        let timestamp = now()
        current.lastHeartbeatAt = timestamp
        attachSnapshotIdentity(to: &current)
        record = current
        recordStore.save(current)
        logger.notice(
            "residency heartbeat day=\(current.lastCommittedDayIdentifier ?? "none", privacy: .public) role=\(current.instanceRole.rawValue, privacy: .public) agent=\(current.agentRegistration.rawValue, privacy: .public) daySnapshot=\(current.lastCommittedDayIdentifier == nil ? "missing" : "committed", privacy: .public)"
        )
    }

    func recordBoundaryCheck() {
        guard var current = recordStore.loadRecord() ?? record else { return }
        let timestamp = now()
        current.lastBoundaryCheckAt = timestamp
        current.lastHeartbeatAt = timestamp
        attachSnapshotIdentity(to: &current)
        record = current
        recordStore.save(current)
        logger.notice(
            "residency boundary check day=\(current.lastCommittedDayIdentifier ?? "none", privacy: .public)"
        )
    }

    // MARK: - Termination

    /// Persists the exit semantics before the process ends. A graceful quit
    /// records `stoppedByUser` and flushes synchronously so the Widget and the
    /// next launch can explain why the data stopped moving.
    func recordTermination(cause: TinyBuddyResidentAgentPolicy.TerminationCause) {
        var current = recordStore.loadRecord() ?? record
        if current == nil {
            current = TinyBuddyResidencyRecord(
                launchedAt: now(),
                launchSource: .unknown
            )
        }
        guard var record = current else { return }
        if let state = TinyBuddyResidentAgentPolicy.recordedDataSourceState(for: cause) {
            record.dataSourceState = state
        }
        if TinyBuddyResidentAgentPolicy.clearsRestartWindow(for: cause) {
            // An intentional exit ends the unexpected-restart sequence, so the
            // guard only ever counts an unbroken crash loop.
            record.recentLaunchTimestamps = []
            record.launchCountInWindow = 0
        }
        if cause == .handover {
            record.lastHandoverAt = now()
        }
        record.agentRegistration = .init(status: gate.status())
        record.lastHeartbeatAt = now()
        attachSnapshotIdentity(to: &record)
        self.record = record
        recordStore.save(record)
        recordStore.flush()
        logger.notice(
            "residency termination cause=\(String(describing: cause), privacy: .public) relaunch=\(String(describing: TinyBuddyResidentAgentPolicy.relaunchExpectation(for: cause)), privacy: .public) state=\(record.dataSourceState.rawValue, privacy: .public)"
        )
    }

    /// Whether this launch should hand supervision back to launchd. The policy
    /// decision is pure; this adds the one environmental gate, because a
    /// sandboxed app may be unable to talk to launchd at all. Without that
    /// channel the handover would terminate the process with nothing to start
    /// it again, so it is probed read-only before a handover is committed.
    func handoverDecision(
        launchSource: TinyBuddyResidencyRecord.LaunchSource
    ) -> TinyBuddyResidentAgentPolicy.HandoverDecision {
        let decision = TinyBuddyResidentAgentPolicy.handoverDecision(
            launchSource: launchSource,
            agentStatus: gate.status(),
            lastHandoverAt: recordStore.loadRecord()?.lastHandoverAt,
            now: now()
        )
        guard case .handOverToAgent = decision else { return decision }
        // A build-directory process must never start the job: `kickstart` would
        // make launchd supervise a temporary executable.
        guard gate.isInstalledBundle() else {
            return .runUnsupervised(reason: "not-installed")
        }
        guard launchdControlIsAvailable() else {
            return .runUnsupervised(reason: "launchctl-unavailable")
        }
        return decision
    }

    /// Read-only probe: can this process reach the user's launchd domain?
    /// `launchctl print` changes nothing, so a denial here is a safe answer.
    func launchdControlIsAvailable() -> Bool {
        launchdControlProbe()
    }

    /// Boots the job so launchd owns a supervised instance. Called from the very
    /// end of the termination path, after ownership was relinquished and every
    /// durable write finished, so the new instance can claim the primary lock
    /// without contending with this one.
    @discardableResult
    func requestLaunchdTakeover() -> Bool {
        let succeeded = launchdTakeover()
        if succeeded {
            logger.notice("residency handover requested launchd takeover")
        } else {
            logger.error("residency handover failed reason=launchctl")
        }
        return succeeded
    }

    /// `launchctl print gui/<uid>/<label>` — read-only, so a sandbox denial is a
    /// safe answer to "can this process reach launchd's user domain?".
    nonisolated static func probeLaunchdControl() -> Bool {
        runLaunchctl(["print", "gui/\(getuid())/\(label)"]) == 0
    }

    /// Starts the job in the current user's GUI domain.
    nonisolated static func kickstartResidentJob() -> Bool {
        runLaunchctl(["kickstart", "gui/\(getuid())/\(label)"]) == 0
    }

    /// Runs `/bin/launchctl` with a bounded wait so termination can never hang
    /// on a wedged helper. Returns nil when the helper could not be run or did
    /// not finish inside `timeout`.
    nonisolated static func runLaunchctl(
        _ arguments: [String],
        timeout: TimeInterval = 3
    ) -> Int32? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        return process.terminationStatus
    }

    // MARK: - Helpers

    private func persistRegistration(
        status: TinyBuddyResidentAgentStatus,
        bundlePath: String?,
        dataSourceState: TinyBuddyResidencyRecord.DataSourceState
    ) {
        var current = recordStore.loadRecord() ?? record
        if current == nil {
            current = TinyBuddyResidencyRecord(
                launchedAt: now(),
                launchSource: .unknown
            )
        }
        guard var record = current else { return }
        record.agentRegistration = .init(status: status)
        record.registeredBundlePath = bundlePath
        // A blocked crash-loop state is a latch: registration bookkeeping must
        // not silently turn it back into "healthy".
        if record.dataSourceState != .blocked {
            record.dataSourceState = dataSourceState
        }
        self.record = record
        recordStore.save(record)
    }

    /// Reads the committed snapshot identity through an injected provider so
    /// residency never opens the snapshot store itself.
    private func attachSnapshotIdentity(to record: inout TinyBuddyResidencyRecord) {
        guard let identity = snapshotProvider() else { return }
        record.lastCommittedDayIdentifier = identity.dayIdentifier
        record.lastCommittedRevision = Int(identity.revision)
    }
}
