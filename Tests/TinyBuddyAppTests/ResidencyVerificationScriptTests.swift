import Foundation
import XCTest

final class ResidencyVerificationScriptTests: XCTestCase {
    // MARK: - Configuration

    func testDryRunExposesResidencyContractAndBudgets() throws {
        let result = try runScript(arguments: ["--dry-run"])

        XCTAssertEqual(result.exitCode, 0, result.error)
        XCTAssertTrue(result.output.contains("resident_label,com.ryukeili.TinyBuddy.resident"))
        XCTAssertTrue(result.output.contains("resident_plist,com.ryukeili.TinyBuddy.resident.plist"))
        XCTAssertTrue(result.output.contains("residency_record_key,tinybuddy.residency.v1"))
        XCTAssertTrue(result.output.contains("heartbeat_interval_seconds,60"))
        XCTAssertTrue(result.output.contains("heartbeat_tolerance_seconds,120"))
        XCTAssertTrue(result.output.contains("idle_power_seconds,3600"))
        XCTAssertTrue(result.output.contains("idle_cpu_percent,3"))
        XCTAssertTrue(result.output.contains("restart_wait_seconds,60"))
    }

    func testScriptRejectsMissingMode() throws {
        let result = try runScript(arguments: [])

        XCTAssertEqual(result.exitCode, 2)
        XCTAssertTrue(result.error.contains("one mode is required"))
    }

    func testScriptRejectsANonExecutableVerifierPath() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidencyVerifierPathTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let missing = temporaryDirectory.appendingPathComponent("not-a-verifier")

        let result = try runScript(arguments: ["--status", "--verifier", missing.path])

