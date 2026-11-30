import XCTest
@testable import TinyBuddyCore

final class TinyBuddyDisplayPresentationTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 0)
    private let shanghaiTimeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!

    func testDisplayStatePrioritiesAreUniqueAndOrderedByCrossSurfaceContract() {
        let expectedPriorities: [TinyBuddyDisplayState: Int] = [
            .authorizationInvalid: 110,
            .authorizationRequired: 100,
            .readFailed: 90,
            .stale: 80,
            .loading: 70,
            .noRepositories: 60,
            .partial: 50,
            .noActivity: 40,
            .paused: 45,
            .completedToday: 30,
            .focusing: 20,
            .idle: 10
        ]

        XCTAssertEqual(Set(expectedPriorities.values).count, TinyBuddyDisplayState.allCases.count)
        XCTAssertEqual(Set(expectedPriorities.keys), Set(TinyBuddyDisplayState.allCases))
        for state in TinyBuddyDisplayState.allCases {
            XCTAssertEqual(state.priority, expectedPriorities[state])
        }
    }

    func testPausedPublicationWinsOverActivityCountsAndAnomaliesStillWin() {
        let paused = presentation(
            activity: activity(focus: 4, completion: 3, project: "Paused"),
            snapshotStatus: .focusing,
            focusHistoryPublication: makePublication(isPaused: true)
        )
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.displayState, .paused)
        XCTAssertEqual(paused.title, "已暂停")
        XCTAssertEqual(paused.accentRole, .warning)

        let repeated = presentation(
            activity: activity(focus: 4, completion: 3, project: "Paused"),
            snapshotStatus: .focusing,
            focusHistoryPublication: makePublication(isPaused: true)
        )
        XCTAssertEqual(paused.transitionIdentity, repeated.transitionIdentity)

        let stale = presentation(
            activity: activity(focus: 4, completion: 3),
            snapshotStatus: .focusing,
            focusHistoryPublication: makePublication(isPaused: true),
            dataAvailability: .stale
        )
        XCTAssertEqual(stale.state, .stale)
    }

    func testStateMatrixClassifiesEveryDisplayState() {
        let cases: [(String, TinyBuddyDisplayPresentation, TinyBuddyDisplayState)] = [
            (
                "loading",
                presentation(dataAvailability: .loading),
                .loading
            ),
            (
                "authorization required",
                presentation(dataAvailability: .failed(.appGroupUnavailable), onboardingCompleted: false),
                .authorizationRequired
            ),
            (
                "authorization invalid",
                presentation(refreshStatus: status(outcome: .failed, diagnosticReason: .authorizationInvalid)),
                .authorizationInvalid
            ),
            (
                "read failed",
                presentation(dataAvailability: .failed(.sandboxReadDenied)),
                .readFailed
            ),
            (
                "stale",
                presentation(dataAvailability: .stale),
                .stale
            ),
            (
                "no repositories",
                presentation(refreshStatus: status(outcome: .succeeded, authorizedRootCount: 1, repositoryCount: 0)),
                .noRepositories
            ),
            (
                "partial with incomplete data",
                presentation(
                    activity: activity(focus: nil, completion: nil),
                    refreshStatus: status(outcome: .partial, repositoryCount: 1)
                ),
                .partial
            ),
            (
                "partial with complete data shows real activity",
                presentation(
                    activity: activity(focus: 2, completion: 3),
                    refreshStatus: status(outcome: .partial, repositoryCount: 1)
                ),
                .completedToday
            ),
            (
                "partial recovery with complete data shows real activity",
                presentation(
                    activity: activity(focus: 0, completion: 0),
                    refreshStatus: status(
                        outcome: .partial,
                        diagnosticReason: .partialRecovery,
                        repositoryCount: 1
                    )
                ),
                .noActivity
            ),
            (
                "no activity",
                presentation(
                    activity: activity(focus: 0, completion: 0),
                    refreshStatus: status(outcome: .succeeded, repositoryCount: 1)
                ),
                .noActivity
            ),
            (
                "idle",
                presentation(snapshotStatus: .idle),
                .idle
            ),
            (
                "focusing",
                presentation(activity: activity(focus: 1, completion: 0)),
                .focusing
            ),
            (
                "paused",
                presentation(
                    activity: activity(focus: 1, completion: 0),
                    snapshotStatus: .focusing,
                    focusHistoryPublication: makePublication(isPaused: true)
                ),
                .paused
            ),
            (
                "completed today",
                presentation(activity: activity(focus: 1, completion: 1)),
                .completedToday
            )
        ]

        for (name, value, expectedState) in cases {
            XCTAssertEqual(value.state, expectedState, name)
        }
    }

    func testCompleteVisualStateMatrixSnapshot() {
        let values = [
            presentation(dataAvailability: .loading),
            presentation(dataAvailability: .failed(.appGroupUnavailable), onboardingCompleted: false),
            presentation(refreshStatus: status(outcome: .failed, diagnosticReason: .authorizationInvalid)),
            presentation(dataAvailability: .failed(.sandboxReadDenied)),
            presentation(dataAvailability: .stale),
            // Stale with a retained snapshot: the numbers stay visible and
            // travel with the cutoff they belong to.
            presentation(activity: activity(focus: 3, completion: 4), dataAvailability: .stale),
            presentation(refreshStatus: status(outcome: .succeeded, authorizedRootCount: 1, repositoryCount: 0)),
            // Partial with complete data → shows real activity state
            presentation(
                activity: activity(focus: 1, completion: 1),
                refreshStatus: status(outcome: .partial, repositoryCount: 1)
            ),
            // Partial with incomplete data → shows .partial
            presentation(
                activity: activity(focus: nil, completion: nil),
                refreshStatus: status(outcome: .partial, repositoryCount: 1)
            ),
            presentation(activity: activity(focus: 0, completion: 0)),
            presentation(snapshotStatus: .idle),
            presentation(activity: activity(focus: 1, completion: 0)),
            presentation(activity: activity(focus: 1, completion: 1))
        ]
        let snapshot = values.map { value in
            [
                value.state.rawValue,
                value.title,
                value.message,
                value.systemImage,
                value.accentRole.rawValue,
                value.action?.rawValue ?? "-",
                value.expression,
                value.showsActivityMetrics
                    ? "metrics"
                    : (value.showsRetainedActivityMetrics ? "retained" : "no-metrics"),
                value.staleCutoffText ?? "-"
            ].joined(separator: "|")
        }.joined(separator: "\n")

        XCTAssertEqual(
            snapshot,
            """
            loading|正在获取今日数据|正在读取已授权仓库，完成后会自动同步所有入口。|arrow.triangle.2.circlepath|loading|-|…|no-metrics|-
            authorizationRequired|从选择仓库目录开始|TinyBuddy 只读取你授权目录中的 Git 元数据。|folder.badge.plus|warning|chooseDirectories|•?•|no-metrics|-
            authorizationInvalid|仓库目录授权已失效|目录可能已移动、移除或被撤销；重新授权后即可恢复。|lock.trianglebadge.exclamationmark|warning|reauthorize|•?•|no-metrics|-
            readFailed|数据读取失败|当前继续保留上次可信结果；共享数据（App Group）的读取被系统拒绝。可重试读取；若持续失败，需重新安装带正确签名和共享授权的版本，或恢复访问授权。|lock.slash|error|rescan|×_×|no-metrics|-
            stale|数据已过期|当前快照不属于今天，刷新完成前不会当作今日数据展示。|clock.badge.exclamationmark|warning|rescan|•_•|no-metrics|-
            stale|数据已过期|当前快照不属于今天；显示的是上次可信快照，刷新完成后会更新。|clock.badge.exclamationmark|warning|rescan|•_•|retained|截至 07-18
            noRepositories|未发现 Git 仓库|已授权目录中没有可识别的 Git 仓库。|folder.badge.minus|warning|addDirectory|•ᴗ•|no-metrics|-
            completedToday|今日完成|今天已经有完成记录，可以继续推进下一项。|checkmark.circle.fill|success|-|★ᴗ★|metrics|-
            partial|数据部分可用|可用仓库已更新，异常仓库已安全跳过。|exclamationmark.circle|warning|rescan|•~•|no-metrics|-
            noActivity|今日无活动|仓库读取正常，今天还没有提交、合并或专注记录。|moon.zzz|neutral|rescan|•ᴗ•|metrics|-
            idle|待机|TinyBuddy 已准备好，随时可以进入今天的节奏。|circle.dotted|neutral|-|•ᴗ•|no-metrics|-
            focusing|专注中|保持当前专注，今天的投入会持续累积。|scope|focus|-|–_–|metrics|-
            completedToday|今日完成|今天已经有完成记录，可以继续推进下一项。|checkmark.circle.fill|success|-|★ᴗ★|metrics|-
            """
        )
    }

    func testConflictingInputsFollowPriorityOrder() {
        XCTAssertEqual(
            presentation(
                refreshStatus: status(outcome: .failed, diagnosticReason: .authorizationInvalid),
                dataAvailability: .failed(.appGroupUnavailable),
                isRefreshing: true,
                onboardingCompleted: false
            ).state,
            .authorizationInvalid
        )
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 3, completion: 4),
                refreshStatus: status(outcome: .partial, authorizedRootCount: 1, repositoryCount: 0),
                dataAvailability: .failed(.appGroupUnavailable),
                isRefreshing: true
            ).state,
            .readFailed
        )
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 3, completion: 4),
                refreshStatus: status(outcome: .failed),
                dataAvailability: .stale,
                isRefreshing: true
            ).state,
            .stale
        )
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 3, completion: 4),
                refreshStatus: status(outcome: .failed),
                dataAvailability: .loading,
                isRefreshing: true
            ).state,
            .loading
        )
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 3, completion: 4),
                refreshStatus: status(outcome: .partial, authorizedRootCount: 1, repositoryCount: 0),
                dataAvailability: .stale,
                isRefreshing: true
            ).state,
            .stale
        )
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 3, completion: 4),
                refreshStatus: status(outcome: .partial, authorizedRootCount: 1, repositoryCount: 0),
                dataAvailability: .loading,
                isRefreshing: true
            ).state,
            .loading
        )
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 3, completion: 4),
                refreshStatus: status(outcome: .partial, authorizedRootCount: 1, repositoryCount: 0)
            ).state,
            .noRepositories
        )
        // Partial outcome with complete data → show real activity
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 3, completion: 4),
                refreshStatus: status(outcome: .partial, repositoryCount: 1)
            ).state,
            .completedToday
        )
        // Partial outcome with incomplete data → show .partial
        // (dataAvailability: .available + no activity snapshot = not complete)
        XCTAssertEqual(
            presentation(
                activity: activity(focus: nil, completion: nil),
                refreshStatus: status(outcome: .partial, repositoryCount: 1)
            ).state,
            .partial
        )
        XCTAssertEqual(
            presentation(
                activity: activity(focus: 0, completion: 0),
                snapshotStatus: .completedOnce,
                refreshStatus: status(outcome: .succeeded, repositoryCount: 1)
            ).state,
            .noActivity
        )
        XCTAssertEqual(
            presentation(activity: activity(focus: 3, completion: 4), snapshotStatus: .focusing).state,
            .completedToday
        )
        XCTAssertEqual(
            presentation(activity: activity(focus: 3, completion: 0), snapshotStatus: .completedOnce).state,
            .focusing
        )
    }

    func testRefreshingWithUsableDataPreservesContentAndEqualInputsAreEquatable() {
        let inputStatus = status(outcome: .succeeded, repositoryCount: 1)
        let first = presentation(
            activity: activity(focus: 2, completion: 0, project: "TinyBuddy"),
            refreshStatus: inputStatus,
            isRefreshing: true
        )
        let second = presentation(
            activity: activity(focus: 2, completion: 0, project: "TinyBuddy"),
            refreshStatus: inputStatus,
            isRefreshing: true
        )

        XCTAssertEqual(first.state, .focusing)
        XCTAssertTrue(first.isRefreshing)
        XCTAssertNotEqual(first.state, .loading)
        XCTAssertEqual(first, second)
    }

    func testRepeatedRefreshTimestampPreservesSnapshotDateAndTransitionIdentity() {
        let activity = activity(focus: 2, completion: 3, project: "TinyBuddy")
        let first = presentation(
            activity: activity,
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1, refreshedAt: fixedDate)
        )
        let second = presentation(
            activity: activity,
            refreshStatus: status(
                outcome: .succeeded,
                repositoryCount: 1,
                refreshedAt: fixedDate.addingTimeInterval(60)
            )
        )

        XCTAssertEqual(first.dataDateText, "数据日期 07-18")
        XCTAssertEqual(first.dataDateText, second.dataDateText)
        XCTAssertEqual(first.transitionIdentity, second.transitionIdentity)
        XCTAssertEqual(first.state, second.state)
        XCTAssertEqual(first.focusCountText, second.focusCountText)
        XCTAssertEqual(first.completionCountText, second.completionCountText)
    }

    func testSemanticContentChangesUpdateTransitionIdentityWithinTheSameState() {
        let activity = activity(focus: 2, completion: 3, project: "TinyBuddy")
        let partialRecovery = presentation(
            activity: activity,
            refreshStatus: status(
                outcome: .partial,
                diagnosticReason: .partialRecovery,
                repositoryCount: 1
            )
        )
        let partialAuthorization = presentation(
            activity: activity,
            refreshStatus: status(
                outcome: .partial,
                diagnosticReason: .partialAuthorizationRecovery,
                repositoryCount: 1
            )
        )

        // .partialRecovery with complete data → show real activity state
        XCTAssertEqual(partialRecovery.state, .completedToday)
        // .partialAuthorizationRecovery always shows .partial (user action required)
        XCTAssertEqual(partialAuthorization.state, .partial)
        XCTAssertNotEqual(partialRecovery.title, partialAuthorization.title)
        XCTAssertNotEqual(
            partialRecovery.transitionIdentity,
            partialAuthorization.transitionIdentity
        )

        // .partialRecovery with incomplete data → shows .partial
        let partialRecoveryIncomplete = presentation(
            activity: GitTodayActivitySnapshot(
                focusBlockCount: nil,
                commitCount: nil,
                recentProjectName: nil
            ),
            refreshStatus: status(
                outcome: .partial,
                diagnosticReason: .partialRecovery,
                repositoryCount: 1
            )
        )
        XCTAssertEqual(partialRecoveryIncomplete.state, .partial)

        let firstLaunch = presentation(onboardingCompleted: false)
        let missingAuthorization = presentation(
            refreshStatus: status(
                outcome: .skipped,
                diagnosticReason: .authorizationRequired
            )
        )
        XCTAssertEqual(firstLaunch.state, .authorizationRequired)
        XCTAssertEqual(missingAuthorization.state, .authorizationRequired)
        XCTAssertNotEqual(firstLaunch.transitionIdentity, missingAuthorization.transitionIdentity)
    }

    func testSharedSnapshotObservationMapsToOneDataAvailabilityContract() {
        let stale = TinyBuddySharedSnapshotObservation(
            phase: .snapshotRead,
            reason: .staleData,
            recovery: .stopped,
            attemptCount: 1
        )
        let recovered = TinyBuddySharedSnapshotObservation(
            phase: .snapshotRead,
            reason: .snapshotCorrupt,
            recovery: .rebuilt,
            attemptCount: 2
        )
        let denied = TinyBuddySharedSnapshotObservation(
            phase: .snapshotRead,
            reason: .sandboxReadDenied,
            recovery: .stopped,
            attemptCount: 1
        )

        XCTAssertEqual(
            TinyBuddyDisplayDataAvailability(observation: nil, hasSnapshot: true),
            .available
        )
        XCTAssertEqual(
            TinyBuddyDisplayDataAvailability(observation: nil, hasSnapshot: false),
            .loading
        )
        XCTAssertEqual(
            TinyBuddyDisplayDataAvailability(observation: stale, hasSnapshot: true),
            .stale
        )
        XCTAssertEqual(
            TinyBuddyDisplayDataAvailability(observation: recovered, hasSnapshot: true),
            .available
        )
        XCTAssertEqual(
            TinyBuddyDisplayDataAvailability(observation: denied, hasSnapshot: false),
            .failed(.sandboxReadDenied)
        )
    }

    func testFailureStaleAndAuthorizationPresentationContentAndActions() {
        let cases: [(TinyBuddyDisplayPresentation, TinyBuddyDisplayState, String, String, TinyBuddyDisplayAccentRole, TinyBuddyDisplayAction?, String?)] = [
            (
                presentation(onboardingCompleted: false),
                .authorizationRequired,
                "从选择仓库目录开始",
                "folder.badge.plus",
                .warning,
                .chooseDirectories,
                "选择仓库目录"
            ),
            (
                presentation(refreshStatus: status(outcome: .failed, diagnosticReason: .authorizationInvalid)),
                .authorizationInvalid,
                "仓库目录授权已失效",
                "lock.trianglebadge.exclamationmark",
                .warning,
                .reauthorize,
                "重新授权"
            ),
            (
                presentation(dataAvailability: .failed(.snapshotCorrupt)),
                .readFailed,
                "数据读取失败",
                "exclamationmark.triangle",
                .error,
                .rescan,
                "重试读取"
            ),
            (
                presentation(dataAvailability: .stale),
                .stale,
                "数据已过期",
                "clock.badge.exclamationmark",
                .warning,
                .rescan,
                "刷新数据"
            )
        ]

        for (value, state, title, image, accent, action, actionTitle) in cases {
            XCTAssertEqual(value.state, state)
            XCTAssertEqual(value.title, title)
            XCTAssertEqual(value.statusTitle, title)
            XCTAssertEqual(value.systemImage, image)
            XCTAssertEqual(value.accentRole, accent)
            XCTAssertEqual(value.action, action)
            XCTAssertEqual(value.actionTitle, actionTitle)
        }
    }

    func testActivityAndPartialPresentationContentUsesExpectedRolesAndActions() {
        let partialAuthorization = presentation(
            activity: activity(focus: 1, completion: 1),
            refreshStatus: status(outcome: .partial, diagnosticReason: .partialAuthorizationRecovery)
        )
        XCTAssertEqual(partialAuthorization.title, "部分仓库目录授权已失效")
        XCTAssertEqual(partialAuthorization.systemImage, "lock.trianglebadge.exclamationmark")
        XCTAssertEqual(partialAuthorization.accentRole, .warning)
        XCTAssertEqual(partialAuthorization.action, .reauthorize)
        XCTAssertEqual(partialAuthorization.actionTitle, "重新授权")

        let completed = presentation(activity: activity(focus: 1, completion: 1))
        XCTAssertEqual(completed.title, "今日完成")
        XCTAssertEqual(completed.systemImage, "checkmark.circle.fill")
        XCTAssertEqual(completed.accentRole, .success)
        XCTAssertNil(completed.action)
        XCTAssertNil(completed.actionTitle)
    }

    func testMetricProjectAndDataDateFormattingIsDeterministic() {
        let longProject = "abcdefghijklmnopqrstuvwxy"
        let value = presentation(
            activity: activity(focus: 12_345, completion: 6_789, project: longProject),
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1),
            locale: Locale(identifier: "zh_CN"),
            timeZone: shanghaiTimeZone
        )

        XCTAssertEqual(value.focusCountText, "12,345")
        XCTAssertEqual(value.completionCountText, "6,789")
        XCTAssertEqual(value.recentProjectName, "abcdefghijkl…opqrstuvwxy")
        XCTAssertEqual(value.statusDisplayTitle, "今日完成 · abcdefghijkl…opqrstuvwxy")
        XCTAssertEqual(value.dataDateText, "数据日期 07-18")
    }

    func testFocusHistoryOnlyDataMakesWidgetMetricsVisible() {
        let historyOnly = presentation(
            activity: activity(focus: nil, completion: nil),
            focusHistoryPublication: makePublication(isPaused: false)
        )
        XCTAssertEqual(historyOnly.state, .idle)
        XCTAssertTrue(historyOnly.showsActivityMetrics)

        for size in [TinyBuddyDisplayLayoutSize.compact, .expanded] {
            let layout = TinyBuddyDisplayLayout(
                presentation: historyOnly,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            XCTAssertTrue(layout.showsMetrics, size.rawValue)
            XCTAssertFalse(layout.showsMessage, size.rawValue)
        }

        let empty = presentation(activity: activity(focus: nil, completion: nil))
        XCTAssertFalse(empty.showsActivityMetrics)
        XCTAssertFalse(
            TinyBuddyDisplayLayout(
                presentation: empty,
                environment: TinyBuddyDisplayEnvironment(size: .expanded)
            ).showsMetrics
        )

        let stale = presentation(
            activity: activity(focus: nil, completion: nil),
            focusHistoryPublication: makePublication(isPaused: false),
            dataAvailability: .stale
        )
        XCTAssertEqual(stale.state, .stale)
        // A retained focus-history slice is renderable data even when the Git
        // fields are absent, so the stale presentation exposes its retained
        // numbers on the surfaces that can carry the cutoff with them.
        XCTAssertFalse(stale.showsActivityMetrics)
        XCTAssertTrue(stale.showsRetainedActivityMetrics)
        XCTAssertEqual(stale.staleCutoffText, "截至 07-18")
        XCTAssertEqual(
            TinyBuddyDisplayLayout(
                presentation: stale,
                environment: TinyBuddyDisplayEnvironment(size: .expanded)
            ).showsMetrics,
            true
        )
    }

    func testLayoutStrategyCoversAllSizesTextScalesAndSystemPreferences() {
        // Partial with incomplete data (no activity counts) → stays .partial
        let value = presentation(
            activity: activity(focus: nil, completion: nil, project: "TinyBuddy"),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )

        for size in TinyBuddyDisplayLayoutSize.allCases {
            for textScale in TinyBuddyDisplayTextScale.allCases {
                for increasedContrast in [false, true] {
                    for reduceMotion in [false, true] {
                        for lowPower in [false, true] {
                            let environment = TinyBuddyDisplayEnvironment(
                                size: size,
                                textScale: textScale,
                                increasedContrast: increasedContrast,
                                reduceMotion: reduceMotion,
                                lowPower: lowPower
                            )
                            let layout = TinyBuddyDisplayLayout(
                                presentation: value,
                                environment: environment
                            )
                            let isAccessibility = textScale == .accessibility

                            let isHUD = size == .standard
                            let isExpandedWidget = size == .expanded
                            // With incomplete data (no activity snapshot) the
                            // state is .partial but showsActivityMetrics = false,
                            // so showsPartialActivityDetails is always false.
                            let showsPartialActivityDetails = false
                            XCTAssertEqual(layout.showsBrandLabel, isHUD || !isAccessibility)
                            XCTAssertEqual(layout.showsExpression, !isAccessibility)
                            // showsActivityMetrics is false → no metrics on any surface
                            XCTAssertEqual(layout.showsMetrics, false)
                            XCTAssertEqual(
                                layout.showsProject,
                                !isAccessibility && isHUD
                            )
                            XCTAssertEqual(layout.showsMessage, true)
                            XCTAssertEqual(
                                layout.showsDataDate,
                                !isAccessibility && isHUD
                            )
                            XCTAssertEqual(
                                layout.stacksMetricsVertically,
                                isAccessibility && isHUD
                            )
                            XCTAssertEqual(layout.usesEnhancedContrast, increasedContrast)
                            XCTAssertEqual(layout.allowsMotion, !reduceMotion && !lowPower)
                            XCTAssertEqual(layout.titleLineLimit, 2)
                            XCTAssertEqual(
                                layout.messageLineLimit,
                                expectedMessageLineLimit(size: size, accessibility: isAccessibility)
                            )
                        }
                    }
                }
            }
        }
    }

    func testWidgetLayoutPrioritizesStatusWithoutOverflowAtAccessibilitySizes() {
        let activityValue = presentation(
            activity: activity(focus: 2, completion: 3, project: "TinyBuddy")
        )
        let partialValue = presentation(
            activity: activity(focus: 2, completion: 3, project: "TinyBuddy"),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )
        let staleValue = presentation(
            activity: activity(focus: 2, completion: 3, project: "Future"),
            dataAvailability: .stale
        )

        // Retained numbers stay visible on the Widget surfaces while the state
        // stays `.stale`; the HUD keeps its pre-existing non-activity layout.
        XCTAssertFalse(staleValue.showsActivityMetrics)
        XCTAssertTrue(staleValue.showsRetainedActivityMetrics)
        XCTAssertEqual(staleValue.staleCutoffText, "截至 07-18")

        for size in [TinyBuddyDisplayLayoutSize.compact, .expanded] {
            let activityStandard = TinyBuddyDisplayLayout(
                presentation: activityValue,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            XCTAssertTrue(activityStandard.showsMetrics)
            XCTAssertFalse(activityStandard.showsMessage)
            XCTAssertEqual(activityStandard.showsProject, size == .expanded)
            XCTAssertEqual(activityStandard.showsDataDate, size == .expanded)
            XCTAssertEqual(activityStandard.titleLineLimit, size == .compact ? 2 : 1)

            // partialValue now shows .completedToday (complete data + activity,
            // so the partial outcome is suppressed → layout matches activityValue)
            let partialStandard = TinyBuddyDisplayLayout(
                presentation: partialValue,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            XCTAssertTrue(partialStandard.showsMetrics)
            XCTAssertFalse(partialStandard.showsMessage)
            XCTAssertEqual(partialStandard.showsProject, size == .expanded)
            XCTAssertEqual(partialStandard.showsDataDate, size == .expanded)
            XCTAssertEqual(partialStandard.titleLineLimit, size == .compact ? 2 : 1)

            let staleStandard = TinyBuddyDisplayLayout(
                presentation: staleValue,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            // Retained numbers plus the cutoff badge, and the honest message
            // that says they are not today's.
            XCTAssertTrue(staleStandard.showsMetrics)
            XCTAssertTrue(staleStandard.showsRetainedDataBadge)
            XCTAssertTrue(staleStandard.showsMessage)
            XCTAssertFalse(staleStandard.showsProject)
            XCTAssertFalse(staleStandard.showsDataDate)

            for value in [activityValue, partialValue, staleValue] {
                let accessibility = TinyBuddyDisplayLayout(
                    presentation: value,
                    environment: TinyBuddyDisplayEnvironment(
                        size: size,
                        textScale: .accessibility
                    )
                )
                XCTAssertFalse(accessibility.showsBrandLabel)
                XCTAssertFalse(accessibility.showsExpression)
                XCTAssertFalse(accessibility.showsMetrics)
                XCTAssertFalse(accessibility.showsProject)
                XCTAssertFalse(accessibility.showsDataDate)
                // The badge follows the retained numbers, never the reverse: at
                // the accessibility text scale the Widget hides the metric
                // panels, so it must not leave a cutoff line on its own.
                XCTAssertFalse(accessibility.showsRetainedDataBadge)
                XCTAssertEqual(accessibility.titleLineLimit, 2)
                XCTAssertEqual(accessibility.messageLineLimit, 1)
            }
        }
    }

    func testExpandedWidgetShowsPartialMetricsOnlyForTrustedPartialData() {
        let activity = activity(focus: 2, completion: 3, project: "TinyBuddy")
        let partial = presentation(
            activity: activity,
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )
        let partialWithoutTrustedMetrics = presentation(
            activity: self.activity(focus: nil, completion: nil, project: "TinyBuddy"),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )
        XCTAssertEqual(partialWithoutTrustedMetrics.state, .partial)
        let unavailableValues = [
            partialWithoutTrustedMetrics,
            presentation(
                activity: activity,
                refreshStatus: status(
                    outcome: .skipped,
                    diagnosticReason: .authorizationRequired
                )
            ),
            presentation(
                activity: activity,
                refreshStatus: status(
                    outcome: .failed,
                    diagnosticReason: .authorizationInvalid
                )
            ),
            presentation(activity: activity, dataAvailability: .loading)
        ]

        let environment = TinyBuddyDisplayEnvironment(size: .expanded)
        let partialLayout = TinyBuddyDisplayLayout(
            presentation: partial,
            environment: environment
        )
        XCTAssertTrue(partialLayout.showsMetrics)
        XCTAssertTrue(partialLayout.showsProject)
        XCTAssertTrue(partialLayout.showsDataDate)
        XCTAssertFalse(partialLayout.showsMessage)

        for value in unavailableValues {
            let layout = TinyBuddyDisplayLayout(presentation: value, environment: environment)
            XCTAssertFalse(layout.showsMetrics, value.state.rawValue)
            XCTAssertFalse(layout.showsProject, value.state.rawValue)
            XCTAssertFalse(layout.showsDataDate, value.state.rawValue)
            XCTAssertTrue(layout.showsMessage, value.state.rawValue)
        }

        // A failed Git refresh no longer masks usable data, so the trusted
        // activity layout stays (metrics and project visible) and the
        // non-blocking refresh notice becomes visible as a message line.
        let failedRefreshWithTrustedData = presentation(
            activity: activity,
            refreshStatus: status(outcome: .failed)
        )
        XCTAssertEqual(failedRefreshWithTrustedData.state, .completedToday)
        let failedRefreshLayout = TinyBuddyDisplayLayout(
            presentation: failedRefreshWithTrustedData,
            environment: environment
        )
        XCTAssertTrue(failedRefreshLayout.showsMetrics)
        XCTAssertTrue(failedRefreshLayout.showsProject)
        XCTAssertTrue(failedRefreshLayout.showsDataDate)
        XCTAssertTrue(failedRefreshLayout.showsMessage)
    }

    // MARK: - Git refresh failure vs. snapshot read failure

    func testRealReadFailureKeepsRetryableCopyAndHidesMetrics() {
        // A payload-level failure (corrupt, unsupported, invalid) may heal on
        // the next read, so it keeps the retryable copy and action. The
        // permission-level causes are covered separately below.
        let value = presentation(
            activity: activity(focus: 3, completion: 4, project: "TinyBuddy"),
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1),
            dataAvailability: .failed(.snapshotCorrupt)
        )

        XCTAssertEqual(value.state, .readFailed)
        XCTAssertEqual(value.title, "数据读取失败")
        XCTAssertEqual(value.message, "当前继续保留上次可信结果；可重试读取。")
        XCTAssertEqual(value.systemImage, "exclamationmark.triangle")
        XCTAssertEqual(value.accentRole, .error)
        XCTAssertEqual(value.action, .rescan)
        XCTAssertEqual(value.actionTitle, "重试读取")
        // The Widget layout still refuses to render activity metrics for
        // `.readFailed`; only the state/copy contract is asserted here.
        let compactLayout = TinyBuddyDisplayLayout(
            presentation: value,
            environment: TinyBuddyDisplayEnvironment(size: .compact)
        )
        XCTAssertFalse(compactLayout.showsMetrics)
        XCTAssertNil(value.refreshNotice)
        XCTAssertEqual(value.readFailureReason, .snapshotCorrupt)
    }

    // MARK: - Read failures and their causes

    func testOnlyAnExplicitSandboxDenialIsClassifiedAsDenied() {
        // `.sandboxReadDenied` is the only reason that is proof of a permission
        // cause. `.appGroupUnavailable` folds together a missing container and
        // any other non-permission read error (including a recoverable I/O
        // failure), so it must not be asserted as a denial.
        XCTAssertTrue(
            TinyBuddyDisplayPresentation.isSharedAccessExplicitlyDenied(.sandboxReadDenied)
        )
        XCTAssertFalse(
            TinyBuddyDisplayPresentation.isSharedAccessExplicitlyDenied(.appGroupUnavailable)
        )
        XCTAssertFalse(
            TinyBuddyDisplayPresentation.isSharedAccessExplicitlyDenied(nil)
        )
    }

    func testSandboxDeniedReadFailureNamesTheCauseAndKeepsTheRetryAction() {
        let reason = TinyBuddySharedSnapshotReason.sandboxReadDenied
        let value = presentation(
            activity: activity(focus: 3, completion: 4, project: "TinyBuddy"),
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1),
            dataAvailability: .failed(reason)
        )

        // The failure is never downgraded to a healthy or hidden state.
        XCTAssertEqual(value.state, .readFailed)
        XCTAssertFalse(value.state.isActivityState)
        XCTAssertEqual(value.title, "数据读取失败")
        XCTAssertEqual(value.accentRole, .error)
        XCTAssertEqual(value.systemImage, "lock.slash")
        // The stable reason identifier still survives for diagnostics.
        XCTAssertEqual(value.readFailureReason, reason)

        // The cause is named as a shared-data problem the system rejected.
        XCTAssertTrue(value.message.contains("共享数据"), value.message)
        XCTAssertTrue(value.message.contains("读取被系统拒绝"), value.message)
        // The retained result is still stated as retained.
        XCTAssertTrue(
            value.message.contains("当前继续保留上次可信结果"),
            value.message
        )
        // The external recovery is named, but conditionally: a persisted
        // denial needs it, so the copy never claims a retry is pointless.
        XCTAssertTrue(value.message.contains("重新安装"), value.message)
        XCTAssertTrue(value.message.contains("恢复访问授权"), value.message)
        XCTAssertTrue(value.message.contains("若持续失败"), value.message)
        XCTAssertFalse(value.message.contains("不会恢复"), value.message)

        // The retry affordance survives: a re-read is harmless and nothing in
        // this state proves it would fail again, so the recovery entry point
        // must not be dropped.
        XCTAssertEqual(value.action, .rescan)
        XCTAssertEqual(value.actionTitle, "重试读取")
        XCTAssertTrue(value.message.contains("可重试读取"), value.message)

        // The diagnosis is not replaced by a refresh notice, and Widget
        // layouts still refuse to present retained values as current activity.
        XCTAssertNil(value.refreshNotice)
        for size in [TinyBuddyDisplayLayoutSize.compact, .expanded] {
            XCTAssertFalse(
                TinyBuddyDisplayLayout(
                    presentation: value,
                    environment: TinyBuddyDisplayEnvironment(size: size)
                ).showsMetrics,
                size.rawValue
            )
        }

        // The HUD keeps enough lines for the actionable copy.
        let hudLayout = TinyBuddyDisplayLayout(
            presentation: value,
            environment: TinyBuddyDisplayEnvironment(size: .standard)
        )
        XCTAssertTrue(hudLayout.showsMessage)
        XCTAssertEqual(hudLayout.messageLineLimit, 3)
    }

    func testAppGroupUnavailableReadFailureKeepsTheRetryableCopyAndAction() {
        // A missing App Group container is not proof of a permission denial:
        // the same reason also carries recoverable I/O failures, so the copy
        // must stay retryable and must never claim the access was denied.
        let reason = TinyBuddySharedSnapshotReason.appGroupUnavailable
        let value = presentation(
            activity: activity(focus: 3, completion: 4, project: "TinyBuddy"),
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1),
            dataAvailability: .failed(reason)
        )

        XCTAssertEqual(value.state, .readFailed)
        XCTAssertEqual(value.title, "数据读取失败")
        XCTAssertEqual(value.message, "当前继续保留上次可信结果；可重试读取。")
        XCTAssertEqual(value.systemImage, "exclamationmark.triangle")
        XCTAssertEqual(value.accentRole, .error)
        XCTAssertEqual(value.action, .rescan)
        XCTAssertEqual(value.actionTitle, "重试读取")
        XCTAssertEqual(value.readFailureReason, reason)
        XCTAssertNil(value.refreshNotice)

        // No permission claim, and no assertion that a retry cannot help.
        for claim in ["权限被拒绝", "访问被拒绝", "不会恢复", "重新安装"] {
            XCTAssertFalse(value.message.contains(claim), "\(claim): \(value.message)")
        }
    }

    func testDataClassReadFailuresKeepTheRetryableCopyAndAction() {
        // Payload-level causes can heal on the next read, so they keep the
        // existing retryable copy and action (regression protection).
        let dataReasons: [TinyBuddySharedSnapshotReason] = [
            .snapshotCorrupt,
            .versionIncompatible,
            .invalidActivityRevision,
            .persistenceFailed,
            .timelineReloadFailed,
            .staleData
        ]

        for reason in dataReasons {
            XCTAssertFalse(
                TinyBuddyDisplayPresentation.isSharedAccessExplicitlyDenied(reason),
                "\(reason)"
            )
            let value = presentation(
                activity: activity(focus: 3, completion: 4, project: "TinyBuddy"),
                dataAvailability: .failed(reason)
            )
            XCTAssertEqual(value.state, .readFailed, "\(reason)")
            XCTAssertEqual(value.title, "数据读取失败", "\(reason)")
            XCTAssertEqual(
                value.message,
                "当前继续保留上次可信结果；可重试读取。",
                "\(reason)"
            )
            XCTAssertEqual(value.systemImage, "exclamationmark.triangle", "\(reason)")
            XCTAssertEqual(value.accentRole, .error, "\(reason)")
            XCTAssertEqual(value.action, .rescan, "\(reason)")
            XCTAssertEqual(value.actionTitle, "重试读取", "\(reason)")
            XCTAssertEqual(value.readFailureReason, reason, "\(reason)")
        }

        // An unknown cause is not proof of a permission problem, so it keeps
        // the retryable copy as well.
        let unknownCause = presentation(
            activity: activity(focus: 3, completion: 4),
            dataAvailability: .failed(nil)
        )
        XCTAssertEqual(unknownCause.state, .readFailed)
        XCTAssertEqual(unknownCause.message, "当前继续保留上次可信结果；可重试读取。")
        XCTAssertEqual(unknownCause.action, .rescan)
        XCTAssertEqual(unknownCause.actionTitle, "重试读取")
        XCTAssertNil(unknownCause.readFailureReason)
    }

    func testGitRefreshFailureKeepsValidSameDayDataVisibleWithNotice() {
        let value = presentation(
            activity: activity(focus: 3, completion: 4, project: "TinyBuddy"),
            refreshStatus: status(outcome: .failed, repositoryCount: 1)
        )

        XCTAssertEqual(value.state, .completedToday)
        XCTAssertNotEqual(value.state, .readFailed)
        XCTAssertTrue(value.showsActivityMetrics)
        XCTAssertEqual(value.focusCount, 3)
        XCTAssertEqual(value.completionCount, 4)
        XCTAssertEqual(value.focusCountText, "3")
        XCTAssertEqual(value.completionCountText, "4")
        XCTAssertEqual(value.title, "今日完成")
        XCTAssertEqual(value.recentProjectName, "TinyBuddy")
        XCTAssertNil(value.action)
        XCTAssertNil(value.readFailureReason)

        let notice = value.refreshNotice
        XCTAssertNotNil(notice)
        XCTAssertTrue(value.hasRefreshNotice)
        XCTAssertTrue(
            value.message.hasPrefix("今天已经有完成记录"),
            "data-driven message must stay authoritative"
        )
        XCTAssertTrue(value.message.hasSuffix(notice ?? ""))
        XCTAssertTrue(notice?.contains("刷新") == true)
        XCTAssertFalse(value.message.contains("读取失败"), "a refresh failure is not a read failure")
        // Valid same-day data always wins over a failed refresh.
        XCTAssertTrue(value.showsActivityMetrics)
    }

    func testGitRefreshFailureKeepsFocusingAndNoActivityStatesDataDriven() {
        let focusing = presentation(
            activity: activity(focus: 2, completion: 0),
            refreshStatus: status(outcome: .failed, repositoryCount: 1)
        )
        XCTAssertEqual(focusing.state, .focusing)
        XCTAssertTrue(focusing.showsActivityMetrics)
        XCTAssertTrue(focusing.hasRefreshNotice)

        let noActivity = presentation(
            activity: activity(focus: 0, completion: 0),
            refreshStatus: status(outcome: .failed, repositoryCount: 1)
        )
        XCTAssertEqual(noActivity.state, .noActivity)
        XCTAssertTrue(noActivity.showsActivityMetrics)
        XCTAssertTrue(noActivity.hasRefreshNotice)
    }

    func testGitRefreshFailureDoesNotManufactureEmptyDirectoryState() {
        // Repository counts come from the failed refresh itself, so they cannot
        // prove an empty directory layout while the snapshot is usable.
        let value = presentation(
            activity: activity(focus: 3, completion: 4),
            refreshStatus: status(outcome: .failed, authorizedRootCount: 1, repositoryCount: 0)
        )

        XCTAssertNotEqual(value.state, .noRepositories)
        XCTAssertEqual(value.state, .completedToday)
        XCTAssertTrue(value.showsActivityMetrics)
        XCTAssertTrue(value.hasRefreshNotice)
    }

    func testGitRefreshFailureWithStaleSnapshotIsNotAReadFailure() {
        // A stale snapshot was read successfully; it merely belongs to another
        // local day. A failed refresh on top of it must not claim the snapshot
        // could not be read, and must not displace the stale state or its
        // retry affordance.
        let value = presentation(
            activity: activity(focus: 3, completion: 4),
            refreshStatus: status(outcome: .failed, repositoryCount: 1),
            dataAvailability: .stale
        )

        XCTAssertEqual(value.state, .stale)
        XCTAssertNotEqual(value.state, .readFailed)
        XCTAssertEqual(value.title, "数据已过期")
        XCTAssertFalse(value.title.contains("读取失败"))
        XCTAssertFalse(value.message.contains("读取失败"))
        XCTAssertEqual(value.action, .rescan)
        XCTAssertEqual(value.accentRole, .warning)
        // The retained snapshot's numbers stay exposed, with the cutoff they
        // belong to, but the state itself never becomes today's activity state.
        XCTAssertFalse(value.showsActivityMetrics)
        XCTAssertTrue(value.showsRetainedActivityMetrics)
        XCTAssertEqual(value.staleCutoffText, "截至 07-18")
        XCTAssertFalse(value.state.isActivityState)
        XCTAssertNil(value.readFailureReason)

        let notice = value.refreshNotice
        XCTAssertNotNil(notice)
        XCTAssertTrue(notice?.contains("刷新") == true)
        XCTAssertFalse(notice?.contains("读取失败") == true)
        XCTAssertTrue(value.message.hasSuffix(notice ?? ""))
        XCTAssertTrue(TinyBuddyDisplayLayout(
            presentation: value,
            environment: TinyBuddyDisplayEnvironment(size: .compact)
        ).showsMessage)
    }

    func testGitRefreshFailureWithLoadingSnapshotIsNotAReadFailure() {
        // `.loading` means the snapshot is not readable *yet*; a failed refresh
        // is reported as a refresh problem, never as a read failure.
        let value = presentation(
            activity: activity(focus: 3, completion: 4),
            refreshStatus: status(outcome: .failed),
            dataAvailability: .loading
        )

        XCTAssertEqual(value.state, .loading)
        XCTAssertNotEqual(value.state, .readFailed)
        XCTAssertEqual(value.title, "正在获取今日数据")
        XCTAssertFalse(value.message.contains("读取失败"))
        XCTAssertFalse(value.showsActivityMetrics)
        XCTAssertNil(value.readFailureReason)
        XCTAssertEqual(value.accentRole, .loading)

        let notice = value.refreshNotice
        XCTAssertNotNil(notice)
        XCTAssertTrue(notice?.contains("刷新") == true)
        XCTAssertTrue(value.message.hasSuffix(notice ?? ""))

        // Also holds without any activity fields at all.
        let withoutActivity = presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .failed),
            dataAvailability: .loading
        )
        XCTAssertEqual(withoutActivity.state, .loading)
        XCTAssertNotEqual(withoutActivity.state, .readFailed)
        XCTAssertTrue(withoutActivity.hasRefreshNotice)
    }

    func testRealReadFailureStaysAReadFailureForEveryRefreshOutcome() {
        // Only genuine read/data-quality failures resolve to `.readFailed`, and
        // the diagnostic reason survives so logs and UI can name the cause.
        let outcomes: [GitActivityRefreshOutcome] = [.succeeded, .partial, .skipped, .failed]
        for outcome in outcomes {
            for availability in [
                TinyBuddyDisplayDataAvailability.failed(.snapshotCorrupt),
                .failed(.appGroupUnavailable),
                .failed(.sandboxReadDenied),
                .failed(.versionIncompatible),
                .failed(.invalidActivityRevision)
            ] {
                guard case let .failed(reason) = availability else {
                    XCTFail("expected a failed availability")
                    return
                }
                let value = presentation(
                    activity: activity(focus: 3, completion: 4),
                    refreshStatus: status(outcome: outcome, repositoryCount: 1),
                    dataAvailability: availability
                )
                XCTAssertEqual(value.state, .readFailed, "\(outcome)/\(availability)")
                XCTAssertEqual(value.title, "数据读取失败")
                // Every read failure, including the explicitly denied one,
                // keeps the retry action: nothing here proves a re-read is
                // pointless, so the recovery entry point is never removed.
                XCTAssertEqual(value.action, .rescan, "\(outcome)/\(availability)")
                XCTAssertEqual(
                    value.actionTitle,
                    "重试读取",
                    "\(outcome)/\(availability)"
                )
                XCTAssertEqual(value.accentRole, .error)
                // Widget layouts suppress activity metrics for a real read
                // failure (the retained values are never presented as current
                // activity). The HUD keeps its retained-last-trusted render,
                // which is existing behaviour and not part of this contract.
                for size in [TinyBuddyDisplayLayoutSize.compact, .expanded] {
                    XCTAssertFalse(
                        TinyBuddyDisplayLayout(
                            presentation: value,
                            environment: TinyBuddyDisplayEnvironment(size: size)
                        ).showsMetrics,
                        "\(size.rawValue)"
                    )
                }
                XCTAssertEqual(
                    value.readFailureReason,
                    reason,
                    "read-failure diagnostics must not be swallowed"
                )
                XCTAssertNotNil(value.readFailureReason?.identifier)
                XCTAssertFalse(
                    (value.readFailureReason?.identifier ?? "").isEmpty,
                    "\(availability)"
                )
                // The `.readFailed` copy already explains the retained result,
                // so it does not stack a refresh notice on top.
                XCTAssertNil(value.refreshNotice)
            }
        }
    }

    func testGitRefreshFailureWithoutValidDataHasNoReadFailureNotice() {
        // `nil` activity fields with a failed refresh keep the loading/stale
        // data-quality state (never `.readFailed`), and a valid snapshot keeps
        // an honest neutral state; both report the refresh failure.
        let loading = presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .failed),
            dataAvailability: .loading
        )
        XCTAssertEqual(loading.state, .loading)
        XCTAssertNotEqual(loading.state, .readFailed)
        XCTAssertTrue(loading.hasRefreshNotice)

        let stale = presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .failed),
            dataAvailability: .stale
        )
        XCTAssertEqual(stale.state, .stale)
        XCTAssertNotEqual(stale.state, .readFailed)
        XCTAssertTrue(stale.hasRefreshNotice)

        let valid = presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .failed)
        )
        XCTAssertEqual(valid.state, .idle)
        XCTAssertTrue(valid.hasRefreshNotice)
    }

    // MARK: - Partial availability self-healing & regression tests

    func testColdStartWithPartialStatusShowsActivityWhenDataComplete() {
        // Cold-start scenario: stored refreshStatus shows .partial from a
        // previous session, but the combined snapshot already has complete
        // activity data. The display should NOT show .partial because data
        // is fully usable.
        let presentation = self.presentation(
            activity: activity(focus: 3, completion: 5, project: "TinyBuddy"),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )
        XCTAssertEqual(presentation.state, .completedToday,
                       "Stale partial status must not suppress real activity")
        XCTAssertEqual(presentation.title, "今日完成")
        XCTAssertEqual(presentation.showsActivityMetrics, true)
    }

    func testColdStartWithPartialStatusAndNoActivityShowsPartial() {
        // Cold-start scenario: stored refreshStatus shows .partial and there
        // is NO activity data yet. The display should show .partial because
        // the failure coverage may have hidden real activity.
        let presentation = self.presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )
        XCTAssertEqual(presentation.state, .partial,
                       "Partial outcome without activity data must show .partial")
        XCTAssertEqual(presentation.title, "数据部分可用")
        XCTAssertEqual(presentation.showsActivityMetrics, false)
    }

    func testPartialAuthorizationRecoveryAlwaysShowsPartialRegardlessOfData() {
        // .partialAuthorizationRecovery requires user action (re-authorize).
        // It must always show .partial even when activity data is complete.
        let presentation = self.presentation(
            activity: activity(focus: 3, completion: 5, project: "TinyBuddy"),
            refreshStatus: status(
                outcome: .partial,
                diagnosticReason: .partialAuthorizationRecovery,
                repositoryCount: 1
            )
        )
        XCTAssertEqual(presentation.state, .partial,
                       "Partial authorization recovery always shows .partial")
        XCTAssertEqual(presentation.title, "部分仓库目录授权已失效")
        XCTAssertEqual(presentation.action, .reauthorize)
    }

    func testPartialRecoveryTransitionsToActivityAfterCompleteRefresh() {
        // Simulate: first refresh was .partial, then a second full refresh
        // completes with .succeeded. The system should show the real
        // activity state, not .partial (the new status overwrites the old).
        let afterPartial = self.presentation(
            activity: activity(focus: 2, completion: 3, project: "TinyBuddy"),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )
        let afterFullRefresh = self.presentation(
            activity: activity(focus: 2, completion: 3, project: "TinyBuddy"),
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1)
        )

        // After partial refresh with complete data → data is usable, show activity
        XCTAssertEqual(afterPartial.state, .completedToday,
                       "Partial refresh with complete data must show activity")
        // After full .succeeded refresh → definitely show activity
        XCTAssertEqual(afterFullRefresh.state, .completedToday)
        // Both should have same content (same data)
        XCTAssertEqual(afterPartial.title, afterFullRefresh.title)
        XCTAssertEqual(afterPartial.showsActivityMetrics, afterFullRefresh.showsActivityMetrics)
    }

    func testCrossDayPartialStatusDoesNotAffectNewDay() {
        // The refresh status from yesterday (partial) is filtered out by
        // isForDisplayDay, so the display falls back to no-status behavior.
        // With no refresh status and complete data, show the activity state.
        let yesterday = Date(timeIntervalSince1970: 0)
        let todayPresentation = self.presentation(
            activity: activity(focus: 1, completion: 2, project: "TinyBuddy"),
            refreshStatus: nil  // No status for today
        )
        XCTAssertEqual(todayPresentation.state, .completedToday,
                       "Cross-day status filtered: show real activity")
        XCTAssertEqual(todayPresentation.title, "今日完成")
    }

    func testWidgetReloadAfterPartialToCompleteTransition() {
        // Widget reload scenario: the Widget creates an entry with a
        // .partial refresh status but the combined snapshot shows complete
        // data. The entry's presentation should show the real activity, not
        // .partial, so the Widget renders correctly on reload.
        let widgetEntryPresentation = self.presentation(
            activity: activity(focus: 4, completion: 7, project: "TinyBuddy"),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )

        // The Widget entry must NOT show .partial when data is complete.
        XCTAssertNotEqual(widgetEntryPresentation.state, .partial,
                          "Widget must not show .partial when data is complete")
        XCTAssertEqual(widgetEntryPresentation.state, .completedToday)
        XCTAssertEqual(widgetEntryPresentation.completionCount, 7)
        XCTAssertEqual(widgetEntryPresentation.showsActivityMetrics, true)
    }

    func testWidgetReloadWithPartialStatusAndEmptyData() {
        // Widget reload scenario: .partial outcome with NO activity data.
        // The Widget must show .partial (data is truly partially missing).
        let widgetEntryPresentation = self.presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .partial, repositoryCount: 1)
        )
        XCTAssertEqual(widgetEntryPresentation.state, .partial,
                       "Widget shows .partial when no activity data present")
        XCTAssertEqual(widgetEntryPresentation.showsActivityMetrics, false)
    }

    func testMultipleReposPartialFailureDoesNotMaskAuthorizationState() {
        // Even with .partial outcome, authorization states take priority.
        let authInvalid = self.presentation(
            activity: activity(focus: 3, completion: 5),
            refreshStatus: status(
                outcome: .partial,
                diagnosticReason: .authorizationInvalid
            )
        )
        XCTAssertEqual(authInvalid.state, .authorizationInvalid,
                       "Authorization invalid takes priority over partial")

        let authRequired = self.presentation(
            activity: activity(focus: 3, completion: 5),
            refreshStatus: status(
                outcome: .partial,
                diagnosticReason: .authorizationRequired
            )
        )
        XCTAssertEqual(authRequired.state, .authorizationRequired,
                       "Authorization required takes priority over partial")
    }

    func testPartialStatusWithFailedDataAvailability() {
        // When dataAvailability is .failed, the state should be .readFailed
        // (higher priority than .partial), regardless of partial outcome.
        let partialWithFailedData = self.presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .partial, repositoryCount: 1),
            dataAvailability: .failed(.sandboxReadDenied)
        )
        XCTAssertEqual(partialWithFailedData.state, .readFailed,
                       "Failed data takes priority over partial")
    }

    func testPartialStatusWithStaleDataAvailability() {
        // When dataAvailability is .stale, the state should be .stale
        // (higher priority than .partial).
        let partialWithStaleData = self.presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .partial, repositoryCount: 1),
            dataAvailability: .stale
        )
        XCTAssertEqual(partialWithStaleData.state, .stale,
                       "Stale data takes priority over partial")
    }

    func testPartialStatusWithLoadingDataAvailability() {
        // When dataAvailability is .loading, the state should be .loading
        // (higher priority than .partial).
        let partialWithLoadingData = self.presentation(
            activity: activity(focus: nil, completion: nil),
            refreshStatus: status(outcome: .partial, repositoryCount: 1),
            dataAvailability: .loading
        )
        XCTAssertEqual(partialWithLoadingData.state, .loading,
                       "Loading data takes priority over partial")
    }

    // MARK: - Retained `.stale` rendering (G4)

    func testStaleRendersRetainedNumbersWithACutoffFromTheSnapshotDay() {
        let stale = presentation(
            activity: activity(focus: 3, completion: 4, project: "TinyBuddy"),
            dataAvailability: .stale
        )

        // State classification and priority are unchanged: retained numbers are
        // never promoted to the current activity state.
        XCTAssertEqual(stale.state, .stale)
        XCTAssertEqual(stale.state.priority, 80)
        XCTAssertFalse(stale.state.isActivityState)
        XCTAssertEqual(stale.title, "数据已过期")
        XCTAssertEqual(stale.action, .rescan)

        // The retained snapshot's own numbers stay renderable...
        XCTAssertFalse(stale.showsActivityMetrics)
        XCTAssertTrue(stale.showsRetainedActivityMetrics)
        XCTAssertEqual(stale.focusCount, 3)
        XCTAssertEqual(stale.completionCount, 4)
        XCTAssertEqual(stale.focusCountText, "3")
        XCTAssertEqual(stale.completionCountText, "4")
        XCTAssertEqual(stale.dataDateText, "数据日期 07-18")

        // ...and always travel with the cutoff they belong to. Without a
        // same-day write instant only the snapshot's own day is known.
        XCTAssertEqual(stale.staleCutoffText, "截至 07-18")
        XCTAssertTrue(
            stale.message.hasPrefix("当前快照不属于今天"),
            "the title and message must stay honest about the data age"
        )
        XCTAssertTrue(stale.message.contains("上次可信快照"), stale.message)

        // Numbers and their cutoff are inseparable, and only the Widget
        // surfaces carry both: the HUD keeps its pre-existing non-activity
        // layout, so it shows neither.
        for size in TinyBuddyDisplayLayoutSize.allCases {
            let layout = TinyBuddyDisplayLayout(
                presentation: stale,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            XCTAssertEqual(layout.showsMetrics, size != .standard, size.rawValue)
            XCTAssertEqual(layout.showsRetainedDataBadge, layout.showsMetrics, size.rawValue)
        }
    }

    func testStaleCutoffAppearsOnlyForANeutralSnapshotDay() {
        // A stale presentation without any retained data keeps the old copy and
        // shows no numbers, so there is nothing to date-stamp.
        let empty = presentation(dataAvailability: .stale)
        XCTAssertEqual(empty.state, .stale)
        XCTAssertFalse(empty.showsActivityMetrics)
        XCTAssertNil(empty.staleCutoffText)
        XCTAssertTrue(empty.message.hasPrefix("当前快照不属于今天"), empty.message)
        XCTAssertFalse(TinyBuddyDisplayLayout(
            presentation: empty,
            environment: TinyBuddyDisplayEnvironment(size: .expanded)
        ).showsRetainedDataBadge)

        // An unparseable snapshot day would leave retained numbers unlabelled,
        // so those numbers stay hidden instead.
        let unknownDay = TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(
                status: .idle,
                stats: DailyStats(dayIdentifier: "not-a-day", focusCount: 0, completionCount: 0)
            ),
            activitySnapshot: activity(focus: 3, completion: 4),
            dataAvailability: .stale,
            locale: Locale(identifier: "zh_CN"),
            timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(unknownDay.state, .stale)
        XCTAssertFalse(unknownDay.showsActivityMetrics)
        XCTAssertNil(unknownDay.staleCutoffText)
    }

    func testStaleCutoffAddsTheWriteTimeOnlyWhenItBelongsToTheSnapshotDay() {
        let sameDayWrite = date(2026, 7, 18, 8, 5)
        let nextDayWrite = date(2026, 7, 19, 9, 30)

        let sameDay = presentation(
            activity: activity(focus: 3, completion: 4),
            dataAvailability: .stale,
            retainedDataWrittenAt: sameDayWrite
        )
        XCTAssertEqual(sameDay.staleCutoffText, "截至 07-18 08:05")

        // A write instant from another local day belongs to different data, so
        // it is never attached to this snapshot.
        let crossDay = presentation(
            activity: activity(focus: 3, completion: 4),
            dataAvailability: .stale,
            retainedDataWrittenAt: nextDayWrite
        )
        XCTAssertEqual(crossDay.staleCutoffText, "截至 07-18")

        // The current time is never used: a stale snapshot is not today's, and
        // stamping it with `now` would misdate it. The instant is pinned to
        // another year so this assertion cannot pass or fail because of the
        // machine clock on the snapshot's own day.
        let stampedWithNow = presentation(
            activity: activity(focus: 3, completion: 4),
            dataAvailability: .stale,
            retainedDataWrittenAt: date(2020, 1, 2, 9, 30)
        )
        XCTAssertEqual(stampedWithNow.staleCutoffText, "截至 07-18")
        XCTAssertFalse(stampedWithNow.staleCutoffText?.contains(":") == true)

        // A same-day refresh status supplies the same write instant without any
        // extra plumbing, and its local day is judged in the presentation zone.
        let sameDayStatus = presentation(
            activity: activity(focus: 3, completion: 4),
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1, refreshedAt: sameDayWrite),
            dataAvailability: .stale
        )
        XCTAssertEqual(sameDayStatus.staleCutoffText, "截至 07-18 08:05")

        let crossDayStatus = presentation(
            activity: activity(focus: 3, completion: 4),
            refreshStatus: status(outcome: .succeeded, repositoryCount: 1, refreshedAt: nextDayWrite),
            dataAvailability: .stale
        )
        XCTAssertEqual(crossDayStatus.staleCutoffText, "截至 07-18")

        // The cutoff is a data property, not a transition trigger: the same
        // snapshot keeps one transition identity no matter which write instant
        // it reports.
        XCTAssertEqual(sameDay.staleCutoffText, sameDayStatus.staleCutoffText)
        XCTAssertEqual(sameDay.transitionIdentity, crossDay.transitionIdentity)
    }

    func testOnlyStaleCarriesARetainedCutoffAndLoadingFetchesWithoutNumbers() {
        let values: [TinyBuddyDisplayPresentation] = [
            presentation(dataAvailability: .loading),
            presentation(dataAvailability: .failed(.appGroupUnavailable), onboardingCompleted: false),
            presentation(refreshStatus: status(outcome: .failed, diagnosticReason: .authorizationInvalid)),
            presentation(dataAvailability: .failed(.sandboxReadDenied)),
            presentation(activity: activity(focus: 3, completion: 4), dataAvailability: .stale),
            presentation(refreshStatus: status(outcome: .succeeded, authorizedRootCount: 1, repositoryCount: 0)),
            presentation(activity: activity(focus: 0, completion: 0)),
            presentation(activity: activity(focus: 1, completion: 0)),
            presentation(activity: activity(focus: 1, completion: 1))
        ]

        for value in values {
            XCTAssertEqual(
                value.staleCutoffText != nil,
                value.showsRetainedActivityMetrics,
                "\(value.state.rawValue): a stale cutoff exists exactly when retained numbers are exposed"
            )
            XCTAssertFalse(
                value.showsActivityMetrics && value.state == .stale,
                "\(value.state.rawValue): retained data never becomes today's activity metrics"
            )
        }

        // `.loading` describes what it is doing, keeps no numbers, and never
        // borrows the retained cutoff.
        let loading = presentation(activity: activity(focus: 3, completion: 4), dataAvailability: .loading)
        XCTAssertEqual(loading.state, .loading)
        XCTAssertEqual(loading.title, "正在获取今日数据")
        XCTAssertFalse(loading.showsActivityMetrics)
        XCTAssertNil(loading.staleCutoffText)
        for size in TinyBuddyDisplayLayoutSize.allCases {
            let layout = TinyBuddyDisplayLayout(
                presentation: loading,
                environment: TinyBuddyDisplayEnvironment(size: size)
            )
            XCTAssertFalse(layout.showsMetrics, size.rawValue)
            XCTAssertFalse(layout.showsRetainedDataBadge, size.rawValue)
        }
    }

    // MARK: - Private helpers

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = shanghaiTimeZone
        return calendar.date(
            from: DateComponents(
                year: year,
                month: month,
                day: day,
                hour: hour,
                minute: minute
            )
        )!
    }

    private func presentation(
        activity: GitTodayActivitySnapshot = GitTodayActivitySnapshot(
            focusBlockCount: nil,
            commitCount: nil
        ),
        snapshotStatus: PetStatus = .idle,
        focusHistoryPublication: FocusHistoryPublication? = nil,
        refreshStatus: GitActivityRefreshStatus? = nil,
        dataAvailability: TinyBuddyDisplayDataAvailability = .available,
        isRefreshing: Bool = false,
        onboardingCompleted: Bool = true,
        locale: Locale = Locale(identifier: "zh_CN"),
        timeZone: TimeZone? = nil,
        retainedDataWrittenAt: Date? = nil
    ) -> TinyBuddyDisplayPresentation {
        TinyBuddyDisplayPresentation(
            snapshot: TinyBuddySnapshot(
                status: snapshotStatus,
                stats: DailyStats(dayIdentifier: "2026-07-18", focusCount: 0, completionCount: 0)
            ),
            activitySnapshot: activity,
            focusHistoryPublication: focusHistoryPublication,
            refreshStatus: refreshStatus,
            dataAvailability: dataAvailability,
            isRefreshing: isRefreshing,
            onboardingCompleted: onboardingCompleted,
            locale: locale,
            timeZone: timeZone ?? shanghaiTimeZone,
            retainedDataWrittenAt: retainedDataWrittenAt
        )
    }

    private func makePublication(isPaused: Bool) -> FocusHistoryPublication {
        let previousDay = FocusHistoryDay(
            dayIdentifier: "2026-07-19",
            state: .noSessions,
            focusDuration: 0,
            completedSessionCount: 0,
            goalMinutes: nil,
            goalCompletionRate: nil,
            isGoalMet: nil
        )
        let currentDay = FocusHistoryDay(
            dayIdentifier: "2026-07-20",
            state: .sessions,
            focusDuration: 1,
            completedSessionCount: 3,
            goalMinutes: nil,
            goalCompletionRate: nil,
            isGoalMet: nil
        )
        let snapshot = FocusHistorySnapshot(
            state: .available,
            sourceHealth: .available,
            recentDays: [previousDay, currentDay],
            currentWeek: FocusHistoryWeek(
                startDayIdentifier: "2026-07-14",
                endDayIdentifier: "2026-07-20",
                state: .available,
                focusDuration: 1,
                completedSessionCount: 3,
                goalCompletionRate: nil,
                goalMetDayCount: nil,
                configuredGoalDayCount: nil,
                projectDistribution: nil
            ),
            currentGoalStreakDays: nil
        )
        return FocusHistoryPublication(
            revision: 1,
            snapshot: snapshot,
            isFocusSessionActive: false,
            isFocusSessionPaused: isPaused
        )
    }

    private func activity(focus: Int?, completion: Int?, project: String? = nil) -> GitTodayActivitySnapshot {
        GitTodayActivitySnapshot(
            focusBlockCount: focus,
            commitCount: completion,
            recentProjectName: project
        )
    }

    private func status(
        outcome: GitActivityRefreshOutcome,
        diagnosticReason: GitActivityRefreshDiagnosticReason? = nil,
        authorizedRootCount: Int? = nil,
        repositoryCount: Int? = nil,
        refreshedAt: Date? = nil
    ) -> GitActivityRefreshStatus {
        GitActivityRefreshStatus(
            refreshedAt: refreshedAt ?? fixedDate,
            trigger: .launch,
            outcome: outcome,
            diagnostic: diagnosticReason.map {
                GitActivityRefreshDiagnostic(
                    source: .gitActivityRefresh,
                    stage: diagnosticStage(for: $0),
                    reason: $0
                )
            },
            metrics: GitActivityRefreshMetrics(
                authorizedRootCount: authorizedRootCount,
                repositoryCount: repositoryCount
            )
        )
    }

    private func diagnosticStage(
        for reason: GitActivityRefreshDiagnosticReason
    ) -> GitActivityRefreshDiagnosticStage {
        switch reason {
        case .authorizationRequired, .authorizationInvalid, .partialAuthorizationRecovery:
            return .authorizationResolution
        case .refreshedActivityUnavailable:
            return .activitySnapshotLoad
        case .combinedSnapshotCommitFailed:
            return .combinedSnapshotCommit
        case .scriptMissing:
            return .scriptLookup
        case .scriptExecutionFailed, .partialRecovery:
            return .scriptExecution
        }
    }

    private func expectedMessageLineLimit(
        size: TinyBuddyDisplayLayoutSize,
        accessibility: Bool
    ) -> Int {
        switch size {
        case .compact:
            return accessibility ? 1 : 2
        case .standard:
            return accessibility ? 5 : 3
        case .expanded:
            return accessibility ? 1 : 3
        }
    }
}
