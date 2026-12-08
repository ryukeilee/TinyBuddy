import Foundation
import XCTest

final class BuildAndRunScriptTests: XCTestCase {
    func testNonreleaseBuildDefaultsToProvisionedSigningOnMacOS15AndLater() throws {
        let signingMode = try XCTUnwrap(
            shellFunction(named: "default_nonrelease_signing_mode", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddySigningModeTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeSwVers = temporaryDirectory.appendingPathComponent("fake-sw-vers.sh")
        try writeExecutable(
            "#!/bin/bash\nprintf '%s\\n' \"$FAKE_MACOS_VERSION\"\n",
            to: fakeSwVers
        )

        func run(version: String) throws -> String {
            let result = try runBash("""
            set -euo pipefail
            SW_VERS_BIN=\(shellQuote(fakeSwVers.path))
            FAKE_MACOS_VERSION=\(shellQuote(version))
            export FAKE_MACOS_VERSION
            \(signingMode)
            default_nonrelease_signing_mode
            """)
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        XCTAssertEqual(try run(version: "14.8.7"), "unsigned")
        XCTAssertEqual(try run(version: "15.0"), "signed")
        XCTAssertEqual(try run(version: "27.0"), "signed")
    }

    func testSignedWidgetRunPreservesXcodeManagedProvisioning() throws {
        let signing = try XCTUnwrap(
            shellFunction(named: "sign_widget_extension_for_run", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddySignedRunTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let verifiedBundle = temporaryDirectory.appendingPathComponent("verified-bundle.txt")
        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let result = try runBash("""
        set -euo pipefail
        SIGNING_MODE=signed
        APP_BUNDLE=\(shellQuote(app.path))
        verify_release_bundle() { printf '%s\\n' "$1" >\(shellQuote(verifiedBundle.path)); }
        resolve_local_code_sign_identity() { exit 91; }
        \(signing)
        sign_widget_extension_for_run
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(
            try String(contentsOf: verifiedBundle, encoding: .utf8),
            "\(app.path)\n"
        )
        XCTAssertTrue(result.standardOutput.contains("preserved Xcode-managed Widget and App Group signing"))
    }

    func testManualWidgetSigningFailsClosedOnMacOS15AndLater() throws {
        let compatibility = try XCTUnwrap(
            shellFunction(named: "require_local_signing_host_compatibility", in: try buildAndRunScript())
        )
        let signing = try XCTUnwrap(
            shellFunction(named: "sign_widget_extension_for_run", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddySigningCompatibilityTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeSwVers = temporaryDirectory.appendingPathComponent("fake-sw-vers.sh")
        try writeExecutable(
            "#!/bin/bash\nprintf '%s\\n' 27.0\n",
            to: fakeSwVers
        )
        let result = try runBash("""
        set -euo pipefail
        SIGNING_MODE=unsigned
        SW_VERS_BIN=\(shellQuote(fakeSwVers.path))
        \(compatibility)
        \(signing)
        sign_widget_extension_for_run
        """)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("profile-free local signing cannot preserve"))
        XCTAssertTrue(result.standardError.contains("TINYBUDDY_SIGNING_MODE=signed"))
    }

    func testProvisioningProfileMustAuthorizeTheExactAppGroupAndBundle() throws {
        let verifier = try XCTUnwrap(
            shellFunction(named: "verify_provisioned_app_group", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyProfileContractTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeSecurity = temporaryDirectory.appendingPathComponent("fake-security.sh")
        let fakePlistBuddy = temporaryDirectory.appendingPathComponent("fake-plist-buddy.sh")
        let profile = temporaryDirectory.appendingPathComponent("embedded.provisionprofile")
        try Data().write(to: profile)
        try writeExecutable("#!/bin/bash\ncat /dev/null\n", to: fakeSecurity)
        try writeExecutable(
            """
            #!/bin/bash
            case "$*" in
              *application-identifier*) printf '%s\\n' "$FAKE_PROFILE_APP_ID" ;;
              *application-groups*) printf '%s\\n' "$FAKE_PROFILE_GROUPS" ;;
              *) exit 64 ;;
            esac
            """,
            to: fakePlistBuddy
        )

        func run(appID: String, groups: String) throws -> (Int32, String) {
            let result = try runBash("""
            set -euo pipefail
            SECURITY_BIN=\(shellQuote(fakeSecurity.path))
            PLIST_BUDDY_BIN=\(shellQuote(fakePlistBuddy.path))
            EXPECTED_TEAM_ID=JYL9G28DP3
            APP_GROUP_ID=group.com.ryukeili.TinyBuddy
            FAKE_PROFILE_APP_ID=\(shellQuote(appID))
            FAKE_PROFILE_GROUPS=\(shellQuote(groups))
            export FAKE_PROFILE_APP_ID FAKE_PROFILE_GROUPS
            \(verifier)
            verify_provisioned_app_group \(shellQuote(profile.path)) com.ryukeili.TinyBuddy app
            """)
            return (result.exitCode, result.standardError)
        }

        XCTAssertEqual(
            try run(
                appID: "JYL9G28DP3.com.ryukeili.TinyBuddy",
                groups: "group.com.ryukeili.TinyBuddy"
            ).0,
            0
        )
        let wrongGroup = try run(
            appID: "JYL9G28DP3.com.ryukeili.TinyBuddy",
            groups: "group.other.TinyBuddy"
        )
        XCTAssertEqual(wrongGroup.0, 1)
        XCTAssertTrue(wrongGroup.1.contains("does not authorize the expected App Group"))
        let wrongBundle = try run(
            appID: "JYL9G28DP3.com.other.App",
            groups: "group.com.ryukeili.TinyBuddy"
        )
        XCTAssertEqual(wrongBundle.0, 1)
        XCTAssertTrue(wrongBundle.1.contains("unexpected application identifier"))
    }

    func testDailyInstallerUsesProvisionedSigningAndChecksWidgetRegistration() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let preflightOffset = try XCTUnwrap(installer.range(of: "\nverify_widget_registration_preflight\n")?.lowerBound)
            .utf16Offset(in: installer)
        let buildOffset = try XCTUnwrap(installer.range(of: "\"$XCODEBUILD_BIN\" -project")?.lowerBound)
            .utf16Offset(in: installer)
        let widgetVerificationOffset = try XCTUnwrap(
            installer.range(of: "\nverify_built_widget_extension\nok \"构建完成: $BUILD_APP\"")?.lowerBound
        ).utf16Offset(in: installer)
        let installOffset = try XCTUnwrap(installer.range(of: "# ── 3. 安装")?.lowerBound)
            .utf16Offset(in: installer)

        XCTAssertLessThan(preflightOffset, buildOffset)
        XCTAssertLessThan(widgetVerificationOffset, installOffset)
        XCTAssertTrue(installer.contains("-allowProvisioningUpdates"))
        XCTAssertTrue(installer.contains("verify_provisioned_app_group \"$BUILD_APP\" \"$BUNDLE_ID\""))
        XCTAssertTrue(installer.contains("verify_provisioned_app_group \"$widget\" \"$WIDGET_BUNDLE_ID\""))
        XCTAssertTrue(installer.contains("verify_built_widget_extension"))
        XCTAssertTrue(installer.contains("INSTALL_COMMITTED=1"))
        XCTAssertFalse(installer.contains("pluginkit -a \"$INSTALL_APP/Contents/PlugIns/\"*.appex 2>/dev/null || true"))
    }

    func testDailyInstallerRefusesDuplicateWidgetRegistrationsBeforeChangingInstall() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let registeredPaths = try XCTUnwrap(shellFunction(named: "registered_widget_paths", in: installer))
        let preflight = try XCTUnwrap(shellFunction(named: "verify_widget_registration_preflight", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerRegistrationPreflightTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let installedApp = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let currentWidget = installedApp.appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        let oldWidget = temporaryDirectory.appendingPathComponent(
            "TinyBuddy.app.backup/Contents/PlugIns/TinyBuddyWidgetExtension.appex"
        )
        let fakePlugInKit = temporaryDirectory.appendingPathComponent("fake-pluginkit.sh")
        try FileManager.default.createDirectory(at: currentWidget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oldWidget, withIntermediateDirectories: true)
        try writeExecutable(
            """
            #!/bin/bash
            printf 'id-a\\tmeta-a\\t%s\\n' "$CURRENT_WIDGET_PATH"
            printf 'id-b\\tmeta-b\\t%s\\n' "$OLD_WIDGET_PATH"
            """,
            to: fakePlugInKit
        )
        let result = try runBash("""
        set -euo pipefail
        PLUGINKIT_BIN=\(shellQuote(fakePlugInKit.path))
        WIDGET_BUNDLE_ID=com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension
        INSTALL_APP=\(shellQuote(installedApp.path))
        CURRENT_WIDGET_PATH=\(shellQuote(currentWidget.path))
        OLD_WIDGET_PATH=\(shellQuote(oldWidget.path))
        export CURRENT_WIDGET_PATH OLD_WIDGET_PATH
        WIDGET_REGISTRATION_PRESERVED=0
        fail() { echo "$*" >&2; return 1; }
        \(registeredPaths)
        \(preflight)
        registered_widget_paths
        verify_widget_registration_preflight
        """)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("注册状态不唯一或路径不匹配"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentWidget.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldWidget.path))
    }

    func testDailyInstallerPreflightIgnoresThisBuildsOwnWidgetRegistration() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let canonicalizer = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: installer)
        )
        let registeredPaths = try XCTUnwrap(shellFunction(named: "registered_widget_paths", in: installer))
        let preflight = try XCTUnwrap(shellFunction(named: "verify_widget_registration_preflight", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerBuildArtifactTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        // APP_BUNDLE is reached through a symlinked alias while the recorded registry
        // rows carry the physical path, so both sides have to be normalized.
        let physicalRoot = temporaryDirectory.appendingPathComponent("physical")
        let aliasRoot = temporaryDirectory.appendingPathComponent("alias")
        let buildApp = aliasRoot.appendingPathComponent("DerivedData/Build/Products/Debug/TinyBuddy.app")
        let buildArtifactRecord = physicalRoot
            .appendingPathComponent("DerivedData/Build/Products/Debug/TinyBuddy.app")
            .appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        let installedApp = physicalRoot.appendingPathComponent("Applications/TinyBuddy.app")
        let installedAppex = installedApp
            .appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        try FileManager.default.createDirectory(at: buildArtifactRecord, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: aliasRoot, withDestinationURL: physicalRoot)
        let fakePlugInKit = temporaryDirectory.appendingPathComponent("fake-pluginkit.sh")
        let commandLog = temporaryDirectory.appendingPathComponent("pluginkit-commands.log")
        try writeExecutable(
            """
            #!/bin/bash
            printf '%s\n' "$*" >>"$PLUGINKIT_COMMAND_LOG"
            case "$1" in
              -m)
                while IFS= read -r row; do
                  if [ -z "$row" ]; then
                    continue
                  fi
                  printf 'record-x\\tmetadata-x\\t%s\\n' "$row"
                done <"$PLUGINKIT_RECORDS"
                ;;
              *) exit 64 ;;
            esac
            """,
            to: fakePlugInKit
        )

        func run(
            records: [String],
            existingInstall: Bool
        ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            let recordsFile = temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString).txt")
            try Data(records.map { "\($0)\n" }.joined().utf8).write(to: recordsFile)
            if existingInstall {
                try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)
            }
            return try runBash("""
            set -euo pipefail
            PLUGINKIT_BIN=\(shellQuote(fakePlugInKit.path))
            PLUGINKIT_RECORDS=\(shellQuote(recordsFile.path))
            PLUGINKIT_COMMAND_LOG=\(shellQuote(commandLog.path))
            export PLUGINKIT_RECORDS PLUGINKIT_COMMAND_LOG
            WIDGET_BUNDLE_ID=com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension
            BUILD_APP=\(shellQuote(buildApp.path))
            INSTALL_APP=\(shellQuote(installedApp.path))
            WIDGET_REGISTRATION_PRESERVED=0
            fail() { echo "$*" >&2; return 1; }
            \(canonicalizer)
            \(registeredPaths)
            \(preflight)
            if verify_widget_registration_preflight; then
              printf 'preflight=accepted preserved=%s\n' "$WIDGET_REGISTRATION_PRESERVED"
            else
              printf 'preflight=rejected preserved=%s\n' "$WIDGET_REGISTRATION_PRESERVED"
            fi
            """)
        }

        // Only the build product is registered and nothing is installed yet: the clean
        // install must proceed without claiming an existing installation record.
        let cleanInstall = try run(records: [buildArtifactRecord.path], existingInstall: false)
        XCTAssertEqual(cleanInstall.exitCode, 0, cleanInstall.standardError)
        XCTAssertEqual(cleanInstall.standardOutput, "preflight=accepted preserved=0\n")
        XCTAssertTrue(cleanInstall.standardError.contains(
            "忽略本次构建产物的 WidgetKit 注册记录"
        ))

        // The installed app already has its own unique record: it is preserved even
        // though the build product is registered alongside it.
        let preserved = try run(
            records: [buildArtifactRecord.path, installedAppex.path],
            existingInstall: true
        )
        XCTAssertEqual(preserved.exitCode, 0, preserved.standardError)
        XCTAssertEqual(preserved.standardOutput, "preflight=accepted preserved=1\n")
        XCTAssertTrue(preserved.standardError.contains("忽略本次构建产物的 WidgetKit 注册记录"))

        // The judgment itself never touches the registry.
        let commands = try String(contentsOf: commandLog, encoding: .utf8)
        XCTAssertFalse(commands.contains("-a "))
        XCTAssertFalse(commands.contains("-r "))
        XCTAssertTrue(commands.split(separator: "\n").allSatisfy { $0.hasPrefix("-m ") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: buildArtifactRecord.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedApp.path))

        // The preflight and the post-install uniqueness check share this one view.
        XCTAssertTrue(installer.contains("paths=\"$(registered_widget_paths)\""))
        XCTAssertTrue(installer.contains("registered_after_install=\"$(registered_widget_paths)\""))
    }

    func testDailyInstallerPreflightKeepsFailClosedForOtherRecordsAlongsideTheBuildArtifact() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let canonicalizer = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: installer)
        )
        let registeredPaths = try XCTUnwrap(shellFunction(named: "registered_widget_paths", in: installer))
        let preflight = try XCTUnwrap(shellFunction(named: "verify_widget_registration_preflight", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerBuildArtifactTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let buildApp = temporaryDirectory.appendingPathComponent("DerivedData/Build/Products/Debug/TinyBuddy.app")
        let buildArtifactRecord = buildApp
            .appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        let installedApp = temporaryDirectory.appendingPathComponent("Applications/TinyBuddy.app")
        let installedAppex = installedApp
            .appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        try FileManager.default.createDirectory(at: buildArtifactRecord, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)
        let fakePlugInKit = temporaryDirectory.appendingPathComponent("fake-pluginkit.sh")
        try writeExecutable(
            """
            #!/bin/bash
            while IFS= read -r row; do
              if [ -z "$row" ]; then
                continue
              fi
              printf 'record-x\\tmetadata-x\\t%s\\n' "$row"
            done <"$PLUGINKIT_RECORDS"
            """,
            to: fakePlugInKit
        )

        func run(records: [String]) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            let recordsFile = temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString).txt")
            try Data(records.map { "\($0)\n" }.joined().utf8).write(to: recordsFile)
            return try runBash("""
            set -euo pipefail
            PLUGINKIT_BIN=\(shellQuote(fakePlugInKit.path))
            PLUGINKIT_RECORDS=\(shellQuote(recordsFile.path))
            export PLUGINKIT_RECORDS
            WIDGET_BUNDLE_ID=com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension
            BUILD_APP=\(shellQuote(buildApp.path))
            INSTALL_APP=\(shellQuote(installedApp.path))
            WIDGET_REGISTRATION_PRESERVED=0
            fail() { echo "$*" >&2; return 1; }
            \(canonicalizer)
            \(registeredPaths)
            \(preflight)
            if verify_widget_registration_preflight; then
              printf 'preflight=accepted preserved=%s\n' "$WIDGET_REGISTRATION_PRESERVED"
            else
              printf 'preflight=rejected preserved=%s\n' "$WIDGET_REGISTRATION_PRESERVED"
            fi
            """)
        }

        // The build product is the only record while an install exists: the missing
        // installation record must still fail closed.
        let missing = try run(records: [buildArtifactRecord.path])
        XCTAssertEqual(missing.exitCode, 0, missing.standardError)
        XCTAssertEqual(missing.standardOutput, "preflight=rejected preserved=0\n")
        XCTAssertTrue(missing.standardError.contains("注册状态不唯一或路径不匹配"))

        // A stale record and a duplicated installed record stay blocking even though
        // the build product is filtered out.
        for records in [
            [buildArtifactRecord.path, installedAppex.path, "/tmp/stale-tinybuddy-widget.appex"],
            [buildArtifactRecord.path, installedAppex.path, installedAppex.path]
        ] {
            let result = try run(records: records)
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            XCTAssertEqual(result.standardOutput, "preflight=rejected preserved=0\n")
            XCTAssertTrue(result.standardError.contains("注册状态不唯一或路径不匹配"))
        }
    }

    func testDailyInstallerPreflightKeepsFailClosedForASymlinkDotDotAliasOfTheBuildArtifact() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let canonicalizer = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: installer)
        )
        let registeredPaths = try XCTUnwrap(shellFunction(named: "registered_widget_paths", in: installer))
        let preflight = try XCTUnwrap(shellFunction(named: "verify_widget_registration_preflight", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerDotDotAliasTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        // A stale registration can reach this build's artifact only after textual folding
        // of `..` through a symlinked alias. The path it physically denotes does not exist
        // at all, so only physical resolution can tell it apart from the build artifact.
        // The symlink is created here instead of relying on the host's /var layout so the
        // counterexample stays deterministic.
        let dotDotAliasTarget = temporaryDirectory.appendingPathComponent("nested/deep")
        let dotDotAlias = temporaryDirectory.appendingPathComponent("deep-alias")
        let buildArtifactRelativePath = "DerivedData/Build/Products/Debug/TinyBuddy.app/Contents/PlugIns/TinyBuddyWidgetExtension.appex"
        let buildArtifactRecord = temporaryDirectory.appendingPathComponent(buildArtifactRelativePath)
        let installedApp = temporaryDirectory.appendingPathComponent("Applications/TinyBuddy.app")
        let installedAppex = installedApp
            .appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        try FileManager.default.createDirectory(at: dotDotAliasTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dotDotAlias, withDestinationURL: dotDotAliasTarget)
        try FileManager.default.createDirectory(at: buildArtifactRecord, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installedAppex, withIntermediateDirectories: true)

        // `<temp>/deep-alias/..` textually folds to `<temp>` but physically resolves to
        // `<temp>/nested`, so this record must not be mistaken for the build artifact.
        let dotDotAliasRecord = "\(dotDotAlias.path)/../\(buildArtifactRelativePath)"
        XCTAssertEqual(
            URL(fileURLWithPath: dotDotAliasRecord).standardized.path,
            buildArtifactRecord.path,
            "the textual fold of `..` is what makes this record look like the build artifact"
        )
        let physicalTarget = temporaryDirectory
            .appendingPathComponent("nested")
            .appendingPathComponent(buildArtifactRelativePath)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: physicalTarget.path),
            "premise: the record denotes a path that does not physically exist"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: buildArtifactRecord.path))

        let fakePlugInKit = temporaryDirectory.appendingPathComponent("fake-pluginkit.sh")
        let commandLog = temporaryDirectory.appendingPathComponent("pluginkit-commands.log")
        try writeExecutable(
            """
            #!/bin/bash
            printf '%s\n' "$*" >>"$PLUGINKIT_COMMAND_LOG"
            case "$1" in
              -m)
                while IFS= read -r row; do
                  if [ -z "$row" ]; then
                    continue
                  fi
                  printf 'record-x\\tmetadata-x\\t%s\n' "$row"
                done <"$PLUGINKIT_RECORDS"
                ;;
              *) exit 64 ;;
            esac
            """,
            to: fakePlugInKit
        )

        func run(
            records: [String],
            canonicalFilesystemPath: String
        ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            let recordsFile = temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString).txt")
            try Data(records.map { "\($0)\n" }.joined().utf8).write(to: recordsFile)
            return try runBash("""
            set -euo pipefail
            PLUGINKIT_BIN=\(shellQuote(fakePlugInKit.path))
            PLUGINKIT_RECORDS=\(shellQuote(recordsFile.path))
            PLUGINKIT_COMMAND_LOG=\(shellQuote(commandLog.path))
            export PLUGINKIT_RECORDS PLUGINKIT_COMMAND_LOG
            WIDGET_BUNDLE_ID=com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension
            BUILD_APP=\(shellQuote(temporaryDirectory.appendingPathComponent("DerivedData/Build/Products/Debug/TinyBuddy.app").path))
            INSTALL_APP=\(shellQuote(installedApp.path))
            WIDGET_REGISTRATION_PRESERVED=0
            fail() { echo "$*" >&2; return 1; }
            \(canonicalFilesystemPath)
            \(registeredPaths)
            \(preflight)
            if verify_widget_registration_preflight; then
              printf 'preflight=accepted preserved=%s\n' "$WIDGET_REGISTRATION_PRESERVED"
            else
              printf 'preflight=rejected preserved=%s\n' "$WIDGET_REGISTRATION_PRESERVED"
            fi
            """)
        }

        // An existing install with exactly one recorded path: the stale dot-dot alias must
        // keep failing closed instead of being filtered out as this build's artifact.
        let rejected = try run(
            records: [dotDotAliasRecord, installedAppex.path],
            canonicalFilesystemPath: canonicalizer
        )
        XCTAssertEqual(rejected.exitCode, 0, rejected.standardError)
        XCTAssertEqual(rejected.standardOutput, "preflight=rejected preserved=0\n")
        XCTAssertTrue(rejected.standardError.contains("注册状态不唯一或路径不匹配"))
        XCTAssertFalse(rejected.standardError.contains("忽略本次构建产物的 WidgetKit 注册记录"))

        // Reconstructing the pre-fix helper (a logical `cd` that folds `..` textually)
        // proves the counterexample is real and that this fix is what blocks it. The
        // assertion also pins the physical form: reverting the script breaks it here.
        let logicalDirectoryChangeVariant = canonicalizer.replacingOccurrences(
            of: "cd -P -- \"$path\"",
            with: "cd \"$path\""
        )
        XCTAssertNotEqual(
            logicalDirectoryChangeVariant,
            canonicalizer,
            "canonical_filesystem_path must resolve its ancestor with `cd -P --`"
        )
        let beforeFix = try run(
            records: [dotDotAliasRecord, installedAppex.path],
            canonicalFilesystemPath: logicalDirectoryChangeVariant
        )
        XCTAssertEqual(beforeFix.exitCode, 0, beforeFix.standardError)
        XCTAssertEqual(beforeFix.standardOutput, "preflight=accepted preserved=1\n")
        XCTAssertTrue(beforeFix.standardError.contains("忽略本次构建产物的 WidgetKit 注册记录"))

        // The judgment never mutates the registry.
        let commands = try String(contentsOf: commandLog, encoding: .utf8)
        XCTAssertFalse(commands.contains("-a "))
        XCTAssertFalse(commands.contains("-r "))
        XCTAssertTrue(commands.split(separator: "\n").allSatisfy { $0.hasPrefix("-m ") })
    }

    func testDailyInstallerPostInstallRegistrationCheckFailsClosedWhenTheRecordNeverAppears() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        // The post-install check is inline script text rather than a function, so the real
        // `pluginkit -a` / `lsregister` calls it follows cannot be executed here without
        // touching the host LaunchServices/PlugInKit registry. This runs the literal guard
        // text extracted from the script against a stub query instead, and separately pins
        // that the guard still follows the registration attempt in the script.
        let guardText = try XCTUnwrap(
            scriptSection(
                startingAt: "registered_after_install=\"$(registered_widget_paths)\"",
                endingBefore: "ok \"已安装: $INSTALL_APP\"",
                in: installer
            )
        )
        XCTAssertTrue(guardText.contains("[ \"$registered_count\" -eq 1 ]"))
        XCTAssertTrue(guardText.contains(
            "[ \"$registered_after_install\" = \"$INSTALL_APP/Contents/PlugIns/TinyBuddyWidgetExtension.appex\" ]"
        ))
        let registrationAttempt = "\"$PLUGINKIT_BIN\" -a \"$INSTALL_APP/Contents/PlugIns/\"*.appex"
        XCTAssertTrue(installer.contains(registrationAttempt))
        let registrationAttemptOffset = try XCTUnwrap(installer.range(of: registrationAttempt)?.lowerBound)
        let guardOffset = try XCTUnwrap(installer.range(of: guardText)?.lowerBound)
        XCTAssertLessThan(
            registrationAttemptOffset,
            guardOffset,
            "the post-install uniqueness check must follow the registration attempt"
        )

        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerPostInstallGuardTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let installedApp = temporaryDirectory.appendingPathComponent("Applications/TinyBuddy.app")
        let installedAppex = installedApp
            .appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)

        // `pluginkit -a` is gone here, so the stub only reports what a query would answer
        // after a successful registration that failed to create the target record.
        func run(records: [String]) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            let reporting = (records.map { "printf '%s\\n' \(shellQuote($0))" } + [":"]).joined(separator: "\n")
            return try runBash("""
            set -euo pipefail
            INSTALL_APP=\(shellQuote(installedApp.path))
            post_install_failed=0
            fail() { printf '%s\n' "$*" >&2; post_install_failed=1; }
            registered_widget_paths() {
            \(reporting)
            }
            \(guardText)
            if [ "$post_install_failed" -eq 0 ]; then
              printf 'post-install=accepted\n'
            else
              printf 'post-install=rejected\n'
            fi
            """)
        }

        // The registration command succeeded but the target record never appears: the
        // install must fail instead of reporting success on an empty registry.
        let neverAppears = try run(records: [])
        XCTAssertEqual(neverAppears.exitCode, 0, neverAppears.standardError)
        XCTAssertEqual(neverAppears.standardOutput, "post-install=rejected\n")
        XCTAssertTrue(neverAppears.standardError.contains("安装后 WidgetKit 注册未唯一指向当前 App"))

        let unique = try run(records: [installedAppex.path])
        XCTAssertEqual(unique.exitCode, 0, unique.standardError)
        XCTAssertEqual(unique.standardOutput, "post-install=accepted\n")

        for records in [[installedAppex.path, installedAppex.path], ["/tmp/stale-tinybuddy-widget.appex"]] {
            let rejected = try run(records: records)
            XCTAssertEqual(rejected.exitCode, 0, rejected.standardError)
            XCTAssertEqual(rejected.standardOutput, "post-install=rejected\n")
        }
    }

    func testDailyInstallerRestoresPreviousAppWhenInstallFailsBeforeCommit() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let cleanup = try XCTUnwrap(shellFunction(named: "cleanup", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerRollbackTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let installParent = temporaryDirectory.appendingPathComponent("Applications")
        let installedApp = installParent.appendingPathComponent("TinyBuddy.app")
        let backupDirectory = installParent.appendingPathComponent(".TinyBuddy-backup.test")
        let backupApp = backupDirectory.appendingPathComponent("TinyBuddy.app")
        let profileDirectory = temporaryDirectory.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)

        let newMarker = installedApp.appendingPathComponent("version.txt")
        let oldMarker = backupApp.appendingPathComponent("version.txt")
        let profileMarker = profileDirectory.appendingPathComponent("profile.plist")
        try Data("new".utf8).write(to: newMarker)
        try Data("old".utf8).write(to: oldMarker)
        try Data("temporary profile".utf8).write(to: profileMarker)

        let result = try runBash("""
        set -euo pipefail
        APP_NAME=TinyBuddy
        INSTALL_APP=\(shellQuote(installedApp.path))
        BACKUP_DIR=\(shellQuote(backupDirectory.path))
        PROFILE_TEMP_DIR=\(shellQuote(profileDirectory.path))
        INSTALL_APP_CREATED=1
        INSTALL_COMMITTED=0
        \(cleanup)
        trap cleanup EXIT
        false
        """)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertEqual(
            try String(contentsOf: installedApp.appendingPathComponent("version.txt"), encoding: .utf8),
            "old"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: profileDirectory.path))
    }

    func testDailyInstallerProfileVerifierRequiresExactAppGroupAndBundle() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let verifier = try XCTUnwrap(shellFunction(named: "verify_provisioned_app_group", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerProfileContractTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let profile = app.appendingPathComponent("Contents/embedded.provisionprofile")
        let profileDirectory = temporaryDirectory.appendingPathComponent("decoded-profile")
        try FileManager.default.createDirectory(
            at: profile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        try Data().write(to: profile)

        let fakeSecurity = temporaryDirectory.appendingPathComponent("fake-security.sh")
        let fakePlistBuddy = temporaryDirectory.appendingPathComponent("fake-plist-buddy.sh")
        try writeExecutable(
            """
            #!/bin/bash
            printf 'decoded profile\\n'
            """,
            to: fakeSecurity
        )
        try writeExecutable(
            """
            #!/bin/bash
            case "$*" in
              *application-identifier*) printf '%s\\n' "$FAKE_PROFILE_APP_ID" ;;
              *application-groups*) printf '%s\\n' "$FAKE_PROFILE_GROUPS" ;;
              *) exit 64 ;;
            esac
            """,
            to: fakePlistBuddy
        )

        func run(applicationIdentifier: String, groups: String) throws -> (Int32, String) {
            let result = try runBash("""
            set -euo pipefail
            DEVELOPMENT_TEAM=JYL9G28DP3
            APP_GROUP=group.com.ryukeili.TinyBuddy
            SECURITY_BIN=\(shellQuote(fakeSecurity.path))
            PLIST_BUDDY_BIN=\(shellQuote(fakePlistBuddy.path))
            PROFILE_TEMP_DIR=\(shellQuote(profileDirectory.path))
            FAKE_PROFILE_APP_ID=\(shellQuote(applicationIdentifier))
            FAKE_PROFILE_GROUPS=\(shellQuote(groups))
            export FAKE_PROFILE_APP_ID FAKE_PROFILE_GROUPS
            fail() { printf '%s\\n' "$*" >&2; exit 1; }
            \(verifier)
            verify_provisioned_app_group \(shellQuote(app.path)) com.ryukeili.TinyBuddy
            """)
            return (result.exitCode, result.standardError)
        }

        XCTAssertEqual(
            try run(
                applicationIdentifier: "JYL9G28DP3.com.ryukeili.TinyBuddy",
                groups: "group.com.ryukeili.TinyBuddy"
            ).0,
            0
        )
        let wrongGroup = try run(
            applicationIdentifier: "JYL9G28DP3.com.ryukeili.TinyBuddy",
            groups: "group.example.Other"
        )
        XCTAssertEqual(wrongGroup.0, 1)
        XCTAssertTrue(wrongGroup.1.contains("provisioning profile 未授权预期 App Group"))
        let wrongBundle = try run(
            applicationIdentifier: "JYL9G28DP3.com.example.Other",
            groups: "group.com.ryukeili.TinyBuddy"
        )
        XCTAssertEqual(wrongBundle.0, 1)
        XCTAssertTrue(wrongBundle.1.contains("provisioning profile 的应用标识不匹配"))
    }

    func testDailyInstallerRemovesPreviousBundleOnlyAfterCommit() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let cleanup = try XCTUnwrap(shellFunction(named: "cleanup", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerCommitTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let installParent = temporaryDirectory.appendingPathComponent("Applications")
        let installedApp = installParent.appendingPathComponent("TinyBuddy.app")
        let backupDirectory = installParent.appendingPathComponent(".TinyBuddy-backup.test")
        let backupApp = backupDirectory.appendingPathComponent("TinyBuddy.app")
        try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupApp, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: installedApp.appendingPathComponent("version.txt"))
        try Data("old".utf8).write(to: backupApp.appendingPathComponent("version.txt"))

        let result = try runBash("""
        set -euo pipefail
        APP_NAME=TinyBuddy
        INSTALL_APP=\(shellQuote(installedApp.path))
        BACKUP_DIR=\(shellQuote(backupDirectory.path))
        PROFILE_TEMP_DIR=""
        INSTALL_APP_CREATED=1
        INSTALL_COMMITTED=1
        \(cleanup)
        trap cleanup EXIT
        exit 0
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(
            try String(contentsOf: installedApp.appendingPathComponent("version.txt"), encoding: .utf8),
            "new"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    func testDailyInstallerRequiresOneWidgetKitExtensionWithExpectedIdentity() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let verifier = try XCTUnwrap(shellFunction(named: "verify_built_widget_extension", in: installer))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyBuiltWidgetContractTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let widget = temporaryDirectory
            .appendingPathComponent("TinyBuddy.app/Contents/PlugIns/TinyBuddyWidgetExtension.appex/Contents/Info.plist")
        try FileManager.default.createDirectory(
            at: widget.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: widget)
        let fakePlistBuddy = temporaryDirectory.appendingPathComponent("fake-plist-buddy.sh")
        try writeExecutable(
            """
            #!/bin/bash
            case "$*" in
              *CFBundleIdentifier*) printf '%s\\n' "$FAKE_WIDGET_BUNDLE_ID" ;;
              *NSExtensionPointIdentifier*) printf '%s\\n' "$FAKE_WIDGET_EXTENSION_POINT" ;;
              *) exit 64 ;;
            esac
            """,
            to: fakePlistBuddy
        )

        func run(bundleID: String, extensionPoint: String) throws -> (Int32, String) {
            let result = try runBash("""
            set -euo pipefail
            BUILD_APP=\(shellQuote(temporaryDirectory.appendingPathComponent("TinyBuddy.app").path))
            PLIST_BUDDY_BIN=\(shellQuote(fakePlistBuddy.path))
            WIDGET_BUNDLE_ID=com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension
            FAKE_WIDGET_BUNDLE_ID=\(shellQuote(bundleID))
            FAKE_WIDGET_EXTENSION_POINT=\(shellQuote(extensionPoint))
            export FAKE_WIDGET_BUNDLE_ID FAKE_WIDGET_EXTENSION_POINT
            fail() { printf '%s\\n' "$*" >&2; exit 1; }
            \(verifier)
            verify_built_widget_extension
            """)
            return (result.exitCode, result.standardError)
        }

        XCTAssertEqual(
            try run(
                bundleID: "com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension",
                extensionPoint: "com.apple.widgetkit-extension"
            ).0,
            0
        )
        let wrongBundle = try run(
            bundleID: "com.example.WrongWidget",
            extensionPoint: "com.apple.widgetkit-extension"
        )
        XCTAssertEqual(wrongBundle.0, 1)
        XCTAssertTrue(wrongBundle.1.contains("bundle identifier 不匹配"))
        let wrongExtensionPoint = try run(
            bundleID: "com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension",
            extensionPoint: "com.apple.share-services"
        )
        XCTAssertEqual(wrongExtensionPoint.0, 1)
        XCTAssertTrue(wrongExtensionPoint.1.contains("不是预期的 WidgetKit 扩展"))

        let secondWidgetInfo = temporaryDirectory.appendingPathComponent(
            "TinyBuddy.app/Contents/PlugIns/SecondWidget.appex/Contents/Info.plist"
        )
        try FileManager.default.createDirectory(
            at: secondWidgetInfo.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: secondWidgetInfo)
        let duplicateWidget = try run(
            bundleID: "com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension",
            extensionPoint: "com.apple.widgetkit-extension"
        )
        XCTAssertEqual(duplicateWidget.0, 1)
        XCTAssertTrue(duplicateWidget.1.contains("必须包含且只包含一个 Widget 扩展"))

        try FileManager.default.removeItem(at: widget.deletingLastPathComponent().deletingLastPathComponent())
        try FileManager.default.removeItem(at: secondWidgetInfo.deletingLastPathComponent().deletingLastPathComponent())
        let missingWidget = try run(
            bundleID: "com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension",
            extensionPoint: "com.apple.widgetkit-extension"
        )
        XCTAssertEqual(missingWidget.0, 1)
        XCTAssertTrue(missingWidget.1.contains("必须包含且只包含一个 Widget 扩展"))
    }

    func testAppConfigurationProhibitsConcurrentSemanticWriters() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let infoPlistData = try Data(contentsOf: repositoryURL
            .appendingPathComponent("Resources/TinyBuddyApp/Info.plist"))
        let infoPlist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: infoPlistData, format: nil)
                as? [String: Any]
        )
        let project = try String(
            contentsOf: repositoryURL.appendingPathComponent("project.yml"),
            encoding: .utf8
        )

        XCTAssertEqual(infoPlist["LSMultipleInstancesProhibited"] as? Bool, true)
        XCTAssertTrue(project.contains("LSMultipleInstancesProhibited: true"))
    }

    func testXcodeAndSwiftPackageUseSwift6LanguageMode() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let project = try String(
            contentsOf: repositoryURL.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        let package = try String(
            contentsOf: repositoryURL.appendingPathComponent("Package.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(project.contains("SWIFT_VERSION: \"6.0\""))
        XCTAssertTrue(package.contains("// swift-tools-version: 6.0"))
        XCTAssertTrue(package.contains(".swiftLanguageMode(.v6)"))
    }

    func testOptionalGitPreRefreshWarnsAndReturnsSuccessWhenRefreshFails() throws {
        let script = try buildAndRunScript()
        let function = try XCTUnwrap(
            shellFunction(named: "run_optional_git_pre_refresh", in: script),
            "build_and_run.sh must define an optional pre-refresh wrapper"
        )
        let probe = """
        update_git_completion_count() { return 23; }
        \(function)
        run_optional_git_pre_refresh
        """

        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.standardError.contains("warning: git pre-refresh failed with exit code 23"))
        XCTAssertTrue(result.standardError.contains("continuing"))
    }

    func testRunModesUseOptionalPreRefreshButReleaseModesRelyOnSandboxApp() throws {
        let script = try buildAndRunScript()

        XCTAssertTrue(modeBlock("run", in: script).contains("run_optional_git_pre_refresh"))
        XCTAssertTrue(modeBlock("--verify|verify", in: script).contains("run_optional_git_pre_refresh"))
        XCTAssertFalse(modeBlock("release-install|--release-install", in: script).contains("run_optional_git_pre_refresh"))
        XCTAssertFalse(modeBlock("release-verify|--release-verify", in: script).contains("run_optional_git_pre_refresh"))
    }

    func testXcodeBuildDefaultsToBoundedSummaryOutputWithVerboseOptOut() throws {
        let script = try buildAndRunScript()
        let function = try XCTUnwrap(
            shellFunction(named: "run_xcode_build", in: script)
        )

        XCTAssertTrue(script.contains("BUILD_LOG_MODE=\"${TINYBUDDY_BUILD_LOG_MODE:-summary}\""))
        XCTAssertTrue(function.contains("verbose)"))
        XCTAssertTrue(function.contains(">\"$log_file\" 2>&1"))
        XCTAssertTrue(function.contains("/usr/bin/tail -n 80"))
        XCTAssertTrue(function.contains("$BUILD_FAILURE_TAIL_LINES"))
        XCTAssertTrue(function.contains("full log:"))
    }

    func testXcodeBuildSummaryKeepsFullLogButBoundsFailureOutput() throws {
        let function = try XCTUnwrap(
            shellFunction(named: "run_xcode_build", in: try buildAndRunScript())
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TinyBuddyBuildLogTests.\(UUID().uuidString)")
        let fakeXcodebuild = temporaryDirectory.appendingPathComponent("fake-xcodebuild.sh")
        let logDirectory = temporaryDirectory.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let fakeCommand = """
        #!/bin/bash
        index=1
        while [ "$index" -le 200 ]; do
          echo "build-line-$index"
          index=$((index + 1))
        done
        echo "error: focused diagnostic" >&2
        exit 37
        """
        try Data(fakeCommand.utf8).write(to: fakeXcodebuild)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeXcodebuild.path
        )

        let probe = """
        set -euo pipefail
        XCODEBUILD_BIN=\(shellQuote(fakeXcodebuild.path))
        BUILD_CONFIGURATION=Debug
        DERIVED_DATA_DIR=\(shellQuote(temporaryDirectory.appendingPathComponent("derived-data").path))
        SIGNING_ARGS=(CODE_SIGNING_ALLOWED=NO)
        BUILD_LOG_MODE=summary
        BUILD_FAILURE_TAIL_LINES=3
        BUILD_LOG_DIR=\(shellQuote(logDirectory.path))
        APP_NAME=TinyBuddy
        report_release_signing_failure() { return 0; }
        \(function)
        run_xcode_build
        """

        let result = try runBash(probe)
        let logFiles = try FileManager.default.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: nil)

        XCTAssertEqual(result.exitCode, 37)
        XCTAssertTrue(result.standardError.contains("error: focused diagnostic"))
        XCTAssertTrue(result.standardError.contains("build-line-200"))
        XCTAssertFalse(result.standardError.contains("build-line-100"))
        XCTAssertEqual(logFiles.count, 1)
        XCTAssertTrue(
            try String(contentsOf: XCTUnwrap(logFiles.first), encoding: .utf8)
                .contains("build-line-100")
        )
    }

    func testBuildCurrentAppStopsAfterTheFirstFailedBuildStep() throws {
        let function = try XCTUnwrap(
            shellFunction(named: "build_current_app", in: try buildAndRunScript())
        )
        let result = try runBash("""
        set -euo pipefail
        MODE=release-acceptance
        generate_xcode_project() { echo generate; return 0; }
        clear_release_metadata() { echo clear; return 0; }
        run_xcode_build() { echo build; return 23; }
        sign_local_release_bundle() { echo sign; return 0; }
        build_release_verifier() { echo verifier; return 0; }
        \(function)
        build_current_app
        """)

        XCTAssertEqual(result.exitCode, 23)
        XCTAssertEqual(result.standardOutput, "generate\nclear\nbuild\n")
        XCTAssertFalse(result.standardOutput.contains("sign"))
        XCTAssertFalse(result.standardOutput.contains("verifier"))
    }

    func testLocalSigningIdentityResolverIsFingerprintExactAndFailClosed() throws {
        let resolver = try XCTUnwrap(
            shellFunction(named: "resolve_local_code_sign_identity", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyLocalIdentityTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeSecurity = temporaryDirectory.appendingPathComponent("fake-security.sh")
        let identities = temporaryDirectory.appendingPathComponent("identities.txt")
        try Data("""
        #!/bin/bash
        set -eu
        [ "$*" = "find-identity -v -p codesigning" ]
        /bin/cat "$FAKE_IDENTITY_OUTPUT"
        """.utf8).write(to: fakeSecurity)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSecurity.path)

        let first = "C6B16796CD59EF90EDF3005A05276634FC8F27EA"
        let second = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        func run(_ output: String, requested: String? = nil) throws
            -> (exitCode: Int32, standardOutput: String, standardError: String) {
            try Data(output.utf8).write(to: identities)
            let request = requested.map {
                "TINYBUDDY_LOCAL_CODE_SIGN_IDENTITY=\(shellQuote($0)); export TINYBUDDY_LOCAL_CODE_SIGN_IDENTITY"
            } ?? "unset TINYBUDDY_LOCAL_CODE_SIGN_IDENTITY || true"
            return try runBash("""
            set -euo pipefail
            SECURITY_BIN=\(shellQuote(fakeSecurity.path))
            FAKE_IDENTITY_OUTPUT=\(shellQuote(identities.path))
            export FAKE_IDENTITY_OUTPUT
            \(request)
            \(resolver)
            resolve_local_code_sign_identity
            """)
        }

        let unique = try run("  1) \(first) \"Apple Development: Local One\"\n     1 valid identities found\n")
        XCTAssertEqual(unique.exitCode, 0, unique.standardError)
        XCTAssertEqual(unique.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines), first)

        let multipleOutput = """
          1) \(first) "Apple Development: Local One"
          2) \(second) "Apple Development: Local Two"
             2 valid identities found
        """
        let ambiguous = try run(multipleOutput)
        XCTAssertEqual(ambiguous.exitCode, 1)
        XCTAssertTrue(ambiguous.standardError.contains("found=2"))

        let explicit = try run(multipleOutput, requested: second.lowercased())
        XCTAssertEqual(explicit.exitCode, 0, explicit.standardError)
        XCTAssertEqual(explicit.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines), second)

        let invalid = try run(multipleOutput, requested: "Apple Development: Local Two")
        XCTAssertEqual(invalid.exitCode, 2)
        XCTAssertTrue(invalid.standardError.contains("40-character SHA-1 fingerprint"))
    }

    func testLocalReleaseSigningUsesCompatibleHostAndSignsWidgetBeforeApp() throws {
        let script = try buildAndRunScript()
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let functions = try [
            "resolve_local_code_sign_identity",
            "require_local_signing_host_compatibility",
            "sign_local_release_bundle"
        ].map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyLocalSigningTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let widget = app.appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        let fakeSecurity = temporaryDirectory.appendingPathComponent("fake-security.sh")
        let fakeSwVers = temporaryDirectory.appendingPathComponent("fake-sw-vers.sh")
        let fakeCodesign = temporaryDirectory.appendingPathComponent("fake-codesign.sh")
        let commandLog = temporaryDirectory.appendingPathComponent("codesign.log")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        printf '%s\n' '  1) C6B16796CD59EF90EDF3005A05276634FC8F27EA "Apple Development: Local"'
        """.utf8).write(to: fakeSecurity)
        try Data("#!/bin/bash\nprintf '%s\n' \"${FAKE_MACOS_VERSION}\"\n".utf8).write(to: fakeSwVers)
        try Data("#!/bin/bash\nprintf '%s\n' \"$*\" >>\"$FAKE_CODESIGN_LOG\"\n".utf8).write(to: fakeCodesign)
        for executable in [fakeSecurity, fakeSwVers, fakeCodesign] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        let result = try runBash("""
        set -euo pipefail
        SIGNING_MODE=local
        APP_BUNDLE=\(shellQuote(app.path))
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        ROOT_DIR=\(shellQuote(repositoryURL.path))
        SECURITY_BIN=\(shellQuote(fakeSecurity.path))
        SW_VERS_BIN=\(shellQuote(fakeSwVers.path))
        CODESIGN_BIN=\(shellQuote(fakeCodesign.path))
        FAKE_MACOS_VERSION=14.8.7
        FAKE_CODESIGN_LOG=\(shellQuote(commandLog.path))
        export FAKE_MACOS_VERSION FAKE_CODESIGN_LOG
        unset TINYBUDDY_LOCAL_CODE_SIGN_IDENTITY || true
        \(functions)
        sign_local_release_bundle
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("macOS=14.8.7"))
        XCTAssertTrue(result.standardOutput.contains("identity=C6B16796CD59EF90EDF3005A05276634FC8F27EA"))
        let commands = try String(contentsOf: commandLog, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(commands.count, 3)
        XCTAssertTrue(commands[0].contains("--generate-entitlement-der"))
        XCTAssertTrue(commands[0].hasSuffix(widget.path))
        XCTAssertTrue(commands[1].contains("--generate-entitlement-der"))
        XCTAssertTrue(commands[1].hasSuffix(app.path))
        XCTAssertTrue(commands[2].contains("--verify --deep --strict"))
        XCTAssertTrue(commands[2].hasSuffix(app.path))

        let incompatible = try runBash("""
        set -euo pipefail
        SIGNING_MODE=local
        SW_VERS_BIN=\(shellQuote(fakeSwVers.path))
        FAKE_MACOS_VERSION=15.0
        export FAKE_MACOS_VERSION
        \(try XCTUnwrap(shellFunction(named: "require_local_signing_host_compatibility", in: script)))
        require_local_signing_host_compatibility
        """)
        XCTAssertEqual(incompatible.exitCode, 1)
        XCTAssertTrue(incompatible.standardError.contains("cannot preserve the group.com App Group contract"))
    }

    func testReleaseVerifierBinaryCanBeResolvedAfterAnIsolatedBuildStage() throws {
        let resolveFunction = try XCTUnwrap(
            shellFunction(named: "resolve_release_verifier_binary", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyVerifierResolutionTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let scriptDirectory = temporaryDirectory.appendingPathComponent("script")
        let binaryDirectory = temporaryDirectory.appendingPathComponent("bin")
        let swiftPM = scriptDirectory.appendingPathComponent("swiftpm.sh")
        let verifier = binaryDirectory.appendingPathComponent("TinyBuddyReleaseVerifier")
        try FileManager.default.createDirectory(at: scriptDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        printf '%s\n' \(shellQuote(binaryDirectory.path))
        """.utf8).write(to: swiftPM)
        try Data("#!/bin/bash\nexit 0\n".utf8).write(to: verifier)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swiftPM.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: verifier.path)

        let result = try runBash("""
        set -euo pipefail
        ROOT_DIR=\(shellQuote(temporaryDirectory.path))
        RELEASE_VERIFIER_BINARY=""
        \(resolveFunction)
        resolve_release_verifier_binary
        printf '%s\n' "$RELEASE_VERIFIER_BINARY"
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(
            result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines),
            verifier.path
        )
    }

    func testReleaseInstallerBinaryCanBeResolvedAfterAnIsolatedBuildStage() throws {
        let resolveFunction = try XCTUnwrap(
            shellFunction(named: "resolve_release_installer_binary", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerResolutionTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let scriptDirectory = temporaryDirectory.appendingPathComponent("script")
        let binaryDirectory = temporaryDirectory.appendingPathComponent("bin")
        let swiftPM = scriptDirectory.appendingPathComponent("swiftpm.sh")
        let installer = binaryDirectory.appendingPathComponent("TinyBuddyReleaseInstaller")
        try FileManager.default.createDirectory(at: scriptDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        printf '%s\n' \(shellQuote(binaryDirectory.path))
        """.utf8).write(to: swiftPM)
        try Data("#!/bin/bash\nexit 0\n".utf8).write(to: installer)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swiftPM.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installer.path)

        let result = try runBash("""
        set -euo pipefail
        ROOT_DIR=\(shellQuote(temporaryDirectory.path))
        RELEASE_INSTALLER_BINARY=""
        \(resolveFunction)
        resolve_release_installer_binary
        printf '%s\n' "$RELEASE_INSTALLER_BINARY"
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(
            result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines),
            installer.path
        )
    }

    func testReplacementInstallUsesAtomicExchangeWithoutMovingTheInstalledBundleAway() throws {
        let script = try buildAndRunScript()
        let installFunction = try XCTUnwrap(
            shellFunction(named: "install_release_app", in: script)
        )
        let rollbackFunction = try XCTUnwrap(
            shellFunction(named: "rollback_release_install", in: script)
        )

        XCTAssertTrue(installFunction.contains(
            "RELEASE_STAGED_APP=\"$RELEASE_TRANSACTION_DIR/$APP_NAME.candidate\""
        ))
        XCTAssertTrue(installFunction.contains(
            "atomic_exchange_release_apps"
        ))
        XCTAssertTrue(installFunction.contains(
            "atomic_place_release_candidate"
        ))
        XCTAssertTrue(installFunction.contains(
            "\"$INSTALLED_APP\" >\"$RELEASE_EXCHANGE_STATUS_FILE\""
        ))
        XCTAssertFalse(installFunction.contains(
            "/bin/mv \"$INSTALLED_APP\" \"$RELEASE_BACKUP_APP\""
        ))
        XCTAssertFalse(installFunction.contains(
            "/bin/mv \"$RELEASE_STAGED_APP\" \"$INSTALLED_APP\""
        ))
        XCTAssertTrue(rollbackFunction.contains(
            "atomic_exchange_release_apps \"$RELEASE_BACKUP_APP\" \"$INSTALLED_APP\""
        ))
    }

    func testReleaseRegistrationPreflightRunsBeforeStoppingInstalledRuntime() throws {
        let script = try buildAndRunScript()
        for functionName in ["install_release_app", "verify_release_app_fresh"] {
            let function = try XCTUnwrap(shellFunction(named: functionName, in: script))
            let preflightOffset = try XCTUnwrap(
                function.range(of: "verify_widget_registration_preflight")
            ).lowerBound.utf16Offset(in: function)
            let stopOffset = try XCTUnwrap(
                function.range(of: "stop_release_runtime")
            ).lowerBound.utf16Offset(in: function)

            XCTAssertLessThan(preflightOffset, stopOffset, functionName)
        }
    }

    func testReleaseRegistrationPreflightAllowsMissingRecordOnlyForCleanInstall() throws {
        let preflightFunction = try XCTUnwrap(
            shellFunction(named: "verify_widget_registration_preflight", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyWidgetPreflightTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let installedApp = temporaryDirectory.appendingPathComponent("TinyBuddy.app")

        let result = try runBash("""
        set -euo pipefail
        INSTALLED_APP=\(shellQuote(installedApp.path))
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        registered_widget_paths() { return 0; }
        \(try widgetInstallRegistrationFunctions())
        \(preflightFunction)
        verify_widget_registration_preflight
        printf 'clean-install-safe\n'
        /bin/mkdir "$INSTALLED_APP"
        if verify_widget_registration_preflight; then
          exit 91
        fi
        printf 'existing-install-refused\n'
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(
            result.standardOutput,
            "clean-install-safe\nexisting-install-refused\n"
        )
        XCTAssertTrue(result.standardError.contains("missing its Widget registration"))
    }

    func testReleaseInstallRollsBackPreviousBundleWhenActivationFails() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(
            shellFunction(named: "rollback_release_install", in: script)
        )
        let installFunction = try XCTUnwrap(
            shellFunction(named: "install_release_app", in: script)
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TinyBuddyReleaseInstallTests.\(UUID().uuidString)")
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        try FileManager.default.createDirectory(at: candidateApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: candidateApp.appendingPathComponent("marker"))
        try Data("old".utf8).write(to: installedApp.appendingPathComponent("marker"))
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let probe = """
        set -euo pipefail
        APP_NAME=TinyBuddy
        APP_BUNDLE=\(shellQuote(candidateApp.path))
        INSTALL_DIR=\(shellQuote(installedApp.deletingLastPathComponent().path))
        INSTALLED_APP=\(shellQuote(installedApp.path))
        RELEASE_TRANSACTION_DIR=""
        RELEASE_STAGED_APP=""
        RELEASE_BACKUP_APP=""
        RELEASE_HAD_PREVIOUS=0
        RELEASE_SWITCHED=0
        RELEASE_PREVIOUS_APP_WAS_RUNNING=0
        validate_release_install_paths() { return 0; }
        verify_widget_registration_preflight() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { return 0; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        \(atomicExchangeReleaseAppsStub)
        activate_and_verify_release_app() { return 47; }
        restore_release_runtime() { return 0; }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """

        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 47)
        XCTAssertEqual(
            try String(contentsOf: installedApp.appendingPathComponent("marker"), encoding: .utf8),
            "old"
        )
        XCTAssertTrue(result.standardError.contains("rolled back"))
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(
                atPath: installedApp.deletingLastPathComponent().path
            ).contains(where: { $0.hasPrefix(".TinyBuddy.install.") })
        )
    }

    func testResolveSavedGitScanRootsUsesValidV2RecordsWithoutLegacyFallback() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyGitScanRootTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let authorizedRoot = temporaryDirectory.appendingPathComponent("authorized-root")
        try FileManager.default.createDirectory(at: authorizedRoot, withIntermediateDirectories: true)
        let validBookmark = try bookmarkData(for: authorizedRoot)
        let preferencesPlist = temporaryDirectory.appendingPathComponent("preferences.plist")
        try writePropertyList([
            "tinybuddy.gitScanRoots.records.v2": [
                [
                    "id": "valid-root",
                    "bookmarkData": validBookmark,
                    "displayName": "Authorized Root",
                    "lastKnownPath": authorizedRoot.path
                ],
                [
                    "id": "corrupt-root",
                    "bookmarkData": "not-bookmark-data",
                    "displayName": "Corrupt Root",
                    "lastKnownPath": "/not-used"
                ]
            ],
            "tinybuddy.gitScanRoots.bookmarkData": [Data("legacy-must-not-be-read".utf8)]
        ], to: preferencesPlist)

        let result = try runBash(resolveSavedGitScanRootsProbe(preferencesPlist))

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput, normalizedPath(for: authorizedRoot))
    }

    func testResolveSavedGitScanRootsFallsBackToLegacyOnlyWhenV2IsMissing() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyGitScanRootTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let authorizedRoot = temporaryDirectory.appendingPathComponent("legacy-root")
        try FileManager.default.createDirectory(at: authorizedRoot, withIntermediateDirectories: true)
        let preferencesPlist = temporaryDirectory.appendingPathComponent("preferences.plist")
        try writePropertyList([
            "tinybuddy.gitScanRoots.bookmarkData": [try bookmarkData(for: authorizedRoot)]
        ], to: preferencesPlist)

        let result = try runBash(resolveSavedGitScanRootsProbe(preferencesPlist))

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput, normalizedPath(for: authorizedRoot))
    }

    func testResolveSavedGitScanRootsReturnsEmptyForMalformedPlist() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyGitScanRootTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let preferencesPlist = temporaryDirectory.appendingPathComponent("preferences.plist")
        try Data("not a property list".utf8).write(to: preferencesPlist)

        let result = try runBash(resolveSavedGitScanRootsProbe(preferencesPlist))

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput, "")
    }

    func testReleaseInstallSucceedsForFirstAndReplacementInstallWithoutTransactionResidue() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(
            shellFunction(named: "rollback_release_install", in: script)
        )
        let installFunction = try XCTUnwrap(
            shellFunction(named: "install_release_app", in: script)
        )

        try assertSuccessfulReleaseInstall(
            rollbackFunction: rollbackFunction,
            installFunction: installFunction,
            previousMarker: nil
        )
        try assertSuccessfulReleaseInstall(
            rollbackFunction: rollbackFunction,
            installFunction: installFunction,
            previousMarker: "old"
        )
    }

    func testReleaseInstallPreservesPreexistingTransactionResidue() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(
            shellFunction(named: "rollback_release_install", in: script)
        )
        let installFunction = try XCTUnwrap(
            shellFunction(named: "install_release_app", in: script)
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseResidueCollisionTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installDirectory = temporaryDirectory.appendingPathComponent("install")
        let installedApp = installDirectory.appendingPathComponent("TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try FileManager.default.createDirectory(at: installDirectory, withIntermediateDirectories: true)

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        STALE_TRANSACTION="$INSTALL_DIR/.TinyBuddy.install.$$"
        /bin/mkdir "$STALE_TRANSACTION"
        printf 'preserved-recovery\n' >"$STALE_TRANSACTION/recovery-marker"
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        activate_and_verify_release_app() { return 0; }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        /bin/cat "$STALE_TRANSACTION/recovery-marker"
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(try bundleBuild(at: installedApp), "2")
        XCTAssertTrue(result.standardOutput.contains("preserved-recovery"))
        let residues = try FileManager.default.contentsOfDirectory(atPath: installDirectory.path)
            .filter { $0.hasPrefix(".TinyBuddy.install.") }
        XCTAssertEqual(residues.count, 1)
        let recoveryMarker = installDirectory
            .appendingPathComponent(try XCTUnwrap(residues.first))
            .appendingPathComponent("recovery-marker")
        XCTAssertEqual(
            try String(contentsOf: recoveryMarker, encoding: .utf8),
            "preserved-recovery\n"
        )
    }

    func testCleanInstallDestinationRacePreservesTheAppearingApp() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(
            shellFunction(named: "rollback_release_install", in: script)
        )
        let installFunction = try XCTUnwrap(
            shellFunction(named: "install_release_app", in: script)
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyCleanInstallRaceTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let appearingApp = temporaryDirectory.appendingPathComponent("appearing/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try replaceTestBundle(at: appearingApp, version: "9.0", build: "9")
        try FileManager.default.createDirectory(
            at: installedApp.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        APPEARING_APP=\(shellQuote(appearingApp.path))
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        activate_and_verify_release_app() { echo unexpected-activation; return 0; }
        atomic_place_release_candidate() {
          /usr/bin/ditto "$APPEARING_APP" "$2"
          return 73
        }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 73)
        XCTAssertEqual(try bundleBuild(at: installedApp), "9")
        XCTAssertFalse(result.standardOutput.contains("unexpected-activation"))
        XCTAssertFalse(try transactionResidueExists(in: installedApp.deletingLastPathComponent()))
    }

    func testReleaseInstallMatrixPreservesUserDataAndAuthorizationsAcrossReinstallAndUpgrades() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(shellFunction(named: "rollback_release_install", in: script))
        let installFunction = try XCTUnwrap(shellFunction(named: "install_release_app", in: script))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseInstallMatrixTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        let appPreferences = temporaryDirectory.appendingPathComponent("container/app.plist")
        let groupPreferences = temporaryDirectory.appendingPathComponent("container/group.plist")
        let appSentinel = Data("user-settings-sentinel".utf8)
        let groupSentinel = Data("authorization-records-sentinel".utf8)
        try FileManager.default.createDirectory(at: candidateApp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installedApp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appPreferences.deletingLastPathComponent(), withIntermediateDirectories: true)
        try appSentinel.write(to: appPreferences)
        try groupSentinel.write(to: groupPreferences)

        for (version, build, expectedScenario) in [
            ("1.0", "1", "clean-install"),
            ("1.0", "1", "same-version-reinstall"),
            ("1.0", "2", "older-version-upgrade"),
            ("2.0", "3", "older-version-upgrade"),
            ("3.0", "4", "older-version-upgrade")
        ] {
            try replaceTestBundle(at: candidateApp, version: version, build: build)
            XCTAssertEqual(
                try releaseInstallScenario(candidateApp: candidateApp, installedApp: installedApp),
                expectedScenario
            )
            let result = try runReleaseInstallProbe(
                rollbackFunction: rollbackFunction,
                installFunction: installFunction,
                candidateApp: candidateApp,
                installedApp: installedApp
            )

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            XCTAssertEqual(try bundleVersion(at: installedApp), version)
            XCTAssertEqual(try bundleBuild(at: installedApp), build)
            XCTAssertEqual(try Data(contentsOf: appPreferences), appSentinel)
            XCTAssertEqual(try Data(contentsOf: groupPreferences), groupSentinel)
            XCTAssertFalse(try transactionResidueExists(in: installedApp.deletingLastPathComponent()))
        }

        try replaceTestBundle(at: candidateApp, version: "2.0", build: "4")
        XCTAssertEqual(
            try releaseInstallScenario(candidateApp: candidateApp, installedApp: installedApp),
            "version-downgrade"
        )
    }

    func testReleaseInstallTermInterruptRunsExitRollbackAndCleansTransaction() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(shellFunction(named: "rollback_release_install", in: script))
        let installFunction = try XCTUnwrap(shellFunction(named: "install_release_app", in: script))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseInstallInterruptTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try replaceTestBundle(at: installedApp, version: "1.0", build: "1")

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        restore_release_runtime() { return 0; }
        activate_and_verify_release_app() { kill -TERM "$$"; }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 143)
        XCTAssertEqual(try bundleBuild(at: installedApp), "1")
        XCTAssertTrue(result.standardError.contains("rolled back"))
        XCTAssertFalse(try transactionResidueExists(in: installedApp.deletingLastPathComponent()))
    }

    func testReleaseInstallTermAfterAtomicExchangeUsesStatusMarkerToRollback() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(shellFunction(named: "rollback_release_install", in: script))
        let installFunction = try XCTUnwrap(shellFunction(named: "install_release_app", in: script))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseExchangeInterruptTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try replaceTestBundle(at: installedApp, version: "1.0", build: "1")

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        restore_release_runtime() { return 0; }
        activate_and_verify_release_app() { echo unexpected-activation; return 0; }
        EXCHANGE_CALL_COUNT=0
        atomic_exchange_release_apps() {
          EXCHANGE_CALL_COUNT=$((EXCHANGE_CALL_COUNT + 1))
          local temporary_path="$1.exchange-interrupt"
          /bin/mv "$1" "$temporary_path"
          /bin/mv "$2" "$1"
          /bin/mv "$temporary_path" "$2"
          printf 'TINYBUDDY_RELEASE_INSTALLER_EXCHANGED\n'
          if [ "$EXCHANGE_CALL_COUNT" -eq 1 ]; then
            kill -TERM "$$"
          fi
        }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 143)
        XCTAssertEqual(try bundleBuild(at: installedApp), "1")
        XCTAssertFalse(result.standardOutput.contains("unexpected-activation"))
        XCTAssertTrue(result.standardError.contains("rolled back"))
        XCTAssertFalse(try transactionResidueExists(in: installedApp.deletingLastPathComponent()))
    }

    func testReleaseInstallerUncertainExitForcesPreviousBundleRollback() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(shellFunction(named: "rollback_release_install", in: script))
        let installFunction = try XCTUnwrap(shellFunction(named: "install_release_app", in: script))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseUncertainExchangeTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try replaceTestBundle(at: installedApp, version: "1.0", build: "1")

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        restore_release_runtime() { return 0; }
        activate_and_verify_release_app() { echo unexpected-activation; return 0; }
        EXCHANGE_CALL_COUNT=0
        atomic_exchange_release_apps() {
          EXCHANGE_CALL_COUNT=$((EXCHANGE_CALL_COUNT + 1))
          local temporary_path="$1.exchange-uncertain"
          /bin/mv "$1" "$temporary_path"
          /bin/mv "$2" "$1"
          /bin/mv "$temporary_path" "$2"
          if [ "$EXCHANGE_CALL_COUNT" -eq 1 ]; then
            return 75
          fi
          printf 'TINYBUDDY_RELEASE_INSTALLER_EXCHANGED\n'
        }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 75)
        XCTAssertEqual(try bundleBuild(at: installedApp), "1")
        XCTAssertFalse(result.standardOutput.contains("unexpected-activation"))
        XCTAssertTrue(result.standardError.contains("rolled back"))
        XCTAssertFalse(try transactionResidueExists(in: installedApp.deletingLastPathComponent()))
    }

    func testReleaseInstallerUncertainExitPreservesOldBundleWhenRollbackFails() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(shellFunction(named: "rollback_release_install", in: script))
        let installFunction = try XCTUnwrap(shellFunction(named: "install_release_app", in: script))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseUncertainRecoveryTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installDirectory = temporaryDirectory.appendingPathComponent("install")
        let installedApp = installDirectory.appendingPathComponent("TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try replaceTestBundle(at: installedApp, version: "1.0", build: "1")

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        restore_release_runtime() { return 0; }
        activate_and_verify_release_app() { echo unexpected-activation; return 0; }
        EXCHANGE_CALL_COUNT=0
        atomic_exchange_release_apps() {
          EXCHANGE_CALL_COUNT=$((EXCHANGE_CALL_COUNT + 1))
          if [ "$EXCHANGE_CALL_COUNT" -gt 1 ]; then
            return 93
          fi
          local temporary_path="$1.exchange-uncertain"
          /bin/mv "$1" "$temporary_path"
          /bin/mv "$2" "$1"
          /bin/mv "$temporary_path" "$2"
          return 75
        }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 75)
        XCTAssertEqual(try bundleBuild(at: installedApp), "2")
        XCTAssertFalse(result.standardOutput.contains("unexpected-activation"))
        XCTAssertTrue(result.standardError.contains("rollback was incomplete"))
        let residueName = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: installDirectory.path)
                .first(where: { $0.hasPrefix(".TinyBuddy.install.") })
        )
        let preservedPreviousApp = installDirectory
            .appendingPathComponent(residueName)
            .appendingPathComponent("TinyBuddy.candidate")
        XCTAssertEqual(try bundleBuild(at: preservedPreviousApp), "1")
    }

    func testReleaseInstallerNonProtocolExitPreservesBothBundlesForRecovery() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(shellFunction(named: "rollback_release_install", in: script))
        let installFunction = try XCTUnwrap(shellFunction(named: "install_release_app", in: script))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseCrashedExchangeTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installDirectory = temporaryDirectory.appendingPathComponent("install")
        let installedApp = installDirectory.appendingPathComponent("TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try replaceTestBundle(at: installedApp, version: "1.0", build: "1")

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        restore_release_runtime() { return 0; }
        activate_and_verify_release_app() { echo unexpected-activation; return 0; }
        atomic_exchange_release_apps() {
          local temporary_path="$1.exchange-crash"
          /bin/mv "$1" "$temporary_path"
          /bin/mv "$2" "$1"
          /bin/mv "$temporary_path" "$2"
          return 99
        }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 99)
        XCTAssertEqual(try bundleBuild(at: installedApp), "2")
        XCTAssertFalse(result.standardOutput.contains("unexpected-activation"))
        XCTAssertTrue(result.standardError.contains("exchange state is uncertain"))
        XCTAssertTrue(result.standardError.contains("rollback was incomplete"))
        let residueName = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: installDirectory.path)
                .first(where: { $0.hasPrefix(".TinyBuddy.install.") })
        )
        let preservedPreviousApp = installDirectory
            .appendingPathComponent(residueName)
            .appendingPathComponent("TinyBuddy.candidate")
        XCTAssertEqual(try bundleBuild(at: preservedPreviousApp), "1")
    }

    func testReleaseInstallRollsBackWhenWidgetRegistrationFails() throws {
        let script = try buildAndRunScript()
        let rollbackFunction = try XCTUnwrap(shellFunction(named: "rollback_release_install", in: script))
        let installFunction = try XCTUnwrap(shellFunction(named: "install_release_app", in: script))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyWidgetRegistrationFailureTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        try replaceTestBundle(at: candidateApp, version: "2.0", build: "2")
        try replaceTestBundle(at: installedApp, version: "1.0", build: "1")

        let probe = releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        restore_release_runtime() { return 0; }
        register_widget_extension() { return 71; }
        activate_and_verify_release_app() { register_widget_extension "$INSTALLED_APP"; }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 71)
        XCTAssertEqual(try bundleBuild(at: installedApp), "1")
        XCTAssertTrue(result.standardError.contains("rolled back"))
        XCTAssertFalse(try transactionResidueExists(in: installedApp.deletingLastPathComponent()))
    }

    func testStopReleaseRuntimeTerminatesAppAndWidgetProcesses() throws {
        let stopFunction = try XCTUnwrap(shellFunction(named: "stop_release_runtime", in: try buildAndRunScript()))
        let result = try runBash("""
        set -euo pipefail
        APP_NAME=TinyBuddy
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        APP_RUNTIME_TIMEOUT=7
        WIDGET_RUNTIME_TIMEOUT=11
        terminate_release_process() { echo "$1:$2"; }
        \(stopFunction)
        stop_release_runtime
        """)

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput, "TinyBuddy:7\nTinyBuddyWidgetExtension:11\n")
    }

    func testInstalledReleaseLaunchBypassesLaunchServicesForPreservedRegistration() throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstalledLaunchTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let installedApp = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let installedExecutable = installedApp.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let commandLog = temporaryDirectory.appendingPathComponent("open-commands.log")
        let fakeOpen = temporaryDirectory.appendingPathComponent("fake-open.sh")
        try FileManager.default.createDirectory(
            at: installedExecutable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("""
        #!/bin/bash
        if { : <&9; } 2>/dev/null; then
          printf 'fd9:open\\n' >> "$FAKE_OPEN_COMMAND_LOG"
        else
          printf 'fd9:closed\\n' >> "$FAKE_OPEN_COMMAND_LOG"
        fi
        kill -HUP "$$"
        printf 'direct:%s\\n' "$0" >> "$FAKE_OPEN_COMMAND_LOG"
        kill -TERM "$$"
        printf 'survived-term\\n' >> "$FAKE_OPEN_COMMAND_LOG"
        """.utf8).write(to: installedExecutable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: installedExecutable.path
        )
        try Data("""
        #!/bin/bash
        printf 'open:%s\n' "$*" >> "$FAKE_OPEN_COMMAND_LOG"
        """.utf8).write(to: fakeOpen)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpen.path)
        let launchFunction = try XCTUnwrap(
            shellFunction(named: "launch_installed_release_app", in: try buildAndRunScript())
        ).replacingOccurrences(of: "/usr/bin/open", with: shellQuote(fakeOpen.path))
        XCTAssertTrue(
            launchFunction.contains(
                "trap - INT TERM\n      trap '' HUP\n      exec 9>&-\n      exec \"$app_executable\""
            )
        )

        let result = try runBash("""
        set -euo pipefail
        APP_NAME=TinyBuddy
        INSTALLED_APP=\(shellQuote(installedApp.path))
        FAKE_OPEN_COMMAND_LOG=\(shellQuote(commandLog.path))
        export FAKE_OPEN_COMMAND_LOG
        exec 9<>\(shellQuote(temporaryDirectory.appendingPathComponent("release-lock").path))
        \(launchFunction)
        trap '' HUP INT TERM
        RELEASE_WIDGET_REGISTRATION_PRESERVED=1
        launch_installed_release_app
        launched_pid=$!
        set +e
        wait "$launched_pid"
        direct_status=$?
        set -e
        printf 'direct-status:%s\n' "$direct_status" >> "$FAKE_OPEN_COMMAND_LOG"
        trap - HUP INT TERM
        RELEASE_WIDGET_REGISTRATION_PRESERVED=0
        launch_installed_release_app
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(
            try String(contentsOf: commandLog, encoding: .utf8),
            "fd9:closed\ndirect:\(installedExecutable.path)\ndirect-status:143\nopen:-n \(installedApp.path)\n"
        )
    }

    func testProcessIdsMatchesFullWidgetExecutableNameBeyondPgrepLimit() throws {
        let script = try buildAndRunScript()
        let canonicalPathFunction = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: script)
        )
        let kernelPathFunction = try XCTUnwrap(
            shellFunction(named: "process_kernel_executable_path", in: script)
        )
        let executablePathFunction = try XCTUnwrap(
            shellFunction(named: "process_executable_path", in: script)
        )
        let installedFunction = try XCTUnwrap(
            shellFunction(named: "process_runs_from_installed_bundle", in: script)
        )
        let processIDsFunction = try XCTUnwrap(
            shellFunction(named: "process_ids", in: script)
        )
        let fixture = try makeInstalledBundleFixture()
        let stubs = try makeProcessInspectionStubs(processes: [
            (pid: "101", uid: "501", comm: fixture.widgetExecutable, executable: fixture.widgetExecutable),
            (pid: "102", uid: "501", comm: "/tmp/TinyBuddyWidgetExtensionHelper", executable: "/tmp/TinyBuddyWidgetExtensionHelper"),
            (pid: "103", uid: "501", comm: fixture.executable, executable: fixture.executable),
            (pid: "104", uid: "502", comm: "Contents/MacOS/TinyBuddyWidgetExtension", executable: fixture.widgetExecutable),
            (pid: "105", uid: "501", comm: "TinyBuddyWidgetExtension", executable: "/opt/other/TinyBuddyWidgetExtension"),
        ])

        let result = try runBash("""
        set -euo pipefail
        PS_BIN=\(shellQuote(stubs.ps.path))
        VMMAP_BIN=\(shellQuote(stubs.vmmap.path))
        CURRENT_USER_UID=501
        APP_NAME=TinyBuddy
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        INSTALLED_APP=\(shellQuote(fixture.app.path))
        \(canonicalPathFunction)
        \(kernelPathFunction)
        \(executablePathFunction)
        \(installedFunction)
        \(processIDsFunction)
        process_ids TinyBuddyWidgetExtension
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(result.standardOutput, "101 ", result.standardError)
        XCTAssertFalse(processIDsFunction.contains("pgrep"))
    }

    func testProcessIdsSeesTheAppLaunchedByItsResidentAgent() throws {
        // The embedded resident LaunchAgent is submitted with the
        // bundle-relative `BundleProgram`, so `ps -o comm` reports
        // `Contents/MacOS/TinyBuddy` for the instance that owns the
        // installation. Identity has to come from the kernel's executable path,
        // otherwise activation can neither stop that instance nor verify it.
        let script = try buildAndRunScript()
        let canonicalPathFunction = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: script)
        )
        let kernelPathFunction = try XCTUnwrap(
            shellFunction(named: "process_kernel_executable_path", in: script)
        )
        let executablePathFunction = try XCTUnwrap(
            shellFunction(named: "process_executable_path", in: script)
        )
        let installedFunction = try XCTUnwrap(
            shellFunction(named: "process_runs_from_installed_bundle", in: script)
        )
        let presentFunction = try XCTUnwrap(
            shellFunction(named: "process_candidate_still_present", in: script)
        )
        let processIDsFunction = try XCTUnwrap(
            shellFunction(named: "process_ids", in: script)
        )
        let contractFunction = try XCTUnwrap(
            shellFunction(named: "process_matches_release_contract", in: script)
        )
        let fixture = try makeInstalledBundleFixture()
        let derivedDataExecutable = "/Users/dev/Library/Developer/Xcode/DerivedData/TinyBuddy-"
            + "abc/Build/Products/Release/TinyBuddy.app/Contents/MacOS/TinyBuddy"
        let stubs = try makeProcessInspectionStubs(processes: [
            (pid: "201", uid: "501", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
            (pid: "202", uid: "501", comm: fixture.executable, executable: fixture.executable),
            (pid: "203", uid: "501", comm: derivedDataExecutable, executable: derivedDataExecutable),
            (pid: "204", uid: "502", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
        ])

        let result = try runBash("""
        set -euo pipefail
        PS_BIN=\(shellQuote(stubs.ps.path))
        VMMAP_BIN=\(shellQuote(stubs.vmmap.path))
        CURRENT_USER_UID=501
        APP_NAME=TinyBuddy
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        INSTALLED_APP=\(shellQuote(fixture.app.path))
        \(canonicalPathFunction)
        \(kernelPathFunction)
        \(executablePathFunction)
        \(installedFunction)
        \(presentFunction)
        \(processIDsFunction)
        \(contractFunction)
        printf 'ids=%s\n' "$(process_ids TinyBuddy | /usr/bin/sed 's/ *$//')"
        process_matches_release_contract 201 TinyBuddy && printf 'agent=matched\n'
        if process_matches_release_contract 203 TinyBuddy; then printf 'otherlayout=matched\n'; fi
        if process_matches_release_contract 204 TinyBuddy; then printf 'otheruser=matched\n'; fi
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("ids=201 202"), result.standardOutput)
        XCTAssertTrue(result.standardOutput.contains("agent=matched"), result.standardOutput)
        XCTAssertFalse(result.standardOutput.contains("otherlayout=matched"), result.standardOutput)
        XCTAssertFalse(result.standardOutput.contains("otheruser=matched"), result.standardOutput)
    }

    func testProcessIdsFailsClosedWhenALiveCandidateHasNoKernelExecutablePath() throws {
        let script = try buildAndRunScript()
        let fixture = try makeInstalledBundleFixture()
        let stubs = try makeProcessInspectionStubs(
            processes: [
                (pid: "301", uid: "501", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
            ],
            unreadablePids: ["301"]
        )

        let result = try runBash(processIdsPrelude(script: script, fixture: fixture, stubs: stubs) + """
        process_ids TinyBuddy
        """)

        XCTAssertNotEqual(result.exitCode, 0, result.standardOutput)
        XCTAssertTrue(
            result.standardError.contains("cannot establish the kernel executable path"),
            result.standardError
        )
    }

    func testProcessIdsSkipsACandidateThatExitedBeforeItsIdentityWasRead() throws {
        let script = try buildAndRunScript()
        let fixture = try makeInstalledBundleFixture()
        let stubs = try makeProcessInspectionStubs(
            processes: [
                (pid: "302", uid: "501", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
            ],
            vanishedPids: ["302"]
        )

        let result = try runBash(processIdsPrelude(script: script, fixture: fixture, stubs: stubs) + """
        process_ids TinyBuddy
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(result.standardOutput, "", result.standardError)
    }

    func testAbandonedExitWaitToleratesATransitionalUnreadableIdentity() throws {
        // A process that is shutting down can stay visible for a moment after
        // `vmmap` stops resolving it. Waiting has to keep watching until its own
        // deadline instead of failing on the unknown identity.
        let script = try buildAndRunScript()
        let canonicalPathFunction = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: script)
        )
        let kernelPathFunction = try XCTUnwrap(
            shellFunction(named: "process_kernel_executable_path", in: script)
        )
        let installedFunction = try XCTUnwrap(
            shellFunction(named: "process_runs_from_installed_bundle", in: script)
        )
        let presentFunction = try XCTUnwrap(
            shellFunction(named: "process_candidate_still_present", in: script)
        )
        let processIDsFunction = try XCTUnwrap(
            shellFunction(named: "process_ids", in: script)
        )
        let waitFunction = try XCTUnwrap(
            shellFunction(named: "wait_for_process_exit", in: script)
        )
        let fixture = try makeInstalledBundleFixture()
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyExitWaitTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let counter = temporaryDirectory.appendingPathComponent("polls")
        let fakePS = temporaryDirectory.appendingPathComponent("fake-ps.sh")
        try writeExecutable("""
        #!/bin/bash
        case "${1:-}" in
          -axo)
            count=$(cat \(shellQuote(counter.path)) 2>/dev/null || printf '0')
            count=$((count + 1))
            printf '%s' "$count" >\(shellQuote(counter.path))
            if [ "$count" -le "$VISIBLE_POLLS" ]; then
              printf '  401 501 S Contents/MacOS/TinyBuddy\\n'
            fi
            ;;
          -p)
            case "${2:-}" in
              401) printf '501 S Contents/MacOS/TinyBuddy\\n' ;;
              *) exit 1 ;;
            esac
            ;;
          *)
            exit 64
            ;;
        esac
        """, to: fakePS)
        let fakeVmmap = temporaryDirectory.appendingPathComponent("fake-vmmap.sh")
        try writeExecutable("#!/bin/bash\nexit 1\n", to: fakeVmmap)

        func run(visiblePolls: String, timeout: String) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            try? FileManager.default.removeItem(at: counter)
            return try runBash("""
            set -euo pipefail
            PS_BIN=\(shellQuote(fakePS.path))
            VMMAP_BIN=\(shellQuote(fakeVmmap.path))
            VISIBLE_POLLS=\(shellQuote(visiblePolls))
            export VISIBLE_POLLS
            CURRENT_USER_UID=501
            APP_NAME=TinyBuddy
            INSTALLED_APP=\(shellQuote(fixture.app.path))
            \(canonicalPathFunction)
            \(kernelPathFunction)
            \(installedFunction)
            \(presentFunction)
            \(processIDsFunction)
            \(waitFunction)
            wait_for_process_exit TinyBuddy \(shellQuote(timeout))
            """)
        }

        let disappears = try run(visiblePolls: "1", timeout: "5")
        XCTAssertEqual(disappears.exitCode, 0, disappears.standardError)

        // The wait keeps polling an unreadable identity until its own deadline
        // instead of failing on the first unknown read.
        let neverDisappears = try run(visiblePolls: "999", timeout: "2")
        XCTAssertEqual(neverDisappears.exitCode, 1, neverDisappears.standardError)
        XCTAssertTrue(
            neverDisappears.standardError.contains("timed out waiting for TinyBuddy to exit"),
            neverDisappears.standardError
        )
        // Case one is what proves the retry: its only visible poll has an
        // unreadable identity, so a fail-closed wait would have reported
        // failure instead of the clean exit it returns.
    }

    private func processIdsPrelude(
        script: String,
        fixture: (app: URL, executable: String, widgetExecutable: String),
        stubs: (ps: URL, vmmap: URL)
    ) throws -> String {
        let canonicalPathFunction = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: script)
        )
        let kernelPathFunction = try XCTUnwrap(
            shellFunction(named: "process_kernel_executable_path", in: script)
        )
        let installedFunction = try XCTUnwrap(
            shellFunction(named: "process_runs_from_installed_bundle", in: script)
        )
        let presentFunction = try XCTUnwrap(
            shellFunction(named: "process_candidate_still_present", in: script)
        )
        let processIDsFunction = try XCTUnwrap(
            shellFunction(named: "process_ids", in: script)
        )
        return """
        set -euo pipefail
        PS_BIN=\(shellQuote(stubs.ps.path))
        VMMAP_BIN=\(shellQuote(stubs.vmmap.path))
        CURRENT_USER_UID=501
        APP_NAME=TinyBuddy
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        INSTALLED_APP=\(shellQuote(fixture.app.path))
        \(canonicalPathFunction)
        \(kernelPathFunction)
        \(installedFunction)
        \(presentFunction)
        \(processIDsFunction)

        """
    }

    private func makeInstalledBundleFixture() throws -> (app: URL, executable: String, widgetExecutable: String) {
        let directory = try makeTemporaryDirectory(named: "TinyBuddyInstalledBundle")
        let app = directory.appendingPathComponent("TinyBuddy.app")
        let appExecutable = app.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let appex = app.appendingPathComponent(
            "Contents/PlugIns/TinyBuddyWidgetExtension.appex/Contents/MacOS"
        )
        try FileManager.default.createDirectory(
            at: appExecutable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)
        try Data("#!/bin/bash\n".utf8).write(to: appExecutable)
        try Data("#!/bin/bash\n".utf8).write(
            to: appex.appendingPathComponent("TinyBuddyWidgetExtension")
        )
        return (
            app,
            appExecutable.path,
            appex.appendingPathComponent("TinyBuddyWidgetExtension").path
        )
    }

    private func makeProcessInspectionStubs(
        processes: [(pid: String, uid: String, comm: String, executable: String)],
        vanishedPids: [String] = [],
        unreadablePids: [String] = []
    ) throws -> (ps: URL, vmmap: URL) {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyProcessInspectionTests")
        let psTable = processes
            .map { "  \($0.pid) \($0.uid) S \($0.comm)" }
            .joined(separator: "\n")
        let presentCases = processes
            .filter { !vanishedPids.contains($0.pid) }
            .map { "    \($0.pid)) uid=\($0.uid) state=S comm=\(shellQuote($0.comm)) ;;" }
            .joined(separator: "\n")
        let fakePS = temporaryDirectory.appendingPathComponent("fake-ps.sh")
        try writeExecutable("""
        #!/bin/bash
        case "${1:-}" in
          -axo)
            cat <<'PS'
        \(psTable)
        PS
            ;;
          -p)
            case "${2:-}" in
        \(presentCases)
              *) exit 1 ;;
            esac
            case "$*" in
              *"stat="*) printf '%s %s %s\\n' "$uid" "$state" "$comm" ;;
              *) printf '%s\\n' "$uid" ;;
            esac
            ;;
          *)
            exit 64
            ;;
        esac
        """, to: fakePS)

        let readable = processes.filter {
            !vanishedPids.contains($0.pid) && !unreadablePids.contains($0.pid)
        }
        let vmmapCases = readable
            .map { "    \($0.pid)) printf 'Path:            %s\\n' \(shellQuote($0.executable)) ;;" }
            .joined(separator: "\n")
        let fakeVmmap = temporaryDirectory.appendingPathComponent("fake-vmmap.sh")
        try writeExecutable("""
        #!/bin/bash
        case "${!#}" in
        \(vmmapCases)
          *)
            exit 1
            ;;
        esac
        """, to: fakeVmmap)
        return (fakePS, fakeVmmap)
    }

    func testWidgetSnapshotConsumptionRequiresExactRevisionAfterChangeAndCompatibleRevisionWhenStable() throws {
        let verificationFunction = try XCTUnwrap(
            shellFunction(named: "verify_widget_snapshot_consumption", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyWidgetLogTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeLog = temporaryDirectory.appendingPathComponent("fake-log.sh")
        try Data("""
        #!/bin/bash
        echo "snapshot consumed schema=$FAKE_SCHEMA revision=$FAKE_REVISION day=$FAKE_DAY"
        """.utf8).write(to: fakeLog)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeLog.path
        )

        func run(
            revision: String,
            schema: String = "2",
            day: String = "2026-07-17",
            contentChanged: Bool = true
        ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            try runBash("""
            set -euo pipefail
            LOG_BIN=\(shellQuote(fakeLog.path))
            FAKE_SCHEMA=\(shellQuote(schema))
            FAKE_REVISION=\(shellQuote(revision))
            FAKE_DAY=\(shellQuote(day))
            export FAKE_SCHEMA FAKE_REVISION FAKE_DAY
            WIDGET_RUNTIME_TIMEOUT=0
            \(verificationFunction)
            verify_widget_snapshot_consumption 999 2 4 2026-07-17 \(contentChanged)
            """)
        }

        let prefixCollision = try run(revision: "42")
        XCTAssertEqual(prefixCollision.exitCode, 1)
        XCTAssertTrue(prefixCollision.standardError.contains("did not log consumption"))

        let exactMatch = try run(revision: "4")
        XCTAssertEqual(exactMatch.exitCode, 0, exactMatch.standardError)
        XCTAssertTrue(exactMatch.standardOutput.contains("revision=4 day=2026-07-17"))

        let stablePriorRevision = try run(revision: "3", contentChanged: false)
        XCTAssertEqual(stablePriorRevision.exitCode, 0)
        XCTAssertTrue(stablePriorRevision.standardOutput.contains("consumed_revision=3"))
        XCTAssertTrue(stablePriorRevision.standardOutput.contains("current_revision=4"))

        let futureRevision = try run(revision: "5", contentChanged: false)
        XCTAssertEqual(futureRevision.exitCode, 1)
        XCTAssertTrue(futureRevision.standardError.contains("compatible stable shared snapshot"))

        let wrongSchema = try run(revision: "3", schema: "3", contentChanged: false)
        XCTAssertEqual(wrongSchema.exitCode, 1)

        let wrongDay = try run(revision: "3", day: "2026-07-16", contentChanged: false)
        XCTAssertEqual(wrongDay.exitCode, 1)
    }

    func testHUDSnapshotConsumptionRequiresExactRevisionAndDay() throws {
        let script = try buildAndRunScript()
        let canonicalPathFunction = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: script)
        )
        let kernelPathFunction = try XCTUnwrap(
            shellFunction(named: "process_kernel_executable_path", in: script)
        )
        let executablePathFunction = try XCTUnwrap(
            shellFunction(named: "process_executable_path", in: script)
        )
        let installedFunction = try XCTUnwrap(
            shellFunction(named: "process_runs_from_installed_bundle", in: script)
        )
        let processIDsFunction = try XCTUnwrap(
            shellFunction(named: "process_ids", in: script)
        )
        let instancePidsFunction = try XCTUnwrap(
            shellFunction(named: "current_installed_instance_pids", in: script)
        )
        let verificationFunction = try XCTUnwrap(
            shellFunction(named: "verify_hud_snapshot_consumption", in: script)
        )
        let fixture = try makeInstalledBundleFixture()
        let stubs = try makeProcessInspectionStubs(processes: [
            (pid: "998", uid: "501", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
        ])
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyHUDSnapshotLogTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeLog = temporaryDirectory.appendingPathComponent("fake-log.sh")
        try Data("""
        #!/bin/bash
        case " $* " in
          *" --info "*) ;;
          *) exit 64 ;;
        esac
        echo "HUD consumed schema=2 revision=$FAKE_REVISION day=2026-07-17"
        """.utf8).write(to: fakeLog)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeLog.path
        )

        func run(revision: String) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            try runBash("""
            set -euo pipefail
            LOG_BIN=\(shellQuote(fakeLog.path))
            FAKE_REVISION=\(shellQuote(revision))
            export FAKE_REVISION
            PS_BIN=\(shellQuote(stubs.ps.path))
            VMMAP_BIN=\(shellQuote(stubs.vmmap.path))
            CURRENT_USER_UID=501
            APP_NAME=TinyBuddy
            INSTALLED_APP=\(shellQuote(fixture.app.path))
            APP_RUNTIME_TIMEOUT=0
            SANDBOX_RECOVERY_TIMEOUT=0
            \(canonicalPathFunction)
            \(kernelPathFunction)
            \(executablePathFunction)
            \(installedFunction)
            \(processIDsFunction)
            \(instancePidsFunction)
            \(verificationFunction)
            verify_hud_snapshot_consumption \(shellQuote(fixture.executable)) '' 2 4 2026-07-17
            """)
        }

        let prefixCollision = try run(revision: "42")
        XCTAssertEqual(prefixCollision.exitCode, 1)
        XCTAssertTrue(prefixCollision.standardError.contains("did not log consumption"))

        let exactMatch = try run(revision: "4")
        XCTAssertEqual(exactMatch.exitCode, 0, exactMatch.standardError)
        XCTAssertTrue(exactMatch.standardOutput.contains("revision=4 day=2026-07-17"), exactMatch.standardError)
    }

    func testTelemetryModeIncludesReleaseHUDAndWidgetSubsystem() throws {
        let script = try buildAndRunScript()

        XCTAssertTrue(
            script.contains(
                #"--predicate "subsystem == \"$BUNDLE_ID\" OR subsystem == \"local.tinybuddy\"""#
            )
        )
    }

    func testHUDVerificationRequiresExactTelemetryFromTheFreshAppProcess() throws {
        let script = try buildAndRunScript()
        let canonicalPathFunction = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: script)
        )
        let kernelPathFunction = try XCTUnwrap(
            shellFunction(named: "process_kernel_executable_path", in: script)
        )
        let executablePathFunction = try XCTUnwrap(
            shellFunction(named: "process_executable_path", in: script)
        )
        let installedFunction = try XCTUnwrap(
            shellFunction(named: "process_runs_from_installed_bundle", in: script)
        )
        let processIDsFunction = try XCTUnwrap(
            shellFunction(named: "process_ids", in: script)
        )
        let instancePidsFunction = try XCTUnwrap(
            shellFunction(named: "current_installed_instance_pids", in: script)
        )
        let verificationFunction = try XCTUnwrap(
            shellFunction(named: "verify_hud_window", in: script)
        )
        let fixture = try makeInstalledBundleFixture()
        let stubs = try makeProcessInspectionStubs(processes: [
            (pid: "4242", uid: "501", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
        ])
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyHUDLogTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeLog = temporaryDirectory.appendingPathComponent("fake-log.sh")
        try Data("""
        #!/bin/bash
        echo "$FAKE_HUD_MESSAGE"
        """.utf8).write(to: fakeLog)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeLog.path
        )

        func run(message: String) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            try runBash("""
            set -euo pipefail
            LOG_BIN=\(shellQuote(fakeLog.path))
            FAKE_HUD_MESSAGE=\(shellQuote(message))
            export FAKE_HUD_MESSAGE
            PS_BIN=\(shellQuote(stubs.ps.path))
            VMMAP_BIN=\(shellQuote(stubs.vmmap.path))
            CURRENT_USER_UID=501
            APP_NAME=TinyBuddy
            INSTALLED_APP=\(shellQuote(fixture.app.path))
            APP_RUNTIME_TIMEOUT=0
            \(canonicalPathFunction)
            \(kernelPathFunction)
            \(executablePathFunction)
            \(installedFunction)
            \(processIDsFunction)
            \(instancePidsFunction)
            \(verificationFunction)
            verify_hud_window \(shellQuote(fixture.executable))
            """)
        }

        let unrelatedWindow = try run(message: "HUD ready identifier=Settings width=284 height=520")
        XCTAssertEqual(unrelatedWindow.exitCode, 1)
        XCTAssertTrue(unrelatedWindow.standardError.contains("did not publish exact HUD-ready telemetry"))

        let exactHUD = try run(message: "HUD ready identifier=TinyBuddy.HUDWindow width=284 height=520")
        XCTAssertEqual(exactHUD.exitCode, 0)
        XCTAssertTrue(exactHUD.standardOutput.contains("pid=4242 width=284 height=520"))
    }

    func testHUDVerificationFollowsResidencyHandoverToTheReplacementInstance() throws {
        let script = try buildAndRunScript()
        let canonicalPathFunction = try XCTUnwrap(
            shellFunction(named: "canonical_filesystem_path", in: script)
        )
        let kernelPathFunction = try XCTUnwrap(
            shellFunction(named: "process_kernel_executable_path", in: script)
        )
        let executablePathFunction = try XCTUnwrap(
            shellFunction(named: "process_executable_path", in: script)
        )
        let installedFunction = try XCTUnwrap(
            shellFunction(named: "process_runs_from_installed_bundle", in: script)
        )
        let processIDsFunction = try XCTUnwrap(
            shellFunction(named: "process_ids", in: script)
        )
        let instancePidsFunction = try XCTUnwrap(
            shellFunction(named: "current_installed_instance_pids", in: script)
        )
        let verificationFunction = try XCTUnwrap(
            shellFunction(named: "verify_hud_window", in: script)
        )
        let fixture = try makeInstalledBundleFixture()
        let stubs = try makeProcessInspectionStubs(processes: [
            (pid: "201", uid: "501", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
            (pid: "202", uid: "501", comm: "Contents/MacOS/TinyBuddy", executable: fixture.executable),
        ])
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyHUDHandoverTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fakeLog = temporaryDirectory.appendingPathComponent("fake-log.sh")
        try writeExecutable("""
        #!/bin/bash
        case " $* " in
          *"processIdentifier == $FAKE_PID AND"*)
            echo "TinyBuddy[$FAKE_PID:4242] [local.tinybuddy:HUD] HUD ready identifier=TinyBuddy.HUDWindow width=284 height=520"
            ;;
        esac
        """, to: fakeLog)

        func run(publishingPID: String, rejected: String = "") throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            try runBash("""
            set -euo pipefail
            LOG_BIN=\(shellQuote(fakeLog.path))
            FAKE_PID=\(shellQuote(publishingPID))
            export FAKE_PID
            PS_BIN=\(shellQuote(stubs.ps.path))
            VMMAP_BIN=\(shellQuote(stubs.vmmap.path))
            CURRENT_USER_UID=501
            APP_NAME=TinyBuddy
            INSTALLED_APP=\(shellQuote(fixture.app.path))
            APP_RUNTIME_TIMEOUT=0
            \(canonicalPathFunction)
            \(kernelPathFunction)
            \(executablePathFunction)
            \(installedFunction)
            \(processIDsFunction)
            \(instancePidsFunction)
            \(verificationFunction)
            verify_hud_window \(shellQuote(fixture.executable)) \(shellQuote(rejected))
            """)
        }

        // The launched instance hands residency over to the launchd job and
        // exits; the replacement instance is the one that serves the HUD.
        let replacement = try run(publishingPID: "202")
        XCTAssertEqual(replacement.exitCode, 0, replacement.standardError)
        XCTAssertTrue(replacement.standardOutput.contains("pid=202 width=284 height=520"))

        let unrelatedProcess = try run(publishingPID: "999")
        XCTAssertEqual(unrelatedProcess.exitCode, 1)
        XCTAssertTrue(unrelatedProcess.standardError.contains("did not publish exact HUD-ready telemetry"))

        let rejectedInstances = try run(publishingPID: "202", rejected: "201 202")
        XCTAssertEqual(rejectedInstances.exitCode, 1)
    }

    func testFindWidgetExtensionRejectsDuplicateExtensions() throws {
        let findFunction = try XCTUnwrap(shellFunction(named: "find_widget_extension", in: try buildAndRunScript()))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyDuplicateWidgetTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Extensions/TinyBuddyWidgetExtension.appex"), withIntermediateDirectories: true)
        let result = try runBash("""
        set -euo pipefail
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        \(findFunction)
        find_widget_extension \(shellQuote(app.path))
        """)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("expected exactly one TinyBuddyWidgetExtension.appex"))
        XCTAssertTrue(result.standardError.contains("found 2"))
    }

    func testWidgetRegistrationPreservesTheUniqueInstalledRecordWithoutMutation() throws {
        let registrationFunction = try XCTUnwrap(
            shellFunction(named: "register_widget_extension", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyWidgetRegistrationTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let appex = app.appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        try FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)

        let result = try runBash("""
        set -euo pipefail
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        WIDGET_RUNTIME_TIMEOUT=0
        PLUGINKIT_BIN=/usr/bin/false
        RELEASE_WIDGET_REGISTRATION_PRESERVED=0
        find_widget_extension() { printf '%s\n' \(shellQuote(appex.path)); }
        registered_widget_paths() { printf '%s\n' \(shellQuote(appex.path)); }
        \(try widgetInstallRegistrationFunctions())
        \(registrationFunction)
        register_widget_extension \(shellQuote(app.path))
        printf 'preserved=%s\n' "$RELEASE_WIDGET_REGISTRATION_PRESERVED"
        """)

        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertTrue(result.standardOutput.contains("preserved existing widget extension registration"))
        XCTAssertTrue(result.standardOutput.contains("preserved=1"))
    }

    func testWidgetRegistrationAddFailureIsReturnedForCleanInstall() throws {
        let registrationFunction = try XCTUnwrap(
            shellFunction(named: "register_widget_extension", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyWidgetRegistrationTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let appex = app.appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        let fakePlugInKit = temporaryDirectory.appendingPathComponent("fake-pluginkit.sh")
        let commandLog = temporaryDirectory.appendingPathComponent("commands.log")
        try FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        echo "$*" >> "$FAKE_PLUGIN_COMMAND_LOG"
        if [ "$1" = "-a" ]; then
          exit 71
        fi
        exit 0
        """.utf8).write(to: fakePlugInKit)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakePlugInKit.path
        )

        let result = try runBash("""
        set -euo pipefail
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        WIDGET_RUNTIME_TIMEOUT=0
        PLUGINKIT_BIN=\(shellQuote(fakePlugInKit.path))
        FAKE_PLUGIN_COMMAND_LOG=\(shellQuote(commandLog.path))
        export FAKE_PLUGIN_COMMAND_LOG
        find_widget_extension() { printf '%s\n' \(shellQuote(appex.path)); }
        registered_widget_paths() { return 0; }
        \(try widgetInstallRegistrationFunctions())
        \(registrationFunction)
        register_widget_extension \(shellQuote(app.path)) 1
        """)

        XCTAssertEqual(result.exitCode, 71)
        let commands = try String(contentsOf: commandLog, encoding: .utf8)
        XCTAssertTrue(commands.contains("-a \(appex.path)"))
        XCTAssertFalse(commands.contains("-r "))
    }

    func testWidgetRegistrationRefusesMissingRecordOutsideCleanInstallWithoutMutation() throws {
        let registrationFunction = try XCTUnwrap(
            shellFunction(named: "register_widget_extension", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyWidgetRegistrationTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let appex = app.appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        let commandLog = temporaryDirectory.appendingPathComponent("commands.log")
        let fakePluginKit = temporaryDirectory.appendingPathComponent("fake-pluginkit.sh")
        try FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        echo "$*" >> "$FAKE_PLUGIN_COMMAND_LOG"
        exit 0
        """.utf8).write(to: fakePluginKit)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakePluginKit.path
        )

        let result = try runBash("""
        set -euo pipefail
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        WIDGET_RUNTIME_TIMEOUT=0
        PLUGINKIT_BIN=\(shellQuote(fakePluginKit.path))
        FAKE_PLUGIN_COMMAND_LOG=\(shellQuote(commandLog.path))
        export FAKE_PLUGIN_COMMAND_LOG
        find_widget_extension() { printf '%s\n' \(shellQuote(appex.path)); }
        registered_widget_paths() { return 0; }
        \(try widgetInstallRegistrationFunctions())
        \(registrationFunction)
        register_widget_extension \(shellQuote(app.path))
        """)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("allowed only during a clean install"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: commandLog.path))
    }

    func testWidgetRegistrationRefusesStaleRecordsWithoutMutation() throws {
        let registrationFunction = try XCTUnwrap(
            shellFunction(named: "register_widget_extension", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyWidgetRegistrationTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let app = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let appex = app.appendingPathComponent("Contents/PlugIns/TinyBuddyWidgetExtension.appex")
        let commandLog = temporaryDirectory.appendingPathComponent("commands.log")
        let fakePluginKit = temporaryDirectory.appendingPathComponent("fake-pluginkit.sh")
        try FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        echo "$*" >> "$FAKE_PLUGIN_COMMAND_LOG"
        exit 0
        """.utf8).write(to: fakePluginKit)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakePluginKit.path
        )

        let result = try runBash("""
        set -euo pipefail
        WIDGET_EXTENSION_NAME=TinyBuddyWidgetExtension
        WIDGET_RUNTIME_TIMEOUT=0
        PLUGINKIT_BIN=\(shellQuote(fakePluginKit.path))
        FAKE_PLUGIN_COMMAND_LOG=\(shellQuote(commandLog.path))
        export FAKE_PLUGIN_COMMAND_LOG
        find_widget_extension() { printf '%s\n' \(shellQuote(appex.path)); }
        registered_widget_paths() { printf '%s\n' /tmp/stale.appex; }
        \(try widgetInstallRegistrationFunctions())
        \(registrationFunction)
        register_widget_extension \(shellQuote(app.path))
        """)

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.standardError.contains("refusing to replace existing Widget registrations"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: commandLog.path))
    }

    func testRunReleaseStageReportsStageCommandAndLogAndPreservesExitCode() throws {
        let script = try buildAndRunScript()
        let stageFunctions = try [
            "write_release_status_file",
            "write_release_stage_status",
            "run_release_stage"
        ].map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseStageTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let result = try runBash("""
        set -euo pipefail
        RELEASE_EVIDENCE_DIR=\(shellQuote(temporaryDirectory.path))
        RELEASE_STAGE_INDEX=0
        RELEASE_ACTIVE_STAGE_PID=""
        RELEASE_SIGNAL_NAME=""
        RELEASE_SIGNAL_STATUS=0
        RELEASE_SIGNAL_FORWARDED=0
        forward_pending_release_signal_to_stage() { return 0; }
        failing_stage() { echo 'error: injected failure' >&2; return 37; }
        \(stageFunctions)
        run_release_stage injected-stage failing_stage
        """)

        XCTAssertEqual(result.exitCode, 37)
        XCTAssertTrue(result.standardError.contains("release stage failed: stage=injected-stage exit=37"))
        XCTAssertTrue(result.standardError.contains("failed command: failing_stage"))
        XCTAssertTrue(result.standardError.contains("stage log: \(temporaryDirectory.path)/01-injected-stage.log"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryDirectory.appendingPathComponent("01-injected-stage.log").path))
        let status = try String(
            contentsOf: temporaryDirectory.appendingPathComponent("01-injected-stage.status"),
            encoding: .utf8
        )
        XCTAssertTrue(status.contains("state=failed"))
        XCTAssertTrue(status.contains("exit_status=37"))
        XCTAssertTrue(status.contains("command=failing_stage"))
    }

    func testReleaseAcceptanceRunsFullOrderedGateAndReleaseModesRequireLocalOrSignedSigning() throws {
        let script = try buildAndRunScript()
        let acceptance = try XCTUnwrap(shellFunction(named: "run_release_acceptance_stages", in: script))
        let requiredStages = [
            "swift-test",
            "release-build",
            "candidate-contract",
            "environment-preflight",
            "primary-install",
            "same-version-reinstall",
            "final-fresh-verification",
            "residency-verification"
        ]
        var previousOffset = -1
        for stage in requiredStages {
            let offset = try XCTUnwrap(acceptance.range(of: stage)?.lowerBound).utf16Offset(in: acceptance)
            XCTAssertGreaterThan(offset, previousOffset)
            previousOffset = offset
        }
        XCTAssertTrue(
            modeBlock("release-acceptance|--release-acceptance", in: script)
                .contains("run_locked_release_workflow run_release_acceptance_stages")
        )
        XCTAssertTrue(script.contains("SIGNING_MODE=\"${TINYBUDDY_SIGNING_MODE:-local}\""))
        XCTAssertTrue(script.contains("local|signed)"))
        XCTAssertTrue(script.contains("$MODE requires TINYBUDDY_SIGNING_MODE=local or signed"))
        XCTAssertTrue(script.contains("SIGNING_ARGS=(CODE_SIGNING_ALLOWED=NO)"))
    }

    func testReleaseAcceptanceVerifiesResidencyAfterTheFreshRuntimeCheck() throws {
        let script = try buildAndRunScript()
        let acceptance = try XCTUnwrap(shellFunction(named: "run_release_acceptance_stages", in: script))

        let freshOffset = try XCTUnwrap(
            acceptance.range(of: "final-fresh-verification")
        ).lowerBound.utf16Offset(in: acceptance)
        let residencyOffset = try XCTUnwrap(
            acceptance.range(of: "residency-verification")
        ).lowerBound.utf16Offset(in: acceptance)
        XCTAssertLessThan(freshOffset, residencyOffset)
        XCTAssertTrue(acceptance.contains("verify_installed_residency"))
    }

    func testVerifyModeAssertsResidencyForTheLaunchedBundle() throws {
        let script = try buildAndRunScript()
        let block = modeBlock("--verify|verify", in: script)

        XCTAssertTrue(block.contains("verify_resident_agent_contract \"$APP_BUNDLE\""))
    }

    func testResidencyAssertionOnlyAppliesToTheCanonicalInstalledBundle() throws {
        let script = try buildAndRunScript()
        let functions = try [
            "canonical_filesystem_path",
            "run_residency_status_assertion",
            "verify_resident_agent_contract"
        ]
            .map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidencyContractTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let installDirectory = temporaryDirectory.appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: installDirectory, withIntermediateDirectories: true)
        let installedApp = installDirectory.appendingPathComponent("TinyBuddy.app")
        try FileManager.default.createDirectory(
            at: installedApp.appendingPathComponent("Contents/MacOS"),
            withIntermediateDirectories: true
        )
        let derivedDataApp = temporaryDirectory
            .appendingPathComponent("DerivedData/Build/Products/Debug/TinyBuddy.app")
        try FileManager.default.createDirectory(at: derivedDataApp, withIntermediateDirectories: true)

        let record = temporaryDirectory.appendingPathComponent("verifier-invocations")
        let passingVerifier = temporaryDirectory.appendingPathComponent("passing-verifier.sh")
        try writeExecutable("""
        #!/bin/bash
        printf '%s\\n' "$TINYBUDDY_RESIDENCY_APP" >>\(shellQuote(record.path))
        printf 'RESIDENCY status=ok checks=6 app=%s\\n' "$TINYBUDDY_RESIDENCY_APP"
        exit 0
        """, to: passingVerifier)
        let failingVerifier = temporaryDirectory.appendingPathComponent("failing-verifier.sh")
        try writeExecutable("""
        #!/bin/bash
        printf 'RESIDENCY status=failed checks=6 failures=1\\n' >&2
        exit 1
        """, to: failingVerifier)

        func probe(bundle: String, verifier: URL) throws -> (
            exitCode: Int32,
            standardOutput: String,
            standardError: String
        ) {
            try runBash("""
            set -uo pipefail
            APP_NAME=TinyBuddy
            INSTALL_DIR=\(shellQuote(installDirectory.path))
            INSTALLED_APP=\(shellQuote(installedApp.path))
            APP_GROUP_PREFERENCES_PLIST=/tmp/tinybuddy-residency-group.plist
            RESIDENCY_VERIFIER=\(shellQuote(verifier.path))
            RELEASE_VERIFIER_BINARY=""
            LAUNCHCTL_BIN=/bin/launchctl
            CODESIGN_BIN=/usr/bin/codesign
            LOG_BIN=/usr/bin/log
            PS_BIN=/bin/ps
            CURRENT_USER_UID=501
            \(functions)
            verify_resident_agent_contract \(shellQuote(bundle))
            """)
        }

        let canonical = try probe(bundle: installedApp.path, verifier: passingVerifier)
        XCTAssertEqual(canonical.exitCode, 0, canonical.standardError)
        XCTAssertTrue(canonical.standardOutput.contains("asserting the resident data source"))
        XCTAssertTrue(canonical.standardOutput.contains("RESIDENCY status=ok"))
        XCTAssertEqual(
            try String(contentsOf: record, encoding: .utf8),
            "\(installedApp.path)\n"
        )

        let failed = try probe(bundle: installedApp.path, verifier: failingVerifier)
        XCTAssertEqual(failed.exitCode, 1)
        XCTAssertTrue(failed.standardError.contains("RESIDENCY status=failed"))

        try FileManager.default.removeItem(at: record)
        let buildProduct = try probe(bundle: derivedDataApp.path, verifier: passingVerifier)
        XCTAssertEqual(buildProduct.exitCode, 0, buildProduct.standardError)
        XCTAssertTrue(buildProduct.standardOutput.contains("residency assertion skipped"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    }

    func testDailyInstallerResidentLoopRequiresAProvenPidOnlyWhenProgramIsMissing() throws {
        let repositoryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installer = try String(
            contentsOf: repositoryURL.appendingPathComponent("script/tb-install.sh"),
            encoding: .utf8
        )
        let canonicalizer = try XCTUnwrap(shellFunction(named: "canonical_filesystem_path", in: installer))
        let loop = try XCTUnwrap(scriptSection(
            startingAt: "resident_wait_iterations=$((RESIDENCY_ASSERT_TIMEOUT * 2))",
            endingBefore: "# 应用只在",
            in: installer
        ))
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyInstallerResidentLoopTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let installedApp = temporaryDirectory.appendingPathComponent("Applications/TinyBuddy.app")
        let executable = installedApp.appendingPathComponent("Contents/MacOS/TinyBuddy")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/bash\n".utf8).write(to: executable)

        func run(
            description: String,
            plistMatches: Bool,
            pathStub: String
        ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            let fakeLaunchctl = temporaryDirectory.appendingPathComponent("launchctl-\(UUID().uuidString).sh")
            try writeExecutable("#!/bin/bash\ncat <<'JOB'\n\(description)\nJOB\n", to: fakeLaunchctl)
            let scriptText = """
            set -uo pipefail
            APP_NAME=TinyBuddy
            INSTALL_APP=\(shellQuote(installedApp.path))
            RESIDENT_PLIST=\(shellQuote(installedApp.appendingPathComponent("Contents/Library/LaunchAgents/com.ryukeili.TinyBuddy.resident.plist").path))
            RESIDENCY_ASSERT_TIMEOUT=1
            LAUNCHCTL_BIN=\(shellQuote(fakeLaunchctl.path))
            resident_plist_matches_install=\(plistMatches ? 1 : 0)
            process_executable_path() { \(pathStub); }
            \(canonicalizer)
            \(loop)
            printf 'verified=%s program=%s\\n' "$resident_verified" "${resident_program:-}"
            """
            return try runBash(scriptText)
        }

        let matchingPath = "printf '%s\\n' \(shellQuote(executable.path))"
        let accepted = try run(
            description: "\tstate = running\n\tpid = 4242",
            plistMatches: true,
            pathStub: matchingPath
        )
        XCTAssertEqual(accepted.exitCode, 0, accepted.standardError)
        XCTAssertTrue(accepted.standardOutput.contains("verified=1"))

        // A present-but-wrong program is authoritative even when the pid matches.
        let wrongProgram = try run(
            description: "\tstate = running\n\tprogram = /tmp/elsewhere/TinyBuddy.app/Contents/MacOS/TinyBuddy\n\tpid = 4242",
            plistMatches: true,
            pathStub: matchingPath
        )
        XCTAssertEqual(wrongProgram.exitCode, 0, wrongProgram.standardError)
        XCTAssertTrue(wrongProgram.standardOutput.contains("verified=0"))

        let unprovenPlist = try run(
            description: "\tstate = running\n\tpid = 4242",
            plistMatches: false,
            pathStub: matchingPath
        )
        XCTAssertEqual(unprovenPlist.exitCode, 0, unprovenPlist.standardError)
        XCTAssertTrue(unprovenPlist.standardOutput.contains("verified=0"))

        let unprovablePid = try run(
            description: "\tstate = running\n\tpid = 4242",
            plistMatches: true,
            pathStub: "return 1"
        )
        XCTAssertEqual(unprovablePid.exitCode, 0, unprovablePid.standardError)
        XCTAssertTrue(unprovablePid.standardOutput.contains("verified=0"))

        let noPid = try run(description: "\tstate = running", plistMatches: true, pathStub: matchingPath)
        XCTAssertEqual(noPid.exitCode, 0, noPid.standardError)
        XCTAssertTrue(noPid.standardOutput.contains("verified=0"))
    }

    func testResidentPreflightAcceptsAMissingProgramOnlyWhenPidAndPlistProveTheCanonicalInstall() throws {
        let script = try buildAndRunScript()
        let functions = try [
            "canonical_filesystem_path",
            "process_executable_path",
            "resident_agent_domain",
            "resident_agent_job_description",
            "resident_agent_job_field",
            "verify_resident_agent_preflight"
        ]
            .map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyResidentPreflightTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let installedApp = temporaryDirectory.appendingPathComponent("Applications/TinyBuddy.app")
        let executable = installedApp.appendingPathComponent("Contents/MacOS/TinyBuddy")
        let agentDirectory = installedApp.appendingPathComponent("Contents/Library/LaunchAgents")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
        try Data("#!/bin/bash\n".utf8).write(to: executable)
        let checkedInPlist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(
                "Resources/TinyBuddyApp/LaunchAgents/com.ryukeili.TinyBuddy.resident.plist"
            )
        try FileManager.default.copyItem(
            at: checkedInPlist,
            to: agentDirectory.appendingPathComponent("com.ryukeili.TinyBuddy.resident.plist")
        )

        func probe(
            description: String,
            pathStub: String,
            codesignExit: Int = 0
        ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            let fakeLaunchctl = temporaryDirectory.appendingPathComponent("launchctl-\(UUID().uuidString).sh")
            try writeExecutable("#!/bin/bash\ncat <<'JOB'\n\(description)\nJOB\n", to: fakeLaunchctl)
            let fakeCodesign = temporaryDirectory.appendingPathComponent("codesign-\(UUID().uuidString).sh")
            try writeExecutable("#!/bin/bash\nexit \(codesignExit)\n", to: fakeCodesign)
            return try runBash("""
            set -uo pipefail
            APP_NAME=TinyBuddy
            INSTALLED_APP=\(shellQuote(installedApp.path))
            RESIDENT_AGENT_LABEL=com.ryukeili.TinyBuddy.resident
            RESIDENT_AGENT_PLIST_NAME=com.ryukeili.TinyBuddy.resident.plist
            LAUNCHCTL_BIN=\(shellQuote(fakeLaunchctl.path))
            CODESIGN_BIN=\(shellQuote(fakeCodesign.path))
            PLIST_BUDDY_BIN=/usr/libexec/PlistBuddy
            CURRENT_USER_UID=501
            \(functions)
            process_executable_path() { \(pathStub); }
            verify_resident_agent_preflight
            """)
        }

        let matchingPath = "printf '%s\\n' \(shellQuote(executable.path))"
        let accepted = try probe(description: "\tstate = running\n\tpid = 4242", pathStub: matchingPath)
        XCTAssertEqual(accepted.exitCode, 0, accepted.standardError)
        XCTAssertTrue(accepted.standardOutput.contains("via pid"))

        // A present-but-wrong program is authoritative: the matching pid must
        // not downgrade the explicit error.
        let wrongProgram = try probe(description: """
        \tstate = running
        \tprogram = /tmp/elsewhere/TinyBuddy.app/Contents/MacOS/TinyBuddy
        \tpid = 4242
        """, pathStub: matchingPath)
        XCTAssertEqual(wrongProgram.exitCode, 1)
        XCTAssertTrue(wrongProgram.standardError.contains("points at another executable"))

        let noPid = try probe(description: "\tstate = running", pathStub: matchingPath)
        XCTAssertEqual(noPid.exitCode, 1)
        XCTAssertTrue(noPid.standardError.contains("no running pid"))

        let wrongPid = try probe(
            description: "\tstate = running\n\tpid = 4242",
            pathStub: "printf '%s\\n' /bin/sleep"
        )
        XCTAssertEqual(wrongPid.exitCode, 1)
        XCTAssertTrue(wrongPid.standardError.contains("points at another executable"))

        let badSignature = try probe(
            description: "\tstate = running\n\tpid = 4242",
            pathStub: matchingPath,
            codesignExit: 1
        )
        XCTAssertEqual(badSignature.exitCode, 1)
        XCTAssertTrue(badSignature.standardError.contains("signature is invalid"))
    }

    func testReleaseVerificationRequiresRunningAppAndWidgetFromInstalledBundle() throws {
        let script = try buildAndRunScript()
        let verificationFunction = try XCTUnwrap(
            shellFunction(named: "verify_release_app", in: script)
        )

        XCTAssertTrue(verificationFunction.contains("verify_installed_matches_build"))
        XCTAssertTrue(verificationFunction.contains("wait_for_running_bundle_process"))
        XCTAssertTrue(verificationFunction.contains("$APP_NAME"))
        XCTAssertTrue(verificationFunction.contains("$WIDGET_EXTENSION_NAME"))
        XCTAssertTrue(verificationFunction.contains("verify_installed_sandbox_bookmark_recovery"))
        XCTAssertTrue(verificationFunction.contains("verify_hud_window"))
        XCTAssertTrue(verificationFunction.contains("verify_authorization_record_preservation"))
        XCTAssertTrue(verificationFunction.contains("verify_shared_snapshot_contract"))
        XCTAssertTrue(verificationFunction.contains("verify_hud_snapshot_consumption"))
        XCTAssertTrue(verificationFunction.contains("verify_widget_snapshot_consumption"))
        XCTAssertTrue(verificationFunction.contains("$RELEASE_REFRESH_WIDGET_CONTENT_CHANGED"))
        XCTAssertTrue(verificationFunction.contains("verify_running_bundle_process"))
        XCTAssertTrue(verificationFunction.contains("${RELEASE_HAD_PREVIOUS:-0}"))
        XCTAssertTrue(verificationFunction.contains("${RELEASE_SWITCHED:-0}"))
        XCTAssertTrue(verificationFunction.contains("allow_widget_registration_add=1"))
        XCTAssertTrue(verificationFunction.contains("$allow_widget_registration_add"))
        let appWaitOffset = try XCTUnwrap(
            verificationFunction.range(of: "wait_for_running_bundle_process \"$APP_NAME\"")
        ).lowerBound.utf16Offset(in: verificationFunction)
        let hudOffset = try XCTUnwrap(
            verificationFunction.range(of: "verify_hud_window")
        ).lowerBound.utf16Offset(in: verificationFunction)
        let widgetWaitOffset = try XCTUnwrap(
            verificationFunction.range(of: "wait_for_running_bundle_process \"$WIDGET_EXTENSION_NAME\"")
        ).lowerBound.utf16Offset(in: verificationFunction)
        XCTAssertLessThan(appWaitOffset, hudOffset)
        XCTAssertLessThan(hudOffset, widgetWaitOffset)
        let sharedSnapshotOffset = try XCTUnwrap(
            verificationFunction.range(of: "verify_shared_snapshot_contract")
        ).lowerBound.utf16Offset(in: verificationFunction)
        let hudConsumptionOffset = try XCTUnwrap(
            verificationFunction.range(of: "verify_hud_snapshot_consumption")
        ).lowerBound.utf16Offset(in: verificationFunction)
        let widgetConsumptionOffset = try XCTUnwrap(
            verificationFunction.range(of: "verify_widget_snapshot_consumption")
        ).lowerBound.utf16Offset(in: verificationFunction)
        XCTAssertLessThan(sharedSnapshotOffset, hudConsumptionOffset)
        XCTAssertLessThan(hudConsumptionOffset, widgetConsumptionOffset)
        let refreshedWidgetWaitOffset = try XCTUnwrap(
            verificationFunction.range(
                of: "wait_for_running_bundle_process \\",
                range: verificationFunction.index(
                    verificationFunction.startIndex,
                    offsetBy: hudConsumptionOffset
                )..<verificationFunction.endIndex
            )
        ).lowerBound.utf16Offset(in: verificationFunction)
        XCTAssertLessThan(hudConsumptionOffset, refreshedWidgetWaitOffset)
        XCTAssertLessThan(refreshedWidgetWaitOffset, widgetConsumptionOffset)
        let finalAppProcessOffset = try XCTUnwrap(
            verificationFunction.range(of: "verify_running_bundle_process")
        ).lowerBound.utf16Offset(in: verificationFunction)
        let finalWidgetProcessOffset = try XCTUnwrap(
            verificationFunction.range(
                of: "verify_running_bundle_process",
                range: verificationFunction.index(
                    verificationFunction.startIndex,
                    offsetBy: finalAppProcessOffset + 1
                )..<verificationFunction.endIndex
            )
        ).lowerBound.utf16Offset(in: verificationFunction)
        XCTAssertLessThan(widgetConsumptionOffset, finalAppProcessOffset)
        XCTAssertLessThan(finalAppProcessOffset, finalWidgetProcessOffset)
        XCTAssertTrue(
            verificationFunction[
                verificationFunction.index(
                    verificationFunction.startIndex,
                    offsetBy: finalWidgetProcessOffset
                )...
            ].contains("$widget_executable")
        )
    }

    func testReleaseBundleRequiresExpectedSigningIdentityEntitlementsAndUniqueWidget() throws {
        let script = try buildAndRunScript()
        let bundleVerification = try XCTUnwrap(
            shellFunction(named: "verify_release_bundle", in: script)
        )
        let signingVerification = try XCTUnwrap(
            shellFunction(named: "verify_code_signing_contract", in: script)
        )

        XCTAssertTrue(bundleVerification.contains("verify_code_signing_contract"))
        XCTAssertTrue(bundleVerification.contains("verify_widget_extension_bundle"))
        XCTAssertTrue(signingVerification.contains("$EXPECTED_TEAM_ID"))
        XCTAssertTrue(signingVerification.contains("com.apple.security.app-sandbox"))
        XCTAssertTrue(signingVerification.contains("com.apple.security.files.bookmarks.app-scope"))
        XCTAssertTrue(signingVerification.contains("com.apple.security.files.user-selected.read-only"))
        XCTAssertTrue(signingVerification.contains("require_app_group_entitlement"))
        XCTAssertTrue(signingVerification.contains("signing_leaf_authority"))
        XCTAssertTrue(signingVerification.contains("Apple Development:"))
        XCTAssertTrue(signingVerification.contains("SIGNING_MODE\" = \"local"))
        XCTAssertTrue(signingVerification.contains("embedded.provisionprofile"))
        XCTAssertTrue(signingVerification.contains("require_entitlement_key_count \"$app_entitlements\" 4"))
        XCTAssertTrue(signingVerification.contains("require_entitlement_key_count \"$widget_entitlements\" 2"))
        XCTAssertTrue(signingVerification.contains("com.apple.application-identifier"))
        XCTAssertTrue(signingVerification.contains("com.apple.developer.team-identifier"))
        XCTAssertTrue(signingVerification.contains("com.apple.security.get-task-allow"))
        XCTAssertTrue(signingVerification.contains("require_entitlement_key_count \"$app_entitlements\" 7"))
        XCTAssertTrue(signingVerification.contains("require_entitlement_key_count \"$widget_entitlements\" 5"))
    }

    func testEntitlementAllowlistRejectsAnAdditionalFileAccessKey() throws {
        let keyCountFunction = try XCTUnwrap(
            shellFunction(named: "require_entitlement_key_count", in: try buildAndRunScript())
        )
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyEntitlementTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let expected = temporaryDirectory.appendingPathComponent("expected.plist")
        let unexpected = temporaryDirectory.appendingPathComponent("unexpected.plist")
        var entitlements: [String: Any] = [
            "com.apple.application-identifier": "JYL9G28DP3.com.ryukeili.TinyBuddy",
            "com.apple.developer.team-identifier": "JYL9G28DP3",
            "com.apple.security.app-sandbox": true,
            "com.apple.security.application-groups": ["group.com.ryukeili.TinyBuddy"],
            "com.apple.security.files.bookmarks.app-scope": true,
            "com.apple.security.files.user-selected.read-only": true,
            "com.apple.security.get-task-allow": true
        ]
        try writePropertyList(entitlements, to: expected)
        entitlements["com.apple.security.files.user-selected.read-write"] = true
        try writePropertyList(entitlements, to: unexpected)

        func run(plist: URL) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
            try runBash("""
            set -euo pipefail
            \(keyCountFunction)
            require_entitlement_key_count \(shellQuote(plist.path)) 7
            """)
        }

        XCTAssertEqual(try run(plist: expected).exitCode, 0)
        let rejected = try run(plist: unexpected)
        XCTAssertEqual(rejected.exitCode, 1)
        XCTAssertTrue(rejected.standardError.contains("unexpected top-level keys"))
    }


    func testHUDReadyTelemetryRequiresAVisibleExactSizeHUDWindow() throws {
        let appSource = try tinyBuddyAppSource()

        XCTAssertTrue(appSource.contains("window.isVisible"))
        XCTAssertTrue(appSource.contains("!window.isMiniaturized"))
        XCTAssertTrue(appSource.contains("window.screen != nil"))
        XCTAssertTrue(appSource.contains("window.alphaValue > 0"))
        XCTAssertTrue(appSource.contains("abs(window.contentLayoutRect.width - targetSize.width) < 0.5"))
        XCTAssertTrue(appSource.contains("publishTinyBuddyHUDReadyWhenVisible(window)"))
    }

    func testSandboxBookmarkRecoveryVerificationRequiresFreshSuccessfulSandboxStatus() throws {
        let statusDate = Date(timeIntervalSince1970: 1_700_000_100)
        let successful = try runSandboxRecoveryProbe(
            executableDate: Date(timeIntervalSince1970: 1_700_000_000),
            statusDate: statusDate,
            baselineDate: Date(timeIntervalSince1970: 1_700_000_050),
            outcome: "partial",
            authorizedRootCount: 2,
            savedRecordCount: 2,
            trigger: "reopen",
            widgetContentChanged: false,
            widgetReloaded: false
        )

        XCTAssertEqual(successful.exitCode, 0)
        XCTAssertTrue(successful.standardOutput.contains("verified sandbox bookmark recovery"))
        XCTAssertTrue(successful.standardOutput.contains("authorized_roots=2"))
        XCTAssertTrue(successful.standardOutput.contains("outcome=partial"))
        XCTAssertTrue(successful.standardOutput.contains("trigger=reopen"))
        XCTAssertTrue(successful.standardOutput.contains("widget_content_changed=false"))
        XCTAssertTrue(successful.standardOutput.contains("widget_reloaded=false"))

        let firstLaunch = try runSandboxRecoveryProbe(
            executableDate: Date(timeIntervalSince1970: 1_700_000_000),
            statusDate: statusDate,
            baselineDate: Date(timeIntervalSince1970: 1_700_000_050),
            outcome: "skipped",
            authorizedRootCount: 0,
            savedRecordCount: 0,
            diagnosticReason: "authorizationRequired"
        )

        XCTAssertEqual(firstLaunch.exitCode, 0)
        XCTAssertTrue(firstLaunch.standardOutput.contains("verified first-launch authorization state"))
        XCTAssertTrue(firstLaunch.standardOutput.contains("trigger=launch"))
        XCTAssertTrue(firstLaunch.standardOutput.contains("widget_reloaded=true"))

        let reusedBaseline = try runSandboxRecoveryProbe(
            executableDate: Date(timeIntervalSince1970: 1_700_000_000),
            statusDate: statusDate,
            baselineDate: statusDate,
            outcome: "succeeded",
            authorizedRootCount: 2,
            savedRecordCount: 2
        )

        XCTAssertEqual(reusedBaseline.exitCode, 1)
        XCTAssertTrue(reusedBaseline.standardError.contains("did not publish a fresh"))

        let unrelatedTrigger = try runSandboxRecoveryProbe(
            executableDate: Date(timeIntervalSince1970: 1_700_000_000),
            statusDate: statusDate,
            baselineDate: Date(timeIntervalSince1970: 1_700_000_050),
            outcome: "succeeded",
            authorizedRootCount: 2,
            savedRecordCount: 2,
            trigger: "timer",
            widgetContentChanged: false,
            widgetReloaded: false
        )

        XCTAssertEqual(unrelatedTrigger.exitCode, 1)
        XCTAssertTrue(unrelatedTrigger.standardError.contains("did not publish a fresh"))

        let failedRequiredReload = try runSandboxRecoveryProbe(
            executableDate: Date(timeIntervalSince1970: 1_700_000_000),
            statusDate: statusDate,
            baselineDate: Date(timeIntervalSince1970: 1_700_000_050),
            outcome: "succeeded",
            authorizedRootCount: 2,
            savedRecordCount: 2,
            trigger: "launch",
            widgetContentChanged: true,
            widgetReloaded: false
        )

        XCTAssertEqual(failedRequiredReload.exitCode, 1)
        XCTAssertTrue(failedRequiredReload.standardError.contains("observed_widget_content_changed=true"))
        XCTAssertTrue(failedRequiredReload.standardError.contains("observed_widget_reloaded=false"))

        let corruptSavedAuthorization = try runSandboxRecoveryProbe(
            executableDate: Date(timeIntervalSince1970: 1_700_000_000),
            statusDate: statusDate,
            baselineDate: Date(timeIntervalSince1970: 1_700_000_050),
            outcome: "failed",
            authorizedRootCount: 0,
            savedRecordCount: 1
        )

        XCTAssertEqual(corruptSavedAuthorization.exitCode, 1)
        XCTAssertFalse(corruptSavedAuthorization.standardOutput.contains("check skipped"))
    }

    func testSavedGitScanRootRecordCountIncludesMalformedPersistedEntries() throws {
        let preferences = try makeTemporaryDirectory(named: "TinyBuddySavedRootRecordCountTests")
            .appendingPathComponent("preferences.plist")
        defer { try? FileManager.default.removeItem(at: preferences.deletingLastPathComponent()) }
        try writePropertyList([
            "tinybuddy.gitScanRoots.records.v2": [
                ["bookmarkData": Data("valid-shape-not-required".utf8)],
                "malformed-record"
            ]
        ], to: preferences)

        let function = try XCTUnwrap(
            scriptSection(
                startingAt: "saved_git_scan_root_record_count() {",
                endingBefore: "\ngit_refresh_status_value() {",
                in: try buildAndRunScript()
            )
        )
        let probe = """
        set -euo pipefail
        APP_PREFERENCES_PLIST=\(shellQuote(preferences.path))
        GIT_SCAN_ROOT_RECORDS_KEY=tinybuddy.gitScanRoots.records.v2
        GIT_SCAN_ROOT_BOOKMARK_KEY=tinybuddy.gitScanRoots.bookmarkData
        \(function)
        saved_git_scan_root_record_count
        """

        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines), "2")
    }

    private func buildAndRunScript() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("script/build_and_run.sh")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func tinyBuddyAppSource() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/TinyBuddy/TinyBuddyApp.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func widgetInstallRegistrationFunctions() throws -> String {
        try ["canonical_filesystem_path", "registered_install_widget_paths"]
            .map { try XCTUnwrap(shellFunction(named: $0, in: try buildAndRunScript())) }
            .joined(separator: "\n")
    }

    private func shellFunction(named name: String, in script: String) -> String? {
        let startMarker = "\(name)() {"
        guard let start = script.range(of: startMarker),
              let end = script.range(of: "\n}\n", range: start.lowerBound..<script.endIndex) else {
            return nil
        }
        return String(script[start.lowerBound..<end.upperBound])
    }

    private func resolveSavedGitScanRootsProbe(_ preferencesPlist: URL) throws -> String {
        let function = try XCTUnwrap(
            scriptSection(
                startingAt: "resolve_saved_git_scan_roots() {",
                endingBefore: "\nSIGNING_ARGS=()",
                in: try buildAndRunScript()
            )
        )
        return """
        set -euo pipefail
        APP_PREFERENCES_PLIST=\(shellQuote(preferencesPlist.path))
        GIT_SCAN_ROOT_RECORDS_KEY=tinybuddy.gitScanRoots.records.v2
        GIT_SCAN_ROOT_BOOKMARK_KEY=tinybuddy.gitScanRoots.bookmarkData
        \(function)
        resolve_saved_git_scan_roots
        """
    }

    private func runSandboxRecoveryProbe(
        executableDate: Date,
        statusDate: Date,
        baselineDate: Date,
        outcome: String,
        authorizedRootCount: Int,
        savedRecordCount: Int,
        diagnosticReason: String = "",
        trigger: String = "launch",
        widgetContentChanged: Bool = true,
        widgetReloaded: Bool = true
    ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
        let script = try buildAndRunScript()
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddySandboxRecoveryTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let installedApp = temporaryDirectory.appendingPathComponent("TinyBuddy.app")
        let executable = installedApp.appendingPathComponent("Contents/MacOS/TinyBuddy")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("binary".utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.modificationDate: executableDate],
            ofItemAtPath: executable.path
        )

        let groupPreferences = temporaryDirectory.appendingPathComponent("group.plist")
        try writePropertyList([
            "tinybuddy.gitRefreshStatus.refreshedAt": statusDate,
            "tinybuddy.gitRefreshStatus.trigger": trigger,
            "tinybuddy.gitRefreshStatus.outcome": outcome,
            "tinybuddy.gitRefreshStatus.diagnostic.reason": diagnosticReason,
            "tinybuddy.gitRefreshStatus.metrics.authorizedRootCount": authorizedRootCount,
            "tinybuddy.gitRefreshStatus.metrics.repositoryCount": 3,
            "tinybuddy.gitRefreshStatus.metrics.cacheHitCount": 1,
            "tinybuddy.gitRefreshStatus.metrics.recomputedRepositoryCount": 2,
            "tinybuddy.gitRefreshStatus.metrics.invalidRepositoryCount": 0,
            "tinybuddy.gitRefreshStatus.metrics.sharedDataWritten": true,
            "tinybuddy.gitRefreshStatus.metrics.widgetContentChanged": widgetContentChanged,
            "tinybuddy.gitRefreshStatus.metrics.widgetReloaded": widgetReloaded
        ], to: groupPreferences)

        let functions = try [
            "git_refresh_status_value",
            "git_refresh_status_epoch",
            "verify_installed_sandbox_bookmark_recovery"
        ].map { name in
            try XCTUnwrap(shellFunction(named: name, in: script))
        }.joined(separator: "\n")
        let probe = """
        set -euo pipefail
        APP_NAME=TinyBuddy
        INSTALLED_APP=\(shellQuote(installedApp.path))
        APP_GROUP_PREFERENCES_PLIST=\(shellQuote(groupPreferences.path))
        GIT_REFRESH_STATUS_DATE_KEY=tinybuddy.gitRefreshStatus.refreshedAt
        GIT_REFRESH_STATUS_TRIGGER_KEY=tinybuddy.gitRefreshStatus.trigger
        GIT_REFRESH_STATUS_OUTCOME_KEY=tinybuddy.gitRefreshStatus.outcome
        GIT_REFRESH_STATUS_DIAGNOSTIC_REASON_KEY=tinybuddy.gitRefreshStatus.diagnostic.reason
        GIT_REFRESH_STATUS_AUTHORIZED_ROOT_COUNT_KEY=tinybuddy.gitRefreshStatus.metrics.authorizedRootCount
        GIT_REFRESH_STATUS_REPOSITORY_COUNT_KEY=tinybuddy.gitRefreshStatus.metrics.repositoryCount
        GIT_REFRESH_STATUS_CACHE_HIT_COUNT_KEY=tinybuddy.gitRefreshStatus.metrics.cacheHitCount
        GIT_REFRESH_STATUS_RECOMPUTED_REPOSITORY_COUNT_KEY=tinybuddy.gitRefreshStatus.metrics.recomputedRepositoryCount
        GIT_REFRESH_STATUS_INVALID_REPOSITORY_COUNT_KEY=tinybuddy.gitRefreshStatus.metrics.invalidRepositoryCount
        GIT_REFRESH_STATUS_SHARED_DATA_WRITTEN_KEY=tinybuddy.gitRefreshStatus.metrics.sharedDataWritten
        GIT_REFRESH_STATUS_WIDGET_CONTENT_CHANGED_KEY=tinybuddy.gitRefreshStatus.metrics.widgetContentChanged
        GIT_REFRESH_STATUS_WIDGET_RELOADED_KEY=tinybuddy.gitRefreshStatus.metrics.widgetReloaded
        SANDBOX_RECOVERY_TIMEOUT=0
        \(functions)
        verify_installed_sandbox_bookmark_recovery \
          \(savedRecordCount) \
          \(Int(baselineDate.timeIntervalSince1970)) \
          \(Int(executableDate.timeIntervalSince1970))
        """
        return try runBash(probe)
    }

    private func assertSuccessfulReleaseInstall(
        rollbackFunction: String,
        installFunction: String,
        previousMarker: String?
    ) throws {
        let temporaryDirectory = try makeTemporaryDirectory(named: "TinyBuddyReleaseInstallTests")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let candidateApp = temporaryDirectory.appendingPathComponent("candidate/TinyBuddy.app")
        let installedApp = temporaryDirectory.appendingPathComponent("install/TinyBuddy.app")
        let preferencesSentinel = temporaryDirectory
            .appendingPathComponent("container/Library/Preferences/com.ryukeili.TinyBuddy.plist")
        try FileManager.default.createDirectory(at: candidateApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: installedApp.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: preferencesSentinel.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("new".utf8).write(to: candidateApp.appendingPathComponent("marker"))
        let initialPreferences = Data("authorized-bookmark-sentinel".utf8)
        try initialPreferences.write(to: preferencesSentinel)
        if let previousMarker {
            try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)
            try Data(previousMarker.utf8).write(to: installedApp.appendingPathComponent("marker"))
        }

        let probe = """
        set -euo pipefail
        APP_NAME=TinyBuddy
        APP_BUNDLE=\(shellQuote(candidateApp.path))
        INSTALL_DIR=\(shellQuote(installedApp.deletingLastPathComponent().path))
        INSTALLED_APP=\(shellQuote(installedApp.path))
        RELEASE_TRANSACTION_DIR=""
        RELEASE_STAGED_APP=""
        RELEASE_BACKUP_APP=""
        RELEASE_HAD_PREVIOUS=0
        RELEASE_SWITCHED=0
        RELEASE_PREVIOUS_APP_WAS_RUNNING=0
        validate_release_install_paths() { return 0; }
        verify_widget_registration_preflight() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        \(atomicExchangeReleaseAppsStub)
        activate_and_verify_release_app() { return 0; }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """
        let result = try runBash(probe)

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(try String(contentsOf: installedApp.appendingPathComponent("marker"), encoding: .utf8), "new")
        XCTAssertEqual(try Data(contentsOf: preferencesSentinel), initialPreferences)
        XCTAssertTrue(result.standardOutput.contains("transactionally installed"))
        XCTAssertFalse(result.standardError.contains("rolled back"))
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: installedApp.deletingLastPathComponent().path)
                .contains(where: { $0.hasPrefix(".TinyBuddy.install.") })
        )
    }

    private func runReleaseInstallProbe(
        rollbackFunction: String,
        installFunction: String,
        candidateApp: URL,
        installedApp: URL
    ) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
        try runBash(releaseInstallProbePreamble(candidateApp: candidateApp, installedApp: installedApp) + """
        validate_release_install_paths() { return 0; }
        saved_git_scan_root_record_count() { echo 1; }
        saved_git_scan_root_record_identity() { echo v2:test-identity; }
        verify_release_bundle() { [ -d "$1" ]; }
        capture_release_runtime() { return 0; }
        stop_release_runtime() { return 0; }
        activate_and_verify_release_app() { return 0; }
        \(rollbackFunction)
        \(installFunction)
        install_release_app
        """)
    }

    private func releaseInstallProbePreamble(candidateApp: URL, installedApp: URL) -> String {
        """
        set -euo pipefail
        APP_NAME=TinyBuddy
        APP_BUNDLE=\(shellQuote(candidateApp.path))
        INSTALL_DIR=\(shellQuote(installedApp.deletingLastPathComponent().path))
        INSTALLED_APP=\(shellQuote(installedApp.path))
        RELEASE_TRANSACTION_DIR=""
        RELEASE_STAGED_APP=""
        RELEASE_BACKUP_APP=""
        RELEASE_HAD_PREVIOUS=0
        RELEASE_SWITCHED=0
        RELEASE_PREVIOUS_APP_WAS_RUNNING=0
        verify_widget_registration_preflight() { return 0; }
        \(atomicExchangeReleaseAppsStub)
        """ + "\n"
    }

    private var atomicExchangeReleaseAppsStub: String {
        """
        release_path_identity() {
          /usr/bin/stat -f '%d:%i' "$1"
        }
        atomic_place_release_candidate() {
          local source_path="$1"
          local destination_path="$2"
          if [ -e "$destination_path" ] || [ -L "$destination_path" ]; then
            return 73
          fi
          /bin/mv "$source_path" "$destination_path" || return $?
          printf 'TINYBUDDY_RELEASE_INSTALLER_INSTALLED\n'
        }
        atomic_exchange_release_apps() {
          local first_path="$1"
          local second_path="$2"
          local temporary_path="$1.exchange"
          /bin/mv "$first_path" "$temporary_path" || return $?
          if ! /bin/mv "$second_path" "$first_path"; then
            /bin/mv "$temporary_path" "$first_path" || true
            return 1
          fi
          /bin/mv "$temporary_path" "$second_path" || return $?
          printf 'TINYBUDDY_RELEASE_INSTALLER_EXCHANGED\n'
        }
        """
    }

    private func replaceTestBundle(at app: URL, version: String, build: String) throws {
        if FileManager.default.fileExists(atPath: app.path) {
            try FileManager.default.removeItem(at: app)
        }
        let plist = app.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writePropertyList([
            "CFBundleIdentifier": "com.ryukeili.TinyBuddy",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build
        ], to: plist)
        try Data("\(version)+\(build)".utf8).write(to: app.appendingPathComponent("marker"))
    }

    private func bundleVersion(at app: URL) throws -> String {
        try bundleValue(at: app, key: "CFBundleShortVersionString")
    }

    private func bundleBuild(at app: URL) throws -> String {
        try bundleValue(at: app, key: "CFBundleVersion")
    }

    private func bundleValue(at app: URL, key: String) throws -> String {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try XCTUnwrap(plist[key] as? String)
    }

    private func releaseInstallScenario(candidateApp: URL, installedApp: URL) throws -> String {
        let script = try buildAndRunScript()
        let functions = try ["compare_numeric_versions", "release_install_scenario"]
            .map { try XCTUnwrap(shellFunction(named: $0, in: script)) }
            .joined(separator: "\n")
        let result = try runBash("""
        set -euo pipefail
        APP_BUNDLE=\(shellQuote(candidateApp.path))
        INSTALLED_APP=\(shellQuote(installedApp.path))
        \(functions)
        release_install_scenario
        """)
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func transactionResidueExists(in installDirectory: URL) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: installDirectory.path)
            .contains(where: { $0.hasPrefix(".TinyBuddy.install.") })
    }

    private func scriptSection(startingAt startMarker: String, endingBefore endMarker: String, in script: String) -> String? {
        guard let start = script.range(of: startMarker),
              let end = script.range(of: endMarker, range: start.upperBound..<script.endIndex) else {
            return nil
        }
        return String(script[start.lowerBound..<end.lowerBound])
    }

    private func makeTemporaryDirectory(named prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix).\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeExecutable(_ contents: String, to url: URL) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: url.path
        )
    }

    private func bookmarkData(for url: URL) throws -> Data {
        try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func writePropertyList(_ propertyList: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: propertyList,
            format: .binary,
            options: 0
        )
        try data.write(to: url)
    }

    private func normalizedPath(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func modeBlock(_ label: String, in script: String) -> String {
        let startMarker = "  \(label))"
        guard let start = script.range(of: startMarker, options: .backwards),
              let end = script.range(of: "    ;;", range: start.upperBound..<script.endIndex) else {
            return ""
        }
        return String(script[start.lowerBound..<end.upperBound])
    }

    private func runBash(_ script: String) throws -> (exitCode: Int32, standardOutput: String, standardError: String) {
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
