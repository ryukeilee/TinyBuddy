import Foundation
import XCTest
@testable import TinyBuddy
@testable import TinyBuddyCore

/// Injection-only coverage for the resident agent controller.
///
/// No test touches `SMAppService`, launchd, `ProcessInfo.beginActivity`, or the
/// real app-group domain: the gate, the record store, the clock, and the
/// snapshot provider are all fakes.
@MainActor
final class TinyBuddyResidentAgentRegistrationTests: XCTestCase {
    private enum TestError: Error {
        case denied
    }

    /// Stateful fake gate. Records every call so a test can assert that a
    /// registration was attempted exactly once.
    private final class FakeGate: @unchecked Sendable {
        var status: TinyBuddyResidentAgentStatus
        var bundlePath: String
        var installDirectory: String
        var registerCallCount = 0
        var unregisterCallCount = 0
        var registerError: Error?

        init(
            status: TinyBuddyResidentAgentStatus = .notRegistered,
            bundlePath: String = "/Applications/TinyBuddy.app",
            installDirectory: String = "/Applications"
        ) {
            self.status = status
            self.bundlePath = bundlePath
            self.installDirectory = installDirectory
        }

        func makeGate() -> TinyBuddyResidentAgentGate {
            TinyBuddyResidentAgentGate(
                status: { [self] in status },
                register: { [self] in
                    registerCallCount += 1
                    if let registerError { throw registerError }
                    status = .enabled
                },
                unregister: { [self] in
                    unregisterCallCount += 1
                    status = .notRegistered
                },
                bundlePath: { [self] in bundlePath },
                installDirectory: { [self] in installDirectory }
            )
        }
    }

    private final class FakeMainApp: @unchecked Sendable {
        var status: TinyBuddyResidentAgentStatus = .notRegistered
        var unregisterCallCount = 0
        var unregisterError: Error?
    }

    private struct Context {
        let gate: FakeGate
        let mainApp: FakeMainApp
        let store: TinyBuddyResidencyRecordStore
        let defaults: UserDefaults
        let suiteName: String
        let controller: TinyBuddyResidentAgentController
        let clock: TestClock
    }

    private final class TestClock: @unchecked Sendable {
        var now: Date
        init(now: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.now = now
        }
        func advance(_ interval: TimeInterval) {
            now = now.addingTimeInterval(interval)
        }
    }