        XCTAssertEqual(result.exitCode, 2)
        XCTAssertTrue(result.error.contains("--verifier is not executable"))
    }

    func testScriptRejectsTwoModesInsteadOfSilentlyUpgradingToTheLastOne() throws {
        let result = try runScript(arguments: ["--status", "--restart-check"])

        XCTAssertEqual(result.exitCode, 2)
        XCTAssertTrue(result.error.contains("only one mode may be given"))
    }

    func testIdlePowerRejectsSubSecondDuration() throws {
        let result = try runScript(arguments: ["--idle-power", "1"])

        XCTAssertEqual(result.exitCode, 2)
        XCTAssertTrue(result.error.contains("at least 2 seconds"))
    }

    func testIdlePowerRequiresDurationArgument() throws {
        let result = try runScript(arguments: ["--idle-power"])

        XCTAssertEqual(result.exitCode, 2)
        XCTAssertTrue(result.error.contains("--idle-power requires a duration"))
    }

    func testScriptIsExecutableAndParses() throws {
        let url = try scriptURL()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue & 0o111, 0o111)

        let result = try runBash("/bin/bash -n \(shellQuote(url.path))")
        XCTAssertEqual(result.exitCode, 0, result.standardError)
    }

    // MARK: - Embedded LaunchAgent plist

    func testCheckedInLaunchAgentPlistSatisfiesTheResidencyContract() throws {
        let plist = try checkedInLaunchAgentPlist()
        let bundle = try makeBundle(agentPlist: plist)
        let result = try runChecks("""
        verify_embedded_agent_plist
        """, appBundle: bundle)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESIDENCY plist=ok"))
        XCTAssertTrue(result.standardOutput.contains("program=Contents/MacOS/TinyBuddy"))
    }

    func testLaunchAgentPlistAssertionRejectsSupervisedGracefulExit() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist()
            .replacingOccurrences(of: "<key>SuccessfulExit</key>\n\t\t<false/>", with: "<key>SuccessfulExit</key>\n\t\t<true/>"))
        let result = try runChecks("verify_embedded_agent_plist", appBundle: bundle)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=keep-alive-successful-exit"))
    }

    func testLaunchAgentPlistAssertionRejectsMissingBundleProgram() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist()
            .replacingOccurrences(of: "<key>BundleProgram</key>\n\t<string>Contents/MacOS/TinyBuddy</string>", with: ""))
        let result = try runChecks("verify_embedded_agent_plist", appBundle: bundle)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=bundle-program-mismatch"))
    }

    func testLaunchAgentPlistAssertionRejectsDisabledRunAtLoad() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist()
            .replacingOccurrences(of: "<key>RunAtLoad</key>\n\t<true/>", with: "<key>RunAtLoad</key>\n\t<false/>"))
        let result = try runChecks("verify_embedded_agent_plist", appBundle: bundle)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=run-at-load-disabled"))
    }

    func testStatusFailsClosedWhenTheBundleIsNotInstalled() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidencyStatusTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let missingBundle = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let preferences = temporaryDirectory.appendingPathComponent("group.plist")
        try Data("{}\n".utf8).write(to: preferences)
        let verifier = try makeFakeVerifier(line: "schema=3 revision=9 day=\(try today())")

        let result = try runScript(
            arguments: ["--status", "--app", missingBundle.path, "--verifier", verifier.path],
            environment: [
                "TINYBUDDY_APP_GROUP_PREFERENCES_PLIST": preferences.path,
                "TINYBUDDY_RESIDENCY_SKIP_LOG": "1"
            ]
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.error.contains("RESIDENCY plist=failed reason=missing"))
        XCTAssertTrue(result.error.contains("RESIDENCY status=failed checks="))
    }

    // MARK: - Shared snapshot contract

    func testSnapshotContractAcceptsTheVerifierLine() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let verifier = try makeFakeVerifier(line: "schema=3 revision=42 day=\(try today())")
        let result = try runChecks(
            "verify_snapshot_contract",
            appBundle: bundle,
            verifier: verifier
        )

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESIDENCY snapshot=ok schema=3 revision=42"))
    }

    func testSnapshotContractRejectsAVerifierRejection() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let verifier = try makeFakeVerifier(line: "TINYBUDDY_RELEASE_VERIFICATION_ERROR reason=day_mismatch", exitCode: 1)
        let result = try runChecks(
            "verify_snapshot_contract",
            appBundle: bundle,
            verifier: verifier
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=contract-rejected"))
    }

    // MARK: - launchd job

    func testLaunchdJobAssertionAcceptsRunningJobForTheInstalledBundle() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let launchctl = try makeFakeLaunchctl(description: """
        gui/501/com.ryukeili.TinyBuddy.resident = {
        \tactive count = 1
        \tpath = /Users/test/Library/LaunchAgents/com.ryukeili.TinyBuddy.resident.plist
        \tstate = running
        \tprogram = \(bundle.path)/Contents/MacOS/TinyBuddy
        \tpid = 4242
        }
        """)
        let result = try runChecks("verify_launchd_job", appBundle: bundle, launchctl: launchctl)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESIDENCY launchd=ok"))
        XCTAssertTrue(result.standardOutput.contains("pid=4242"))
    }

    func testLaunchdJobAssertionRejectsAJobPointingAtAnotherBundle() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = running
        \tprogram = /tmp/elsewhere/TinyBuddy.app/Contents/MacOS/TinyBuddy
        \tpid = 4242
        """)
        let result = try runChecks("verify_launchd_job", appBundle: bundle, launchctl: launchctl)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-points-at-another-bundle"))
    }

    func testLaunchdJobAssertionRejectsALoadedButStoppedJob() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = not running
        \tprogram = \(bundle.path)/Contents/MacOS/TinyBuddy
        """)
        let result = try runChecks("verify_launchd_job", appBundle: bundle, launchctl: launchctl)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-not-running"))
    }

    func testLaunchdJobAssertionRejectsAnUnloadedJob() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let launchctl = try makeFakeLaunchctl(description: "", exitCode: 113)
        let result = try runChecks("verify_launchd_job", appBundle: bundle, launchctl: launchctl)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-not-loaded"))
    }

    // MARK: - launchd job without a program field

    func testProcessExecutablePathReadsTheKernelPathOfARealProcess() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let process = try startProcess(URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"])
        defer { process.terminate() }
        let result = try runChecks(
            "process_executable_path \(process.processIdentifier)",
            appBundle: bundle
        )

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(
            result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines),
            "/bin/sleep"
        )
    }

    func testProcessExecutablePathRejectsAnAmbiguousKernelAnswer() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let vmmap = try makeFakeVmmap(paths: ["/bin/sleep", "/usr/lib/dyld"])
        let result = try runChecks("process_executable_path 4242", appBundle: bundle, vmmap: vmmap)

        XCTAssertEqual(result.exitCode, 1)
    }

    func testLaunchdJobAssertionAcceptsAMissingProgramWhenThePidAndPlistProveTheInstalledBundle() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let executable = bundle.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = running
        \tpid = 4242
        """)
        let result = try runChecks("""
        process_executable_path() { printf '%s\\n' \(shellQuote(executable.path)); }
        verify_launchd_job
        """, appBundle: bundle, launchctl: launchctl, codesign: try makeFakeCodesign(exitCode: 0))

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESIDENCY launchd=ok"))
        XCTAssertTrue(result.standardOutput.contains("Contents/MacOS/TinyBuddy"))
    }

    func testLaunchdJobAssertionRejectsAMissingProgramWithoutAPid() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let launchctl = try makeFakeLaunchctl(description: "\tstate = running")
        let result = try runChecks(
            "verify_launchd_job",
            appBundle: bundle,
            launchctl: launchctl,
            codesign: try makeFakeCodesign(exitCode: 0)
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-not-running"))
    }

    func testLaunchdJobAssertionRejectsAMissingProgramWhenThePidIsUnprovable() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = running
        \tpid = 4242
        """)
        let result = try runChecks("""
        process_executable_path() { return 1; }
        verify_launchd_job
        """, appBundle: bundle, launchctl: launchctl, codesign: try makeFakeCodesign(exitCode: 0))

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-pid-executable-unproven"))
    }

    func testLaunchdJobAssertionRejectsAMissingProgramWhenThePidRunsAnotherExecutable() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = running
        \tpid = 4242
        """)
        let result = try runChecks("""
        process_executable_path() { printf '%s\\n' /bin/sleep; }
        verify_launchd_job
        """, appBundle: bundle, launchctl: launchctl, codesign: try makeFakeCodesign(exitCode: 0))

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-pid-points-at-another-bundle"))
    }

    func testLaunchdJobAssertionRejectsAMissingProgramWhenTheEmbeddedPlistIsUnproven() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist()
            .replacingOccurrences(
                of: "<key>BundleProgram</key>\n\t<string>Contents/MacOS/TinyBuddy</string>",
                with: ""
            ))
        let executable = bundle.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = running
        \tpid = 4242
        """)
        let result = try runChecks("""
        process_executable_path() { printf '%s\\n' \(shellQuote(executable.path)); }
        verify_launchd_job
        """, appBundle: bundle, launchctl: launchctl, codesign: try makeFakeCodesign(exitCode: 0))

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-has-no-program-embedded-plist-unproven"))
    }

    func testLaunchdJobAssertionRejectsAMissingProgramWhenTheSignatureIsInvalid() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let executable = bundle.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = running
        \tpid = 4242
        """)
        let result = try runChecks("""
        process_executable_path() { printf '%s\\n' \(shellQuote(executable.path)); }
        verify_launchd_job
        """, appBundle: bundle, launchctl: launchctl, codesign: try makeFakeCodesign(exitCode: 1))

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-has-no-program-bundle-signature-unproven"))
    }

    func testLaunchdJobAssertionKeepsAWrongProgramAuthoritativeEvenWhenThePidMatches() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let executable = bundle.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let launchctl = try makeFakeLaunchctl(description: """
        \tstate = running
        \tprogram = /tmp/elsewhere/TinyBuddy.app/Contents/MacOS/TinyBuddy
        \tpid = 4242
        """)
        let result = try runChecks("""
        process_executable_path() { printf '%s\\n' \(shellQuote(executable.path)); }
        verify_launchd_job
        """, appBundle: bundle, launchctl: launchctl, codesign: try makeFakeCodesign(exitCode: 0))

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-points-at-another-bundle"))
        XCTAssertFalse(result.standardError.contains("job-pid-points-at-another-bundle"))
    }

    // MARK: - Residency record

    func testResidencyRecordAssertionAcceptsAFreshHealthyRecord() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let preferences = try makePreferences(
            record: residencyRecord(heartbeatOffset: -30),
            in: bundle.deletingLastPathComponent()
        )
        let result = try runChecks("verify_residency_record", appBundle: bundle, preferences: preferences)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESIDENCY record=ok"))
        XCTAssertTrue(result.standardOutput.contains("data_source=healthy"))
    }

    func testResidencyRecordAssertionReportsTheRegisteredBundleNameOnly() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let preferences = try makePreferences(
            record: residencyRecord(heartbeatOffset: -10, registeredBundlePath: bundle.path),
            in: bundle.deletingLastPathComponent()
        )
        let result = try runChecks("verify_residency_record", appBundle: bundle, preferences: preferences)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("registered_bundle=TinyBuddy.app"))
        XCTAssertFalse(result.standardOutput.contains(bundle.path), result.standardOutput)
    }

    func testResidencyRecordAssertionRejectsAStaleHeartbeat() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let preferences = try makePreferences(
            record: residencyRecord(heartbeatOffset: -600),
            in: bundle.deletingLastPathComponent()
        )
        let result = try runChecks("verify_residency_record", appBundle: bundle, preferences: preferences)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=heartbeat-stale"))
    }

    func testResidencyRecordAssertionRejectsAUserStoppedDataSource() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let preferences = try makePreferences(
            record: residencyRecord(heartbeatOffset: -10, dataSourceState: "stoppedByUser"),
            in: bundle.deletingLastPathComponent()
        )
        let result = try runChecks("verify_residency_record", appBundle: bundle, preferences: preferences)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=data-source-state value=stoppedByUser"))
    }

    func testResidencyRecordAssertionRejectsAnUnregisteredAgent() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let preferences = try makePreferences(
            record: residencyRecord(heartbeatOffset: -10, agentRegistration: "requiresApproval"),
            in: bundle.deletingLastPathComponent()
        )
        let result = try runChecks("verify_residency_record", appBundle: bundle, preferences: preferences)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=agent-registration value=requiresApproval"))
    }

    func testResidencyRecordAssertionRejectsAnUnsupportedSchema() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let preferences = try makePreferences(
            record: residencyRecord(heartbeatOffset: -10, schemaVersion: 2),
            in: bundle.deletingLastPathComponent()
        )
        let result = try runChecks("verify_residency_record", appBundle: bundle, preferences: preferences)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=schema-version value=2"))
    }

    func testResidencyRecordAssertionRejectsARegistrationForAnotherBundle() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let preferences = try makePreferences(
            record: residencyRecord(heartbeatOffset: -10, registeredBundlePath: "/tmp/elsewhere/TinyBuddy.app"),
            in: bundle.deletingLastPathComponent()
        )
        let result = try runChecks("verify_residency_record", appBundle: bundle, preferences: preferences)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=registered-bundle-mismatch"))
        XCTAssertTrue(result.standardError.contains("recorded_bundle_parent=elsewhere"))
        XCTAssertFalse(result.standardError.contains("/tmp/elsewhere"), result.standardError)
    }

    // MARK: - Log evidence

    func testLogEvidenceAcceptsResidencyHeartbeats() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let log = try makeFakeLog(lines: [
            "2026-08-01 10:00:00.000 N  TinyBuddy: residency launch source=agent attempts=1 role=primary agent=enabled",
            "2026-08-01 10:01:00.000 N  TinyBuddy: residency heartbeat day=2026-08-01 role=primary agent=enabled daySnapshot=committed"
        ])
        let result = try runChecks("verify_log_evidence", appBundle: bundle, log: log)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESIDENCY log=ok"))
        XCTAssertTrue(result.standardOutput.contains("heartbeats=1"))
    }

    func testLogEvidenceRejectsAWindowWithoutResidencyEvents() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let log = try makeFakeLog(lines: ["2026-08-01 10:00:00.000 N  TinyBuddy: unrelated"])
        let result = try runChecks("verify_log_evidence", appBundle: bundle, log: log)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=no-residency-events"))
    }

    func testLogEvidenceAcceptsAFreshRelaunchWithoutAHeartbeatYet() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let log = try makeFakeLog(lines: [
            "2026-08-01 10:00:00.000 N  TinyBuddy: residency launch source=agent attempts=1 role=primary agent=enabled"
        ])
        let result = try runChecks("verify_log_evidence", appBundle: bundle, log: log)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("launches=1"))
        XCTAssertTrue(result.standardOutput.contains("heartbeats=0"))
    }

    func testLogEvidenceDegradesToAWarningWhenLogShowIsDenied() throws {
        let bundle = try makeBundle(agentPlist: try checkedInLaunchAgentPlist())
        let log = try makeFakeLog(lines: [], exitCode: 1)
        let result = try runChecks("verify_log_evidence", appBundle: bundle, log: log)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESIDENCY log=unavailable"))
    }

    // MARK: - Restart check

    func testRestartCheckRefusesANonCanonicalBundleWithoutSignalingAnything() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidencyRestartTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let bundle = try makeBundle(
            agentPlist: try checkedInLaunchAgentPlist(),
            at: temporaryDirectory.appendingPathComponent("DerivedData/TinyBuddy.app")
        )
        let launchctlRecord = temporaryDirectory.appendingPathComponent("launchctl-record")
        let launchctl = temporaryDirectory.appendingPathComponent("fake-launchctl.sh")
        try writeExecutable(
            "#!/bin/bash\nprintf '%s\\n' \"$*\" >>\(shellQuote(launchctlRecord.path))\n",
            to: launchctl
        )

        let result = try runScript(
            arguments: ["--restart-check", "--app", bundle.path],
            environment: ["TINYBUDDY_LAUNCHCTL_BIN": launchctl.path]
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.error.contains("reason=non-canonical-bundle"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: launchctlRecord.path))
    }

    func testRestartCheckSignalsTheJobLabelAndNeverASampledPid() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidencyRestartSignalTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let bundle = try makeBundle(
            agentPlist: try checkedInLaunchAgentPlist(),
            at: temporaryDirectory.appendingPathComponent("Applications/TinyBuddy.app")
        )
        let executable = bundle.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let signalRecord = temporaryDirectory.appendingPathComponent("signal-record")
        let killedMarker = temporaryDirectory.appendingPathComponent("killed-marker")
        let launchctl = try makeRestartLaunchctl(
            executable: executable,
            signalRecord: signalRecord,
            killedMarker: killedMarker,
            beforeKillPids: ["4242", "4242"],
            afterKillPid: "5252"
        )
        let result = try runRestartCheck(
            bundle: bundle,
            launchctl: launchctl
        )

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("RESTART_CHECK pass"))
        XCTAssertEqual(
            try String(contentsOf: signalRecord, encoding: .utf8),
            "kill SIGKILL gui/501/com.ryukeili.TinyBuddy.resident\n"
        )
        XCTAssertFalse(
            try String(contentsOf: signalRecord, encoding: .utf8).contains("4242"),
            "the sampled pid must never be a signal target"
        )
    }

    func testRestartCheckRefusesWhenTheJobIdentityChangesBeforeSignaling() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidencyRestartIdentityTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let bundle = try makeBundle(
            agentPlist: try checkedInLaunchAgentPlist(),
            at: temporaryDirectory.appendingPathComponent("Applications/TinyBuddy.app")
        )
        let executable = bundle.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let signalRecord = temporaryDirectory.appendingPathComponent("signal-record")
        let killedMarker = temporaryDirectory.appendingPathComponent("killed-marker")
        let launchctl = try makeRestartLaunchctl(
            executable: executable,
            signalRecord: signalRecord,
            killedMarker: killedMarker,
            beforeKillPids: ["4242", "9999"],
            afterKillPid: "5252"
        )
        let result = try runRestartCheck(
            bundle: bundle,
            launchctl: launchctl
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=job-identity-changed"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: signalRecord.path))
    }

    // MARK: - Rollover watch

    func testRolloverWatchAcceptsADayAdvanceWithoutRevisionRegression() throws {
        let today = try today()
        let result = try runRollover(
            beforeDay: "2026-01-02",
            beforeRevision: "7",
            afterDay: today,
            afterRevision: "9"
        )

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("ROLLOVER pass"))
        XCTAssertTrue(result.standardOutput.contains("after_day=\(today)"))
    }

    func testRolloverWatchRejectsARevisionRegression() throws {
        let result = try runRollover(
            beforeDay: "2026-01-02",
            beforeRevision: "9",
            afterDay: try today(),
            afterRevision: "3"
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=revision-regressed"))
    }

    func testRolloverWatchRejectsACommittedDayThatIsNotTheLocalDay() throws {
        let result = try runRollover(
            beforeDay: "2026-01-02",
            beforeRevision: "7",
            afterDay: "2026-01-03",
            afterRevision: "9"
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=committed-day-is-not-the-local-day"))
    }

    func testRolloverWatchFailsWhenTheRecordIsMissing() throws {
        let result = try runRollover(
            beforeDay: "",
            beforeRevision: "",
            afterDay: "",
            afterRevision: "",
            recordMissing: true
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=residency-record-missing"))
    }

    // MARK: - Idle power protocol

    func testIdlePowerSummaryAcceptsAnIdleResidentApp() throws {
        let result = try summarize([
            idleHeader,
            "0,1000000000,10,5",
            "60,1400000000,12,6",
            "120,1800000000,14,7"
        ])

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardError.contains("IDLE_POWER pass"))
        XCTAssertTrue(result.standardError.contains("cpu_percent=0.67"))
    }

    func testIdlePowerSamplingLoopWritesRowsTheSummaryAccepts() throws {
        let script = try scriptSource()
        let functions = try [
            "is_positive_integer",
            "is_nonnegative_integer",
            "is_nonnegative_number",
            "probe_process",
            "build_probe",
            "resolve_idle_power_pid",
            "summarize_idle_power",
            "run_idle_power"
        ]
            .map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        let result = try runBash("""
        set -uo pipefail
        # A failing ps must not abort the mode silently: the sampling loop keeps
        # going and reports executable=unknown.
        PS_BIN=/usr/bin/false
        APP_BUNDLE=/Applications/TinyBuddy.app
        PROBE_BINARY=/bin/true
        SAMPLES_FILE=""
        IDLE_POWER_CPU_PERCENT=3
        IDLE_POWER_INTERRUPT_WAKEUPS_PER_MINUTE=240
        IDLE_POWER_IDLE_WAKEUPS_PER_MINUTE=240
        IDLE_POWER_SAMPLE_INTERVAL_SECONDS=60
        \(functions)
        # The real probe reports cpu,disk,interrupt,idle; the loop must publish
        # only the three counters the summary models.
        build_probe() { return 0; }
        resolve_idle_power_pid() { echo 4242; }
        probe_process() { printf '1000,999999,10,5\\n'; }
        run_idle_power 2
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("0,1000,10,5"), result.standardOutput)
        XCTAssertFalse(result.standardOutput.contains("999999"), result.standardOutput)
        XCTAssertTrue(result.standardOutput.contains("IDLE_POWER pass"))
        XCTAssertTrue(result.standardOutput.contains("IDLE_POWER measured"))
        XCTAssertTrue(result.standardOutput.contains("executable=unknown"))
    }

    func testIdlePowerSummaryRejectsARelaunchInsideTheWindow() throws {
        let result = try summarize([
            idleHeader,
            "0,90000000000,9000,9000",
            "60,1000000000,10,5"
        ])

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=counter-regressed"))
    }

    func testIdlePowerSummaryRejectsASpinningProcess() throws {
        let result = try summarize([
            idleHeader,
            "0,1000000000,10,5",
            "60,70000000000,12,6"
        ])

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("IDLE_POWER failed reason=cpu"))
    }

    func testIdlePowerSummaryRejectsFrequentInterruptWakeups() throws {
        let result = try summarize([
            idleHeader,
            "0,1000000000,10,5",
            "60,1000000000,3010,6"
        ])

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=interrupt-wakeups"))
    }

    func testIdlePowerSummaryRejectsFrequentIdleWakeups() throws {
        let result = try summarize([
            idleHeader,
            "0,1000000000,10,5",
            "60,1000000000,11,3005"
        ])

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=idle-wakeups"))
    }

    func testIdlePowerSummaryRequiresTwoSamples() throws {
        let result = try summarize([idleHeader, "0,1000000000,10,5"])

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=needs-at-least-two-samples"))
    }

    func testIdlePowerSummaryRejectsMalformedSamples() throws {
        let result = try summarize([idleHeader, "0,1000000000,10,5", "60,not-a-counter,12,6"])

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("reason=non-numeric-sample-row"))
    }

    // MARK: - Helpers

    private var idleHeader: String {
        "elapsed_seconds,cpu_time_ns,interrupt_wakeups,idle_wakeups"
    }

    private func scriptURL() throws -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("script/verify_residency.sh")
    }

    private func scriptSource() throws -> String {
        try String(contentsOf: scriptURL(), encoding: .utf8)
    }

    private func checkedInLaunchAgentPlist() throws -> String {
        let url = try scriptURL()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(
                "Resources/TinyBuddyApp/LaunchAgents/com.ryukeili.TinyBuddy.resident.plist"
            )
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func runScript(
        arguments: [String],
        environment: [String: String] = [:]
    ) throws -> (exitCode: Int32, output: String, error: String) {
        let url = try scriptURL()
        var exports = ""
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) {
            exports += "export \(key)=\(shellQuote(value))\n"
        }
        let result = try runBash("""
        set -uo pipefail
        \(exports)\(shellQuote(url.path)) \(arguments.map(shellQuote).joined(separator: " "))
        """)
        return (result.exitCode, result.standardOutput, result.standardError)
    }

    /// Runs the verifier's own check functions in isolation with injected
    /// paths, so every assertion is exercised without a real installation.
    private func runChecks(
        _ body: String,
        appBundle: URL,
        preferences: URL? = nil,
        launchctl: URL? = nil,
        log: URL? = nil,
        verifier: URL? = nil,
        codesign: URL? = nil,
        vmmap: URL? = nil
    ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
        let script = try scriptSource()
        let checks = try XCTUnwrap(
            scriptSection(
                startingAt: "is_positive_integer() {",
                endingBefore: "\n# ── restart check ─",
                in: script
            )
        )
        let preferencesPath = preferences?.path
            ?? appBundle.deletingLastPathComponent().appendingPathComponent("group.plist").path
        return try runBash("""
        set -uo pipefail
        APP_NAME=TinyBuddy
        BUNDLE_ID=com.ryukeili.TinyBuddy
        RESIDENT_LABEL=com.ryukeili.TinyBuddy.resident
        RESIDENT_PLIST_NAME=com.ryukeili.TinyBuddy.resident.plist
        RESIDENT_BUNDLE_PROGRAM=Contents/MacOS/TinyBuddy
        RESIDENT_THROTTLE_INTERVAL_MINIMUM=10
        RESIDENCY_RECORD_KEY=tinybuddy.residency.v1
        RESIDENCY_RECORD_SCHEMA_VERSION=1
        RESIDENCY_LOG_SUBSYSTEM=local.tinybuddy
        RESIDENCY_LOG_CATEGORY=Residency
        HEARTBEAT_INTERVAL_SECONDS=60
        HEARTBEAT_TOLERANCE_SECONDS=120
        LOG_WINDOW=10m
        SKIP_LOG_EVIDENCE=0
        STATUS_CHECK_COUNT=0
        STATUS_FAILURE_COUNT=0
        PLUTIL_BIN=/usr/bin/plutil
        PLIST_BUDDY_BIN=/usr/libexec/PlistBuddy
        DEFAULTS_BIN=/usr/bin/defaults
        CODESIGN_BIN=\(shellQuote(codesign?.path ?? "/usr/bin/codesign"))
        DATE_BIN=/bin/date
        CURRENT_USER_UID=501
        LAUNCHCTL_BIN=\(shellQuote(launchctl?.path ?? "/bin/launchctl"))
        VMMAP_BIN=\(shellQuote(vmmap?.path ?? "/usr/bin/vmmap"))
        LOG_BIN=\(shellQuote(log?.path ?? "/usr/bin/log"))
        RELEASE_VERIFIER_BINARY=\(shellQuote(verifier?.path ?? ""))
        job_domain() { printf 'gui/%s/%s\n' "$CURRENT_USER_UID" "$RESIDENT_LABEL"; }
        APP_BUNDLE=\(shellQuote(appBundle.path))
        APP_EXECUTABLE="$APP_BUNDLE/Contents/MacOS/TinyBuddy"
        RESIDENT_PLIST="$APP_BUNDLE/Contents/Library/LaunchAgents/$RESIDENT_PLIST_NAME"
        CANONICAL_APP=\(shellQuote(appBundle.path))
        APP_GROUP_PREFERENCES_PLIST=\(shellQuote(preferencesPath))
        \(checks)
        \(body)
        """)
    }

    /// Drives the read-only rollover watch with an injected record source and a
    /// two-second deadline, so the midnight gate is exercised without waiting
    /// for a real local midnight.
    private func runRollover(
        beforeDay: String,
        beforeRevision: String,
        afterDay: String,
        afterRevision: String,
        recordMissing: Bool = false
    ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
        let script = try scriptSource()
        let functions = try ["is_nonnegative_integer", "record_field", "run_watch_rollover"]
            .map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        // Command substitution runs in a subshell, so the "already sampled once"
        // marker has to live in a file rather than a shell variable.
        let counter = FileManager.default.temporaryDirectory
            .appendingPathComponent("TinyBuddyRolloverCounter.\(UUID().uuidString)")
        let recordSource: String
        if recordMissing {
            recordSource = "residency_record_dump() { return 1; }"
        } else {
            recordSource = """
            residency_record_dump() {
              if [ ! -f \(shellQuote(counter.path)) ]; then
                printf '1' > \(shellQuote(counter.path))
                printf '    lastCommittedDayIdentifier = %s;\\n    lastCommittedRevision = %s;\\n' \
                  \(shellQuote(beforeDay)) \(shellQuote(beforeRevision))
              else
                printf '    lastCommittedDayIdentifier = %s;\\n    lastCommittedRevision = %s;\\n' \
                  \(shellQuote(afterDay)) \(shellQuote(afterRevision))
              fi
            }
            """
        }
        defer { try? FileManager.default.removeItem(at: counter) }
        return try runBash("""
        set -uo pipefail
        DATE_BIN=/bin/date
        RESIDENCY_RECORD_KEY=tinybuddy.residency.v1
        APP_GROUP_PREFERENCES_PLIST=/nonexistent/tinybuddy-group.plist
        ROLLOVER_SAMPLE_INTERVAL_SECONDS=1
        ROLLOVER_GRACE_SECONDS=2
        ROLLOVER_MAX_SECONDS=10
        \(recordSource)
        next_local_midnight_epoch() { echo $(( $(/bin/date '+%s') + 2 )); }
        \(functions)
        run_watch_rollover
        """)
    }

    private func summarize(_ rows: [String]) throws -> (exitCode: Int32, standardError: String) {
        let script = try scriptSource()
        let function = try XCTUnwrap(
            shellFunction(named: "summarize_idle_power", in: script)
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidencyIdleTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let samples = temporaryDirectory.appendingPathComponent("samples.csv")
        try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: samples)

        let result = try runBash("""
        set -uo pipefail
        IDLE_POWER_CPU_PERCENT=3
        IDLE_POWER_INTERRUPT_WAKEUPS_PER_MINUTE=240
        IDLE_POWER_IDLE_WAKEUPS_PER_MINUTE=240
        \(function)
        summarize_idle_power \(shellQuote(samples.path))
        """)
        return (result.exitCode, result.standardError + result.standardOutput)
    }

    private func makeBundle(agentPlist: String, at bundle: URL? = nil) throws -> URL {
        let root: URL
        if let bundle {
            root = bundle
        } else {
            root = try makeTemporaryDirectory(named: "TinyBuddyResidencyBundleTests")
                .appendingPathComponent("TinyBuddy.app")
        }
        let agentDirectory = root
            .appendingPathComponent("Contents/Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
        try Data(agentPlist.utf8).write(
            to: agentDirectory.appendingPathComponent("com.ryukeili.TinyBuddy.resident.plist")
        )
        let executableDirectory = root.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: executableDirectory, withIntermediateDirectories: true)
        try Data("#!/bin/bash\n".utf8).write(to: executableDirectory.appendingPathComponent("TinyBuddy"))
        return root
    }

    /// The job's pid has to be a real process for its kernel-reported text image
    /// to be observable. A real Mach-O executable gives the bundle a provable pid.
    private func startProcess(_ executable: URL, arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        try process.run()
        return process
    }

    private func makeFakeVmmap(paths: [String]) throws -> URL {
        let directory = try makeTemporaryDirectory(named: "TinyBuddyResidencyVmmapTests")
        let url = directory.appendingPathComponent("fake-vmmap.sh")
        let lines = paths.map { "Path:            \($0)" }.joined(separator: "\n")
        try writeExecutable("#!/bin/bash\ncat <<'VMMAP'\n\(lines)\nVMMAP\n", to: url)
        return url
    }

    /// A launchctl stand-in: `print` walks the given pid sequence (then reports
    /// the post-kill pid), and `kill` records the exact arguments it received.
    private func makeRestartLaunchctl(
        executable: URL,
        signalRecord: URL,
        killedMarker: URL,
        beforeKillPids: [String],
        afterKillPid: String
    ) throws -> URL {
        let directory = try makeTemporaryDirectory(named: "TinyBuddyResidencyRestartLaunchctlTests")
        let url = directory.appendingPathComponent("fake-launchctl.sh")
        let assignments = beforeKillPids.enumerated()
            .map { "\($0.offset + 1)) pid=\($0.element) ;;" }
            .joined(separator: "\n")
        try writeExecutable("""
        #!/bin/bash
        case "$1" in
          print)
            if [ -f \(shellQuote(killedMarker.path)) ]; then
              pid=\(afterKillPid)
            else
              count_file=\(shellQuote(killedMarker.path)).count
              count=$(cat "$count_file" 2>/dev/null || printf '0')
              count=$((count + 1))
              printf '%s' "$count" >"$count_file"
              case "$count" in
        \(assignments)
                *) pid=\(beforeKillPids.last ?? "") ;;
              esac
            fi
            cat <<JOB
        state = running
        program = \(executable.path)
        pid = $pid
        JOB
            ;;
          kill)
            printf '%s\n' "$*" >>\(shellQuote(signalRecord.path))
            : >\(shellQuote(killedMarker.path))
            ;;
          *) exit 64 ;;
        esac
        """, to: url)
        return url
    }

    private func runRestartCheck(
        bundle: URL,
        launchctl: URL
    ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
        let script = try scriptSource()
        let functions = try [
            "is_positive_integer",
            "canonical_path",
            "same_path",
            "job_domain",
            "launchd_job_print",
            "launchd_job_field",
            "epoch_from_record_date",
            "record_field",
            "run_restart_check"
        ]
            .map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        let executable = bundle.appendingPathComponent("Contents/MacOS/TinyBuddy")
        return try runBash("""
        set -uo pipefail
        APP_NAME=TinyBuddy
        RESIDENT_LABEL=com.ryukeili.TinyBuddy.resident
        CURRENT_USER_UID=501
        LAUNCHCTL_BIN=\(shellQuote(launchctl.path))
        DATE_BIN=/bin/date
        APP_BUNDLE=\(shellQuote(bundle.path))
        CANONICAL_APP=\(shellQuote(bundle.path))
        APP_EXECUTABLE=\(shellQuote(executable.path))
        RESTART_WAIT_SECONDS=3
        RESTART_POLL_SECONDS=1
        verify_embedded_agent_plist() { return 0; }
        residency_record_dump() {
          printf 'launchSource = agent;\\nlaunchedAt = "%s";\\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S %z')"
        }
        \(functions)
        run_restart_check
        """)
    }

    private func makeFakeCodesign(exitCode: Int) throws -> URL {
        let directory = try makeTemporaryDirectory(named: "TinyBuddyResidencyCodesignTests")
        let url = directory.appendingPathComponent("fake-codesign.sh")
        try writeExecutable("#!/bin/bash\nexit \(exitCode)\n", to: url)
        return url
    }

    private func residencyRecord(
        heartbeatOffset: TimeInterval,
        schemaVersion: Int = 1,
        agentRegistration: String = "enabled",
        dataSourceState: String = "healthy",
        launchSource: String = "agent",
        registeredBundlePath: String? = nil
    ) -> [String: Any] {
        var record: [String: Any] = [
            "schemaVersion": schemaVersion,
            "instanceRole": "primary",
            "launchedAt": Date(timeIntervalSince1970: 1_780_000_000),
            "launchSource": launchSource,
            "lastHeartbeatAt": Date().addingTimeInterval(heartbeatOffset),
            "lastBoundaryCheckAt": Date().addingTimeInterval(heartbeatOffset),
            "lastCommittedDayIdentifier": "2026-08-01",
            "lastCommittedRevision": 12,
            "agentRegistration": agentRegistration,
            "launchCountInWindow": 1,
            "recentLaunchTimestamps": [Date(timeIntervalSince1970: 1_780_000_000)],
            "dataSourceState": dataSourceState
        ]
        if let registeredBundlePath {
            record["registeredBundlePath"] = registeredBundlePath
        }
        return record
    }

    private func makePreferences(record: [String: Any], in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("group.com.ryukeili.TinyBuddy.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["tinybuddy.residency.v1": record],
            format: .binary,
            options: 0
        )
        try data.write(to: url)
        return url
    }

    private func today() throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private func makeFakeVerifier(line: String, exitCode: Int = 0) throws -> URL {
        let directory = try makeTemporaryDirectory(named: "TinyBuddyResidencyVerifierTests")
        let url = directory.appendingPathComponent("fake-verifier.sh")
        try writeExecutable(
            "#!/bin/bash\nprintf '%s\\n' \(shellQuote(line))\nexit \(exitCode)\n",
            to: url
        )
        return url
    }

    private func makeFakeLaunchctl(description: String, exitCode: Int = 0) throws -> URL {
        let directory = try makeTemporaryDirectory(named: "TinyBuddyResidencyLaunchctlTests")
        let url = directory.appendingPathComponent("fake-launchctl.sh")
        let body = description.isEmpty
            ? "#!/bin/bash\nexit \(exitCode)\n"
            : "#!/bin/bash\ncat <<'LAUNCHCTL'\n\(description)\nLAUNCHCTL\nexit \(exitCode)\n"
        try writeExecutable(body, to: url)
        return url
    }

    private func makeFakeLog(lines: [String], exitCode: Int = 0) throws -> URL {
        let directory = try makeTemporaryDirectory(named: "TinyBuddyResidencyLogTests")
        let url = directory.appendingPathComponent("fake-log.sh")
        let payload = lines.joined(separator: "\n")
        let body = "#!/bin/bash\ncat <<'LOGSHOW'\n\(payload)\nLOGSHOW\nexit \(exitCode)\n"
        try writeExecutable(body, to: url)
        return url
    }

    private func scriptSection(
        startingAt startMarker: String,
        endingBefore endMarker: String,
        in script: String
    ) -> String? {
        guard let start = script.range(of: startMarker),
              let end = script.range(of: endMarker, range: start.upperBound..<script.endIndex) else {
            return nil
        }
        return String(script[start.lowerBound..<end.lowerBound])
    }

    private func shellFunction(named name: String, in script: String) -> String? {
        let startMarker = "\(name)() {"
        guard let start = script.range(of: startMarker),
              let end = script.range(of: "\n}\n", range: start.lowerBound..<script.endIndex) else {
            return nil
        }
        return String(script[start.lowerBound..<end.upperBound])
    }

    private func makeTemporaryDirectory(named prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix).\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeExecutable(_ contents: String, to url: URL) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func runBash(_ script: String) throws -> (
        exitCode: Int32,
        standardOutput: String,
        standardError: String
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script]
        let standardError = Pipe()
        let standardOutput = Pipe()
        process.standardError = standardError
        process.standardOutput = standardOutput
        try process.run()
        process.waitUntilExit()
        let errorData = standardError.fileHandleForReading.readDataToEndOfFile()
        let outputData = standardOutput.fileHandleForReading.readDataToEndOfFile()
        return (
            process.terminationStatus,
            String(data: outputData, encoding: .utf8) ?? "",
            String(data: errorData, encoding: .utf8) ?? ""
        )
    }

    private func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
