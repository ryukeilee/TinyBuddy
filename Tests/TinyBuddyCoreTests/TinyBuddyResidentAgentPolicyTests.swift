import Foundation
import XCTest
@testable import TinyBuddyCore

final class TinyBuddyResidentAgentPolicyTests: XCTestCase {
    // MARK: - Install-path registration scope

    func testInstalledBundleRegisters() {
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath("/Applications/TinyBuddy.app")
        )
    }

    func testInstallDirectoryOverrideIsHonoured() {
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
                "/Users/dev/Applications/TinyBuddy.app",
                installDirectory: "/Users/dev/Applications"
            )
        )
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
                "/Users/dev/Applications/TinyBuddy.app",
                installDirectory: "/Applications"
            )
        )
    }

    func testBuildProductNeverRegisters() {
        // A DerivedData build must not own the job: `BundleProgram` would point
        // at a path that disappears on the next build.
        let derivedData = "/Users/dev/Library/Developer/Xcode/DerivedData/TinyBuddy-abc123/"
            + "Build/Products/Debug/TinyBuddy.app"
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath(derivedData)
        )
    }

    func testNestedOrNonBundlePathsAreNotInstalled() {
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
                "/Applications/TinyBuddy.app/Contents/MacOS"
            )
        )
        // One level deeper than the install directory.
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
                "/Applications/Sub/TinyBuddy.app"
            )
        )
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath("/Applications/TinyBuddy")
        )
        XCTAssertFalse(TinyBuddyResidentAgentPolicy.isInstalledBundlePath(""))
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
                "/Applications/TinyBuddy.app",
                installDirectory: ""
            )
        )
    }

    func testUnnormalizedInstalledPathStillMatches() {
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.isInstalledBundlePath(
                "//Applications/./TinyBuddy.app",
                installDirectory: "/Applications/"
            )
        )
    }

    // MARK: - One-shot registration repair

    func testRepairsOnlyProvablyWrongRegistrations() {
        let bundle = "/Applications/TinyBuddy.app"
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: .notFound,
                registeredBundlePath: bundle,
                currentBundlePath: bundle
            )
        )
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: .error,
                registeredBundlePath: nil,
                currentBundlePath: bundle
            )
        )
        // An upgrade that moved the bundle leaves the job pointing elsewhere.
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: .enabled,
                registeredBundlePath: "/Applications/Old/TinyBuddy.app",
                currentBundlePath: bundle
            )
        )
        // A pending approval is the user's decision, never an automatic repair.
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: .requiresApproval,
                registeredBundlePath: nil,
                currentBundlePath: bundle
            )
        )
        // A healthy registration at the same path is left alone.
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: .enabled,
                registeredBundlePath: bundle,
                currentBundlePath: bundle
            )
        )
        // Nothing recorded yet means nothing can be provably stale.
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: .enabled,
                registeredBundlePath: nil,
                currentBundlePath: bundle
            )
        )
        // The service could not be built at all; retrying in-process is useless.
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.shouldRepairRegistration(
                status: .unavailable,
                registeredBundlePath: nil,
                currentBundlePath: bundle
            )
        )
    }

    func testBundlePathComparisonFollowsRegistryConvention() {
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.sameBundlePath(
                "/Applications/TinyBuddy.app",
                "/Applications/./TinyBuddy.app"
            )
        )
        // The project registry folds case, so a spelling difference must not
        // trigger a needless unregister/register cycle.
        XCTAssertTrue(
            TinyBuddyResidentAgentPolicy.sameBundlePath(
                "/Applications/TinyBuddy.app",
                "/applications/tinybuddy.app"
            )
        )
        XCTAssertFalse(
            TinyBuddyResidentAgentPolicy.sameBundlePath(
                "/Applications/TinyBuddy.app",
                "/Applications/TinyBuddy 2.app"
            )
        )
    }

    // MARK: - Restart-loop circuit breaker

    func testRestartGuardTripsOnThirdLaunchInsideFiveMinutes() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let twoPrior = [now.addingTimeInterval(-120), now.addingTimeInterval(-60)]

        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.restartGuardDecision(
                previousLaunchTimestamps: [now.addingTimeInterval(-60)],
                now: now
            ),
            .proceed(launchCountInWindow: 2)
        )
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.restartGuardDecision(
                previousLaunchTimestamps: twoPrior,
                now: now
            ),
            .blocked(launchCountInWindow: 3)
        )
    }

    func testRestartGuardIgnoresLaunchesOutsideTheWindow() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let stale = (1...5).map { now.addingTimeInterval(-400 - Double($0)) }
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.restartGuardDecision(
                previousLaunchTimestamps: stale,
                now: now
            ),
            .proceed(launchCountInWindow: 1)
        )
    }

    func testRestartGuardIgnoresFutureTimestamps() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // A clock jump must not be able to manufacture an immediate block.
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.restartGuardDecision(
                previousLaunchTimestamps: [now.addingTimeInterval(600)],
                now: now
            ),
            .proceed(launchCountInWindow: 1)
        )
    }

    func testPrunedLaunchTimestampsStayInsideTheWindow() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let kept = TinyBuddyResidentAgentPolicy.prunedLaunchTimestamps(
            [
                now.addingTimeInterval(-30),
                now.addingTimeInterval(-600),
                now.addingTimeInterval(30),
                now,
            ],
            now: now
        )
        XCTAssertEqual(kept, [now.addingTimeInterval(-30), now])
    }

    // MARK: - Exit semantics

    func testGracefulExitIsNeverRevived() {
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.relaunchExpectation(for: .graceful),
            .noRelaunch
        )
        XCTAssertEqual(TinyBuddyResidentAgentPolicy.exitStatus(for: .graceful), 0)
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.recordedDataSourceState(for: .graceful),
            .stoppedByUser
        )
    }

    func testCrashIsRestartedAfterThrottle() {
        for cause in [
            TinyBuddyResidentAgentPolicy.TerminationCause.uncaughtSignal,
            .watchdog,
        ] {
            XCTAssertEqual(
                TinyBuddyResidentAgentPolicy.relaunchExpectation(for: cause),
                .relaunchAfterThrottle
            )
            XCTAssertNotEqual(TinyBuddyResidentAgentPolicy.exitStatus(for: cause), 0)
            XCTAssertNil(TinyBuddyResidentAgentPolicy.recordedDataSourceState(for: cause))
        }
    }

    func testCrashLoopHaltStopsTheLoopAndKeepsTheBlockedEvidence() {
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.relaunchExpectation(for: .crashLoopHalted),
            .noRelaunch
        )
        // Exit 0 so launchd's `SuccessfulExit = false` does not revive the loop.
        XCTAssertEqual(TinyBuddyResidentAgentPolicy.exitStatus(for: .crashLoopHalted), 0)
        // The `blocked` state written by the guard is the only evidence of the
        // halt, so it must not be overwritten with `stoppedByUser`.
        XCTAssertNil(
            TinyBuddyResidentAgentPolicy.recordedDataSourceState(for: .crashLoopHalted)
        )
        // The window is cleared so the next manual launch can try again.
        XCTAssertTrue(TinyBuddyResidentAgentPolicy.clearsRestartWindow(for: .crashLoopHalted))
    }

    func testHandoverExitsCleanlyAndDoesNotClaimAUserQuit() {
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.relaunchExpectation(for: .handover),
            .noRelaunch
        )
        XCTAssertEqual(TinyBuddyResidentAgentPolicy.exitStatus(for: .handover), 0)
        // The app is not stopping, so `stoppedByUser` would be a lie.
        XCTAssertNil(TinyBuddyResidentAgentPolicy.recordedDataSourceState(for: .handover))
        XCTAssertTrue(TinyBuddyResidentAgentPolicy.clearsRestartWindow(for: .handover))
    }

    func testOnlyIntentionalExitsClearTheRestartWindow() {
        XCTAssertTrue(TinyBuddyResidentAgentPolicy.clearsRestartWindow(for: .graceful))
        XCTAssertTrue(TinyBuddyResidentAgentPolicy.clearsRestartWindow(for: .handover))
        XCTAssertFalse(TinyBuddyResidentAgentPolicy.clearsRestartWindow(for: .uncaughtSignal))
        XCTAssertFalse(TinyBuddyResidentAgentPolicy.clearsRestartWindow(for: .watchdog))
    }

    // MARK: - Plist contract

    /// The policy's exit semantics are only meaningful if the shipped job
    /// actually declares them, so the plist is asserted rather than described.
    func testShippedLaunchAgentMatchesThePolicyContract() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistURL = repository.appendingPathComponent(
            "Resources/TinyBuddyApp/LaunchAgents/\(TinyBuddyResidentAgentPolicy.plistName)"
        )
        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        // `SMAppService.agent(plistName:)` requires the plist's Label to match
        // its file name.
        XCTAssertEqual(plist["Label"] as? String, TinyBuddyResidentAgentPolicy.label)
        // Relative to the .app bundle root, so the same plist resolves from
        // DerivedData and /Applications.
        XCTAssertEqual(plist["BundleProgram"] as? String, "Contents/MacOS/TinyBuddy")
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["ThrottleInterval"] as? Int, 10)
        // The whole crash-vs-quit contract: a non-zero exit is revived, exit 0
        // is not.
        let keepAlive = try XCTUnwrap(plist["KeepAlive"] as? [String: Any])
        XCTAssertEqual(keepAlive["SuccessfulExit"] as? Bool, false)
        XCTAssertEqual(keepAlive.count, 1)
        // No polling fallback and no system-sleep prevention.
        XCTAssertNil(plist["StartInterval"])
        XCTAssertNil(plist["StartCalendarInterval"])
        XCTAssertNil(plist["KeepAlive"] as? Bool)
    }

    // MARK: - Launch source

    func testLaunchSourceComesFromTheJobLabel() {
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.launchSource(
                xpcServiceName: TinyBuddyResidentAgentPolicy.label
            ),
            .agent
        )
        // LaunchServices launches carry an `application.` service name and are
        // still parented by launchd, so the parent pid proves nothing.
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.launchSource(
                xpcServiceName: "application.com.ryukeili.TinyBuddy.379048588.BB489D1A"
            ),
            .user
        )
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.launchSource(xpcServiceName: nil),
            .unknown
        )
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.launchSource(xpcServiceName: ""),
            .unknown
        )
    }

    // MARK: - Supervision handover

    func testAgentLaunchedInstanceNeverHandsOver() {
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.handoverDecision(
                launchSource: .agent,
                agentStatus: .enabled,
                lastHandoverAt: nil,
                now: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            .runUnderAgent
        )
    }

    func testUserLaunchHandsOverWhenTheAgentIsEnabled() {
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.handoverDecision(
                launchSource: .user,
                agentStatus: .enabled,
                lastHandoverAt: nil,
                now: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            .handOverToAgent
        )
    }

    func testHandoverNeedsAnEnabledAgent() {
        for status in [
            TinyBuddyResidentAgentStatus.notRegistered,
            .requiresApproval,
            .notFound,
            .error,
            .unavailable,
        ] {
            XCTAssertEqual(
                TinyBuddyResidentAgentPolicy.handoverDecision(
                    launchSource: .user,
                    agentStatus: status,
                    lastHandoverAt: nil,
                    now: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                .runUnsupervised(reason: "agent-not-enabled")
            )
        }
    }

    func testRecentHandoverAttemptBoundsTheLoop() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.handoverDecision(
                launchSource: .user,
                agentStatus: .enabled,
                lastHandoverAt: now.addingTimeInterval(-60),
                now: now
            ),
            .runUnsupervised(reason: "handover-recently-attempted")
        )
        // Past the spacing the handover is attempted again.
        XCTAssertEqual(
            TinyBuddyResidentAgentPolicy.handoverDecision(
                launchSource: .user,
                agentStatus: .enabled,
                lastHandoverAt: now.addingTimeInterval(
                    -TinyBuddyResidentAgentPolicy.handoverRetryInterval - 1
                ),
                now: now
            ),
            .handOverToAgent
        )
    }
}
