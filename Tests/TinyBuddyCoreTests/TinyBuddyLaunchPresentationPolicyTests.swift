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

    func testUnknownLaunchNeverPresents() {
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .unknown,
                previousLastHandoverAt: nil,
                now: now
            )
        )
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                launchSource: .unknown,
                previousLastHandoverAt: now,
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
        XCTAssertFalse(
            TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch(
                xpcServiceName: nil,
                previousLastHandoverAt: nil,
                now: now
            )
        )
    }
}
