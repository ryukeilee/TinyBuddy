import Foundation
import XCTest
@testable import TinyBuddyCore

final class TinyBuddyLaunchPresentationPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testUserLaunchPresentsWithoutAnyHandoverHistory() {
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .user,
                previousLastHandoverAt: nil,
                now: now
            )
        )
    }

    func testAgentLoginLaunchStaysHidden() {
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: nil,
                now: now
            )
        )
    }

    func testAgentRestartWithStaleHandoverStaysHidden() {
        // A midnight crash restart (or a later login) has at most an old
        // handover stamp from an earlier session; it must not present.
        let stale = now.addingTimeInterval(-86_400)
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: stale,
                now: now
            )
        )
    }

    func testAgentSuccessorOfUserHandoverPresents() {
        // The user launched the app, it handed supervision to launchd and
        // exited; this agent instance is that same user request relaunched.
        let fresh = now.addingTimeInterval(-5)
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: fresh,
                now: now
            )
        )
        let boundary = now.addingTimeInterval(
            -TinyBuddyLaunchPresentationPolicy.handoverSuccessorPresentationWindow
        )
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: boundary,
                now: now
            )
        )
    }

    func testAgentSuccessorWindowIgnoresFutureAndJustExpiredStamps() {
        let future = now.addingTimeInterval(30)
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: future,
                now: now
            )
        )
        let expired = now.addingTimeInterval(
            -TinyBuddyLaunchPresentationPolicy.handoverSuccessorPresentationWindow - 1
        )
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: expired,
                now: now
            )
        )
    }

    func testAgentRestartAfterTheHandoverSuccessorStartedStaysHidden() {
        // The handover successor crashed within the presentation window; this
        // agent restart is its relaunch, not the user's launch, so it must not
        // present. The successor's own recorded launch proves the stamp was
        // already consumed.
        let stamp = now.addingTimeInterval(-30)
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: stamp,
                previousLaunchTimestamps: [
                    now.addingTimeInterval(-120),
                    now.addingTimeInterval(-29)
                ],
                now: now
            )
        )
    }

    func testFirstAgentLaunchAfterHandoverIgnoresEarlierLaunchTimestamps() {
        // The predecessor that recorded the stamp launched before it, so only
        // launches at or after the stamp can disqualify the successor.
        let stamp = now.addingTimeInterval(-5)
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .agent,
                previousLastHandoverAt: stamp,
                previousLaunchTimestamps: [
                    now.addingTimeInterval(-3_600),
                    now.addingTimeInterval(-6)
                ],
                now: now
            )
        )
    }

    func testUnknownLaunchPresentsBecauseItIsNeverALaunchdSpawn() {
        // A launchd job spawn always carries its label, so an empty service
        // name means a directly executed binary (development, benchmark or
        // release verification) and must keep its window.
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .unknown,
                previousLastHandoverAt: nil,
                now: now
            )
        )
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .unknown,
                previousLastHandoverAt: now,
                previousLaunchTimestamps: [now],
                now: now
            )
        )
    }

    func testXPCServiceNameDerivationMatchesLaunchSourcePolicy() {
        // The launchd job label is an agent launch: hidden, unless it is
        // the fresh successor of a user handover.
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                xpcServiceName: TinyBuddyResidentAgentPolicy.label,
                previousLastHandoverAt: nil,
                now: now
            )
        )
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                xpcServiceName: TinyBuddyResidentAgentPolicy.label,
                previousLastHandoverAt: now.addingTimeInterval(-10),
                now: now
            )
        )
        // LaunchServices launches carry an `application.` service name.
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                xpcServiceName: "application.com.ryukeili.TinyBuddy.379048588.BB489D1A",
                previousLastHandoverAt: nil,
                now: now
            )
        )
        XCTAssertTrue(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                xpcServiceName: nil,
                previousLastHandoverAt: nil,
                now: now
            )
        )
    }
}
