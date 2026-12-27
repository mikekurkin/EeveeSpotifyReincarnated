import UIKit

/// Keeps the iPhone from locking itself while any part of karaoke needs it, then leaves that as Spotify had it.
/// Main thread.
enum KaraokeAwake {
    enum Reason { case screen, tv }

    private static var reasons: Set<Reason> = []
    private static var wasDisabled = false

    static func hold(for reason: Reason) {
        if reasons.isEmpty { wasDisabled = UIApplication.shared.isIdleTimerDisabled }
        reasons.insert(reason)
        // also over Spotify's own change of it since.
        if !UIApplication.shared.isIdleTimerDisabled { UIApplication.shared.isIdleTimerDisabled = true }
    }

    static func release(_ reason: Reason) {
        guard reasons.remove(reason) != nil, reasons.isEmpty else { return }
        UIApplication.shared.isIdleTimerDisabled = wasDisabled
    }
}