    private func makeContext(
        status: TinyBuddyResidentAgentStatus = .notRegistered,
        bundlePath: String = "/Applications/TinyBuddy.app",
        installDirectory: String = "/Applications",
        mainAppStatus: TinyBuddyResidentAgentStatus = .notRegistered,
        snapshot: (dayIdentifier: String, revision: Int64)? = ("2026-11-30", 41),
        launchdControlAvailable: Bool = true
    ) throws -> Context {
        let suiteName = "TinyBuddyResidentAgentRegistrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let gate = FakeGate(
            status: status,
            bundlePath: bundlePath,
            installDirectory: installDirectory
        )
        let mainApp = FakeMainApp()
        mainApp.status = mainAppStatus
        let clock = TestClock()
        let controller = TinyBuddyResidentAgentController(
            gate: gate.makeGate(),
            recordStore: TinyBuddyResidencyRecordStore(userDefaults: defaults),
            snapshotProvider: { snapshot },
            now: { clock.now },
            notificationCenter: NotificationCenter(),
            unregisterMainAppLoginItem: { [mainApp] in
                mainApp.unregisterCallCount += 1
                if let error = mainApp.unregisterError { throw error }
                mainApp.status = .notRegistered
            },
            mainAppLoginItemStatus: { [mainApp] in mainApp.status },
            launchdControlProbe: { launchdControlAvailable },
            launchdTakeover: { true }
        )
        return Context(
            gate: gate,
            mainApp: mainApp,
            store: TinyBuddyResidencyRecordStore(userDefaults: defaults),
            defaults: defaults,
            suiteName: suiteName,
            controller: controller,
            clock: clock
        )
    }

    private func tearDown(_ context: Context) {
        context.defaults.removePersistentDomain(forName: context.suiteName)
    }

    // MARK: - Install-path gating

    func testInstalledBundleRegistersTheAgent() throws {
        let context = try makeContext()
        defer { tearDown(context) }

        let outcome = context.controller.synchronizeRegistration(intentEnabled: true)

        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(context.gate.registerCallCount, 1)
        XCTAssertEqual(context.gate.status, .enabled)
        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.agentRegistration, .enabled)
        XCTAssertEqual(record.registeredBundlePath, "/Applications/TinyBuddy.app")
        XCTAssertEqual(record.dataSourceState, .healthy)
    }

    func testBuildProductUnregistersInsteadOfRegistering() throws {
        let context = try makeContext(
            status: .enabled,
            bundlePath: "/Users/dev/DerivedData/Build/Products/Debug/TinyBuddy.app"
        )
        defer { tearDown(context) }

        let outcome = context.controller.synchronizeRegistration(intentEnabled: true)

        XCTAssertEqual(outcome, .unregisteredBuildProduct)
        XCTAssertEqual(context.gate.registerCallCount, 0)
        XCTAssertEqual(context.gate.unregisterCallCount, 1)
        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertNil(record.registeredBundlePath)
        XCTAssertEqual(record.dataSourceState, .degraded)
    }

    func testBuildProductWithNoRegistrationDoesNothing() throws {
        let context = try makeContext(
            status: .notRegistered,
            bundlePath: "/Users/dev/DerivedData/Build/Products/Debug/TinyBuddy.app"
        )
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.synchronizeRegistration(intentEnabled: true),
            .unregistered
        )
        XCTAssertEqual(context.gate.registerCallCount, 0)
        XCTAssertEqual(context.gate.unregisterCallCount, 0)
    }

    func testDisabledIntentNeverRegisters() throws {
        let context = try makeContext()
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.synchronizeRegistration(intentEnabled: false),
            .skippedIntentDisabled
        )
        XCTAssertEqual(context.gate.registerCallCount, 0)
    }

    // MARK: - One-shot repair

    func testHealthyRegistrationIsNotRepaired() throws {
        let context = try makeContext(status: .enabled)
        defer { tearDown(context) }
        // Seed the record so the registered path matches the running bundle.
        _ = context.controller.prepareLaunch(launchSource: .agent)

        let outcome = context.controller.synchronizeRegistration(intentEnabled: true)

        XCTAssertEqual(outcome, .alreadyEnabled)
        XCTAssertEqual(context.gate.registerCallCount, 0)
        XCTAssertEqual(context.gate.unregisterCallCount, 0)
    }

    func testMovedInstallIsRepairedExactlyOnce() throws {
        let context = try makeContext(
            status: .enabled,
            bundlePath: "/Volumes/Old/TinyBuddy.app",
            installDirectory: "/Volumes/Old"
        )
        defer { tearDown(context) }
        // Real production sequence: the app launched from the old location, so
        // its record carries that path.
        _ = context.controller.prepareLaunch(launchSource: .agent)
        XCTAssertEqual(
            context.controller.synchronizeRegistration(intentEnabled: true),
            .alreadyEnabled
        )
        XCTAssertEqual(
            context.store.loadRecord()?.registeredBundlePath,
            "/Volumes/Old/TinyBuddy.app"
        )

        // The bundle is now installed at the canonical location.
        context.gate.bundlePath = "/Applications/TinyBuddy.app"
        context.gate.installDirectory = "/Applications"
        context.gate.status = .enabled

        let outcome = context.controller.synchronizeRegistration(intentEnabled: true)

        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(context.gate.unregisterCallCount, 1)
        XCTAssertEqual(context.gate.registerCallCount, 1)
        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.registeredBundlePath, "/Applications/TinyBuddy.app")
    }

    func testApprovalPendingIsReportedWithoutRepairing() throws {
        let context = try makeContext(status: .requiresApproval)
        defer { tearDown(context) }

        let outcome = context.controller.synchronizeRegistration(intentEnabled: true)

        XCTAssertEqual(outcome, .awaitingApproval)
        XCTAssertEqual(context.gate.registerCallCount, 0)
        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.agentRegistration, .requiresApproval)
        XCTAssertEqual(record.dataSourceState, .degraded)
    }

    func testRegistrationFailureIsRecordedNotRetried() throws {
        let context = try makeContext(status: .notFound)
        defer { tearDown(context) }
        context.gate.registerError = TestError.denied

        let outcome = context.controller.synchronizeRegistration(intentEnabled: true)

        XCTAssertEqual(outcome, .failed)
        // One unregister+register attempt, never a loop.
        XCTAssertEqual(context.gate.registerCallCount, 1)
        XCTAssertEqual(context.gate.unregisterCallCount, 1)
        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.agentRegistration, .error)
        XCTAssertEqual(record.dataSourceState, .degraded)
    }

    func testMissingPlistDegradesToUnavailable() throws {
        let context = try makeContext(status: .notFound)
        defer { tearDown(context) }
        context.gate.registerError = TinyBuddyResidentAgentGate.GateError.plistMissing

        XCTAssertEqual(
            context.controller.synchronizeRegistration(intentEnabled: true),
            .unavailable
        )
        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.agentRegistration, .unavailable)
    }

    // MARK: - Legacy login item migration

    func testMigratesLegacyMainAppLoginItemOnce() throws {
        let context = try makeContext(status: .enabled, mainAppStatus: .enabled)
        defer { tearDown(context) }

        context.controller.migrateMainAppLoginItemIfNeeded()
        context.controller.migrateMainAppLoginItemIfNeeded()

        // The second call sees the cleared status and does nothing.
        XCTAssertEqual(context.mainApp.unregisterCallCount, 1)
    }

    func testMigrationIsSkippedWhenTheLegacyItemIsAlreadyGone() throws {
        let context = try makeContext(mainAppStatus: .notRegistered)
        defer { tearDown(context) }

        context.controller.migrateMainAppLoginItemIfNeeded()

        XCTAssertEqual(context.mainApp.unregisterCallCount, 0)
    }

    // MARK: - Launch bookkeeping and restart guard

    func testLaunchRecordsSourceAndSnapshotIdentity() throws {
        let context = try makeContext()
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .agent),
            .proceed(launchCountInWindow: 1)
        )

        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.launchSource, .agent)
        XCTAssertEqual(record.instanceRole, .primary)
        XCTAssertEqual(record.launchedAt, context.clock.now)
        XCTAssertEqual(record.lastCommittedDayIdentifier, "2026-11-30")
        XCTAssertEqual(record.lastCommittedRevision, 41)
        XCTAssertEqual(record.dataSourceState, .healthy)
    }

    func testThirdUnexpectedLaunchInsideTheWindowHaltsTheLoop() throws {
        let context = try makeContext()
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .agent),
            .proceed(launchCountInWindow: 1)
        )
        context.clock.advance(60)
        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .agent),
            .proceed(launchCountInWindow: 2)
        )
        context.clock.advance(60)
        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .agent),
            .haltCrashLoop(launchCountInWindow: 3)
        )

        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.dataSourceState, .blocked)
    }

    func testGracefulExitClearsTheRestartWindow() throws {
        let context = try makeContext()
        defer { tearDown(context) }

        _ = context.controller.prepareLaunch(launchSource: .user)
        context.clock.advance(30)
        _ = context.controller.prepareLaunch(launchSource: .user)
        context.controller.recordTermination(cause: .graceful)

        // An install script that terminates and relaunches twice is not a crash
        // loop: the intentional exit resets the sequence.
        context.clock.advance(30)
        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .user),
            .proceed(launchCountInWindow: 1)
        )
    }

    func testTerminationRecordsExitSemantics() throws {
        let context = try makeContext(status: .enabled)
        defer { tearDown(context) }
        _ = context.controller.prepareLaunch(launchSource: .agent)

        context.controller.recordTermination(cause: .graceful)

        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.dataSourceState, .stoppedByUser)
        XCTAssertEqual(record.agentRegistration, .enabled)
    }

    func testHandoverTerminationRecordsTheAttemptWithoutClaimingAUserQuit() throws {
        let context = try makeContext(status: .enabled)
        defer { tearDown(context) }
        _ = context.controller.prepareLaunch(launchSource: .user)

        context.controller.recordTermination(cause: .handover)

        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.lastHandoverAt, context.clock.now)
        XCTAssertEqual(record.dataSourceState, .healthy)
        // And the handover is not retried inside the spacing window.
        XCTAssertEqual(
            context.controller.handoverDecision(launchSource: .user),
            .runUnsupervised(reason: "handover-recently-attempted")
        )
    }

    /// The spacing bound only exists if the next launch keeps it. `prepareLaunch`
    /// rewrites the record, so it must carry `lastHandoverAt` forward — otherwise
    /// a launch that cannot recognise itself as the job's child (a missing or
    /// reshaped `XPC_SERVICE_NAME`) hands over forever, and each handover clears
    /// the restart window so the crash-loop guard cannot stop it either.
    func testHandoverSpacingSurvivesTheNextLaunch() throws {
        let context = try makeContext(status: .enabled)
        defer { tearDown(context) }
        _ = context.controller.prepareLaunch(launchSource: .user)
        context.controller.recordTermination(cause: .handover)

        // The launchd-spawned instance comes up, but reports no launch source.
        context.clock.advance(5)
        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .unknown),
            .proceed(launchCountInWindow: 1)
        )
        XCTAssertEqual(
            context.controller.handoverDecision(launchSource: .unknown),
            .runUnsupervised(reason: "handover-recently-attempted")
        )

        // Past the spacing it is allowed again.
        context.clock.advance(TinyBuddyResidentAgentPolicy.handoverRetryInterval)
        XCTAssertEqual(
            context.controller.handoverDecision(launchSource: .unknown),
            .handOverToAgent
        )
    }

    /// A halted crash loop must keep the `blocked` state on disk; recording it as
    /// a user quit would both lie and destroy the only evidence of the halt.
    func testCrashLoopHaltKeepsTheBlockedState() throws {
        let context = try makeContext(status: .enabled)
        defer { tearDown(context) }

        _ = context.controller.prepareLaunch(launchSource: .agent)
        context.clock.advance(60)
        _ = context.controller.prepareLaunch(launchSource: .agent)
        context.clock.advance(60)
        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .agent),
            .haltCrashLoop(launchCountInWindow: 3)
        )

        context.controller.recordTermination(cause: .crashLoopHalted)

        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.dataSourceState, .blocked)
        // The window is cleared so the next manual launch can recover.
        XCTAssertTrue(record.recentLaunchTimestamps.isEmpty)
        XCTAssertEqual(
            context.controller.prepareLaunch(launchSource: .user),
            .proceed(launchCountInWindow: 1)
        )
    }

    /// Migration only retires the legacy login item once the agent is enabled.
    func testMigrationWaitsForAnEnabledAgent() throws {
        let context = try makeContext(
            status: .requiresApproval,
            mainAppStatus: .enabled
        )
        defer { tearDown(context) }

        context.controller.migrateMainAppLoginItemIfNeeded()

        XCTAssertEqual(context.mainApp.unregisterCallCount, 0)

        context.gate.status = .enabled
        context.controller.migrateMainAppLoginItemIfNeeded()

        XCTAssertEqual(context.mainApp.unregisterCallCount, 1)
    }

    // MARK: - Supervision handover

    func testUserLaunchUnderAnEnabledAgentDecidesToHandOver() throws {
        let context = try makeContext(status: .enabled)
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.handoverDecision(launchSource: .user),
            .handOverToAgent
        )
    }

    func testAgentLaunchNeverHandsOver() throws {
        let context = try makeContext(status: .enabled)
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.handoverDecision(launchSource: .agent),
            .runUnderAgent
        )
    }

    func testBuildProductNeverHandsOverToLaunchd() throws {
        let context = try makeContext(
            status: .enabled,
            bundlePath: "/Users/dev/DerivedData/Build/Products/Debug/TinyBuddy.app"
        )
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.handoverDecision(launchSource: .user),
            .runUnsupervised(reason: "not-installed")
        )
    }

    func testHandoverIsRefusedWhenLaunchctlIsUnreachable() throws {
        // A sandboxed app can be denied launchd's domain; terminating with
        // nothing able to start the app again would be worse than staying up.
        let context = try makeContext(status: .enabled, launchdControlAvailable: false)
        defer { tearDown(context) }

        XCTAssertEqual(
            context.controller.handoverDecision(launchSource: .user),
            .runUnsupervised(reason: "launchctl-unavailable")
        )
    }

    // MARK: - Heartbeat and boundary checkpoints

    func testHeartbeatAdvancesTheStampAndSnapshotIdentity() throws {
        let context = try makeContext(snapshot: ("2026-11-30", 7))
        defer { tearDown(context) }
        _ = context.controller.prepareLaunch(launchSource: .agent)

        context.clock.advance(60)
        context.controller.recordHeartbeat()

        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.lastHeartbeatAt, context.clock.now)
        XCTAssertEqual(record.lastCommittedRevision, 7)
    }

    func testHeartbeatWithoutARecordIsANoOp() throws {
        let context = try makeContext()
        defer { tearDown(context) }

        context.controller.recordHeartbeat()

        XCTAssertEqual(context.store.load(), .empty)
    }

    func testBoundaryCheckStampsTheCheckpoint() throws {
        let context = try makeContext()
        defer { tearDown(context) }
        _ = context.controller.prepareLaunch(launchSource: .agent)

        context.clock.advance(120)
        context.controller.recordBoundaryCheck()

        let record = try XCTUnwrap(context.store.loadRecord())
        XCTAssertEqual(record.lastBoundaryCheckAt, context.clock.now)
        XCTAssertEqual(record.lastHeartbeatAt, context.clock.now)
    }

    // MARK: - Activity handle

    func testActivityHandleBeginsOnceAndEndsOnce() {
        final class Counters: @unchecked Sendable {
            var begins = 0
            var ends = 0
            var automaticTerminationFlags: [Bool] = []
            var suddenTerminationFlags: [Bool] = []
            var options: ProcessInfo.ActivityOptions = []
        }
        let counters = Counters()
        let handle = TinyBuddyResidentActivityHandle(
            beginActivity: { options, _ in
                counters.begins += 1
                counters.options = options
                return NSObject()
            },
            endActivity: { _ in counters.ends += 1 },
            setAutomaticTermination: { disabled, _ in
                counters.automaticTerminationFlags.append(disabled)
            },
            setSuddenTermination: { disabled in
                counters.suddenTerminationFlags.append(disabled)
            }
        )

        handle.begin()
        handle.begin()
        XCTAssertEqual(counters.begins, 1)
        XCTAssertEqual(counters.automaticTerminationFlags, [true])
        XCTAssertEqual(counters.suddenTerminationFlags, [true])
        XCTAssertTrue(handle.isHolding)
        // Residency must never keep the Mac awake.
        XCTAssertTrue(counters.options.contains(.background))
        XCTAssertTrue(counters.options.contains(.automaticTerminationDisabled))
        XCTAssertTrue(counters.options.contains(.suddenTerminationDisabled))
        XCTAssertFalse(counters.options.contains(.idleSystemSleepDisabled))

        handle.end()
        handle.end()
        XCTAssertEqual(counters.ends, 1)
        XCTAssertEqual(counters.automaticTerminationFlags, [true, false])
        XCTAssertEqual(counters.suddenTerminationFlags, [true, false])
        XCTAssertFalse(handle.isHolding)
    }
}
