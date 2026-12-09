import Foundation

/// Pure decision for whether a freshly launched primary instance presents
/// the main (HUD) window immediately.
///
/// A user launch (LaunchServices: Dock click, Finder, `open`) presents.
/// A launchd agent launch (login `RunAtLoad`, restart after an unsuccessful
/// exit such as the midnight rollover crash) stays hidden so background
/// refreshes never steal focus; the user can still open the window from
/// the Dock while the app keeps running. An ambiguous launch source also
/// stays hidden rather than guessing.
///
/// One exception: a user launch that hands supervision to the resident
/// agent exits and is immediately relaunched by launchd as the agent's
/// child. That successor is recognised by the fresh `lastHandoverAt`
/// stamp the predecessor recorded on the way out, and it presents so the
/// window the user just asked for survives the handover instead of
/// flashing and vanishing. Login and crash restarts carry no fresh stamp.
public enum TinyBuddyLaunchPresentationPolicy {
    /// How long after a handover the agent successor still counts as the
    /// user launch that asked for the window. The successor starts within
    /// seconds of the predecessor's exit; anything older is a login or
    /// crash restart and stays hidden.
    public static let handoverSuccessorPresentationWindow: TimeInterval = 60

    public static func shouldPresentOnLaunch(
        launchSource: TinyBuddyResidencyRecord.LaunchSource,
        previousLastHandoverAt: Date?,
        now: Date
    ) -> Bool {
        switch launchSource {
        case .user:
            return true
        case .agent:
            guard let previousLastHandoverAt else { return false }
            let elapsed = now.timeIntervalSince(previousLastHandoverAt)
            return elapsed >= 0 && elapsed <= handoverSuccessorPresentationWindow
        case .unknown:
            return false
        }
    }

    public static func shouldPresentOnLaunch(
        xpcServiceName: String?,
        previousLastHandoverAt: Date?,
        now: Date
    ) -> Bool {
        shouldPresentOnLaunch(
            launchSource: TinyBuddyResidentAgentPolicy.launchSource(
                xpcServiceName: xpcServiceName
            ),
            previousLastHandoverAt: previousLastHandoverAt,
            now: now
        )
    }
}
