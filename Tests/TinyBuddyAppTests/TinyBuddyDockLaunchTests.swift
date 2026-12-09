import Foundation
import XCTest
@testable import TinyBuddy

/// Source-contract and pipe-write coverage for the Dock-resident launch
/// behaviour: a regular Dock app whose background (agent) launches stay
/// hidden, whose closed HUD window survives for Dock reopen, and whose
/// refresh-script stdin write can no longer die on SIGPIPE.
final class TinyBuddyDockLaunchTests: XCTestCase {
    func testAppIsARegularDockAppWithoutLSUIElement() throws {
        let project = try String(
            contentsOf: repositoryURL.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        let infoPlist = try String(
            contentsOf: repositoryURL.appendingPathComponent("Resources/TinyBuddyApp/Info.plist"),
            encoding: .utf8
        )
        XCTAssertFalse(project.contains("LSUIElement"))
        XCTAssertFalse(infoPlist.contains("LSUIElement"))

        let app = try appSource()
        XCTAssertTrue(app.contains("NSApp.setActivationPolicy(.regular)"))
        XCTAssertFalse(app.contains("setActivationPolicy(.accessory)"))
        // No menu-bar status item is reintroduced with the Dock icon.
        XCTAssertFalse(app.contains("NSStatusItem"))
        XCTAssertFalse(app.contains("statusItem"))
    }

    func testBackgroundLaunchPresentationIsGatedByThePolicy() throws {
        let app = try appSource()
        XCTAssertTrue(app.contains("TinyBuddyLaunchPresentationPolicy.shouldPresentOnLaunch("))
        XCTAssertTrue(app.contains("previousLastHandoverAt: previousResidencyRecord?.lastHandoverAt"))
        XCTAssertTrue(app.contains("previousLaunchTimestamps: previousResidencyRecord?.recentLaunchTimestamps ?? []"))

        let reveal = try methodBlock(
            named: "private func revealHUDWhenStartupStateIsRestored()",
            next: "private func schedulePostHUDStartupIfReady()",
            in: app
        )
        XCTAssertTrue(reveal.contains("shouldPresentHUDOnLaunch || hasRequestedHUDPresentation"))

        // Deferred services still start for a hidden launch instead of
        // waiting for a HUD that will never become visible.
        let scheduling = try methodBlock(
            named: "private func schedulePostHUDStartupIfReady()",
            next: "private func scheduleDeferredStartupFallback()",
            in: app
        )
        XCTAssertTrue(scheduling.contains("hasObservedVisibleHUD || !shouldPresentHUDOnLaunch"))
    }

    func testClosedHUDWindowIsKeptAliveForDockReopen() throws {
        let app = try appSource()
        XCTAssertTrue(app.contains("window.isReleasedWhenClosed = false"))
        XCTAssertTrue(app.contains("func applicationShouldTerminateAfterLastWindowClosed"))
        // Reopen restores the kept-alive window through the presentation
        // gate instead of assuming it is already visible.
        let restore = try methodBlock(
            named: "private func restoreHUDWindow(from application: NSApplication, shouldPresent: Bool = true)",
            next: "private var isHUDVisible",
            in: app
        )
        XCTAssertTrue(restore.contains("hasRequestedHUDPresentation = true"))
        XCTAssertTrue(restore.contains("TinyBuddyHUDPresentationGate.shared.restoreCriticalState()"))
        XCTAssertTrue(restore.contains("window.makeKeyAndOrderFront(nil)"))
    }

    func testSIGPIPEIsIgnoredAndScriptStdinWriteThrows() throws {
        let app = try appSource()
        XCTAssertTrue(app.contains("signal(SIGPIPE, SIG_IGN)"))

        let coordinator = try String(
            contentsOf: repositoryURL.appendingPathComponent(
                "Sources/TinyBuddy/GitActivityRefreshCoordinator.swift"
            ),
            encoding: .utf8
        )
        XCTAssertTrue(coordinator.contains("try standardInput.write(contentsOf: data)"))
        XCTAssertFalse(coordinator.contains(".write(try Data(contentsOf: scriptURL))"))
    }

    func testRefreshScriptWriteDeliversDataToAnOpenPipe() throws {
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        let payload = Data(repeating: 0x61, count: 8_192)
        try GitActivityRefreshCoordinator.writeRefreshScriptData(
            payload,
            to: pipe.fileHandleForWriting
        )
        try pipe.fileHandleForWriting.close()
        let received = try pipe.fileHandleForReading.readToEnd()
        XCTAssertEqual(received, payload)
    }

    func testRefreshScriptWriteToClosedPipeThrowsInsteadOfDying() {
        // With SIGPIPE ignored (the app's launch disposition), writing to
        // a pipe whose read end is gone must throw EPIPE, not terminate
        // the process. Restore the previous disposition afterwards.
        let previous = signal(SIGPIPE, SIG_IGN)
        defer { _ = signal(SIGPIPE, previous) }

        let pipe = Pipe()
        try? pipe.fileHandleForReading.close()
        defer { try? pipe.fileHandleForWriting.close() }
        // Larger than any pipe buffer, so the write cannot complete into
        // the buffer before noticing the missing reader.
        let payload = Data(repeating: 0x62, count: 1_048_576)
        XCTAssertThrowsError(
            try GitActivityRefreshCoordinator.writeRefreshScriptData(
                payload,
                to: pipe.fileHandleForWriting
            )
        )
    }

    // MARK: - Source extraction

    private func appSource() throws -> String {
        try String(
            contentsOf: repositoryURL.appendingPathComponent("Sources/TinyBuddy/TinyBuddyApp.swift"),
            encoding: .utf8
        )
    }

    private func methodBlock(named method: String, next nextMethod: String, in source: String) throws -> Substring {
        let start = try XCTUnwrap(source.range(of: method))
        let end = try XCTUnwrap(source.range(of: nextMethod))
        return source[start.lowerBound..<end.lowerBound]
    }

    private var repositoryURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
