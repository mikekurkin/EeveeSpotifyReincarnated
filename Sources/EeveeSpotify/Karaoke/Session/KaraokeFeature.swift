import EeveeSpotifyC
import UIKit

/// Karaoke for the parts of the tweak that also run where it cannot: iOS 15 and older, or switched off in settings.
enum KaraokeFeature {
    static var isSupported: Bool {
        if #available(iOS 16.0, *) { return true }
        return false
    }

    static var isOn: Bool {
        isSupported && SpeedPitch.installed && UserDefaults.karaokeSoundOptions.enabled
    }

    /// The engine has run, so that what is heard can be behind what Spotify's player reports.
    static var engineUsed = false

    /// The URI of the song that is heard now with the seconds into it, nil when the engine has no say in it. Main thread.
    static func heard() -> (uri: String, position: Double)? {
        guard engineUsed else { return nil }
        var position = 0.0
        guard let uri = EeveeKaraokeHeardTrack(&position) else { return nil }
        return (uri, position)
    }

    static func activate() {
        guard isSupported else { return }
        EeveeKaraokeSetLog { message in eeveeLog("[EeveeSpotify][Karaoke] %@", message) }
        guard isOn else { return }
        // for Add songs and Queue; hooked before Spotify's interface is up, when the dispatcher is seen first.
        CustomTabs.hookDispatcher()
    }
}

/// Spotify's own player, for the buttons on the karaoke screen.
enum KaraokePlayer {
    static weak var player: NSObject?

    // SPTEsperantoPlayer's commands; which of a command's forms it has differs by version.
    static func setPaused(_ paused: Bool) { send([paused ? "pause:" : "resume:"]) }

    static func next() {
        send(["skipToNextTrackWithOptions:", "skipToNextTrackWithOptions:track:loggingParams:", "skipToNextTrackWithOptions:track:"])
    }

    static func previous() {
        send(["skipToPreviousTrackWithOptions:", "skipToPreviousTrackWithOptions:track:loggingParams:", "skipToPreviousTrackWithOptions:track:"])
    }

    private static func send(_ names: [String]) {
        guard let player, let selector = names.lazy.map(NSSelectorFromString).first(where: player.responds(to:)) else {
            eeveeLog("[EeveeSpotify][Karaoke] Spotify's player %@", player == nil ? "is not captured yet" : "has no \(names[0])")
            return
        }
        // every argument is an object that may be nil, and what comes back is not used.
        typealias Command = @convention(c) (NSObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> UnsafeRawPointer?
        _ = unsafeBitCast(player.method(for: selector), to: Command.self)(player, selector, nil, nil, nil)
    }
}
