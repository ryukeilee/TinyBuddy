import Foundation

/// Pure decision for whether a freshly launched primary instance presents
/// the main (HUD) window immediately.
///
/// A user launch (LaunchServices: Dock click, Finder, `open`) presents.
/// A launchd agent launch (login `RunAtLoad`, restart after an unsuccessful
/// exit such as the midnight rollover crash) stays hidden so background
/// refreshes never steal focus; the user can still open the window from
/// the Dock while the app keeps running.
///
/// An unknown launch source presents: a launchd job spawn always carries its
/// label, so an empty `XPC_SERVICE_NAME` means a directly executed binary —
/// a development, benchmark or release-verification run, never a background
/// login or night-time restart. Hiding those would only strand the harnesses
/// that wait for the window to become visible.
///
/// One exception: a user launch that hands supervision to the resident
/// agent exits and is immediately relaunched by launchd as the agent's
/// child. That successor is recognised by the fresh `lastHandoverAt`
/// stamp the predecessor recorded on the way out, and it presents so the
/// window the user just asked for survives the handover instead of
/// flashing and vanishing. Only the *first* agent launch after the stamp
/// qualifies: a crash straight after the handover must stay hidden, which
/// is why the recorded launches are checked against the stamp.
public enum TinyBuddyLaunchPresentationPolicy {
    /// How long after a handover the agent successor still counts as the
    /// user launch that asked for the window. The successor starts within
    /// seconds of the predecessor's exit; anything older is a login or
    /// crash restart and stays hidden.
    public static let handoverSuccessorPresentationWindow: TimeInterval = 60

    public static func shouldPresentOnLaunch(
        launchSource: TinyBuddyResidencyRecord.LaunchSource,
        previousLastHandoverAt: Date?,
        previousLaunchTimestamps: [Date] = [],
        now: Date
    ) -> Bool {
        switch launchSource {
        case .user, .unknown:
            return true
        case .agent:
            guard let stamp = previousLastHandoverAt else { return false }
            let elapsed = now.timeIntervalSince(stamp)
            guard elapsed >= 0, elapsed <= handoverSuccessorPresentationWindow else {
                return false
            }
            // A launch recorded at or after the stamp means an agent instance
            // already started after the handover, so this is a later restart
            // of that instance, not the user's own launch.
            return !previousLaunchTimestamps.contains { $0 >= stamp }
        }
    }

    public static func shouldPresentOnLaunch(
        xpcServiceName: String?,
        previousLastHandoverAt: Date?,
        previousLaunchTimestamps: [Date] = [],
        now: Date
    ) -> Bool {
        shouldPresentOnLaunch(
            launchSource: TinyBuddyResidentAgentPolicy.launchSource(
                xpcServiceName: xpcServiceName
            ),
            previousLastHandoverAt: previousLastHandoverAt,
            previousLaunchTimestamps: previousLaunchTimestamps,
            now: now
        )
    }
}
