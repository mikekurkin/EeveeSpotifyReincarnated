import UIKit
import SwiftUI

/// Presents the custom karaoke lyrics view as a full-screen modal, on top
/// of whatever screen is currently shown — the "overlay" approach (Option D)
/// rather than replacing Spotify's native LyricsViewControllerImplementation,
/// since that would need a live-runtime hook point we weren't able to find
/// safely (Spotify's anti-instrumentation protections crash on Frida attach
/// before enumeration/hooking can happen).
final class KaraokeOverlayPresenter {
    private(set) static var isPresented = false
    // Spotify's own wish for the screen to stay on, put back when ours closes.
    private static var idleTimerWasDisabled = false

    private static var hasLyricsView: Bool {
        UserDefaults.karaokeOptions.enabled && UserDefaults.lyricsSource.supportsCustomLyricsView
    }

    static func present() {
        guard !isPresented else { return }
        // Karaoke's screen also opens for a song without lyrics: its controls work on every song.
        let karaoke = KaraokeFeature.isOn
        guard karaoke || hasLyricsView else {
            writeDebugLog("[Karaoke] present() skipped: custom lyrics view disabled in settings or unsupported by the lyrics source")
            return
        }
        guard #available(iOS 15.0, *) else {
            writeDebugLog("[Karaoke] present() skipped: requires iOS 15+")
            return
        }
        guard let host = topVC() else {
            writeDebugLog("[Karaoke] present() called but no top view controller found")
            return
        }
        let trackId = karaoke ? KaraokePlaybackTracker.shared.heardTrackId() : KaraokePlaybackTracker.shared.currentTrackId()
        let lyrics = karaoke || hasLyricsView ? trackId.flatMap(KaraokeLyricsStore.shared.lyrics(forTrackId:)) : nil
        guard karaoke || lyrics != nil else {
            writeDebugLog("[Karaoke] present() called but no karaoke (Syllable) data available for current track")
            return
        }

        let view = KaraokeLyricsView(trackId: trackId, lyrics: lyrics, showsControls: karaoke,
                                     onDismiss: { close(ending: false, then: nil) },
                                     onMinimize: { close(ending: false, then: $0) },
                                     onEnd: { close(ending: true, then: nil) })
        let hosting = UIHostingController(rootView: view)
        hosting.overrideUserInterfaceStyle = .dark
        // Glass needs the player visible behind it; the animated backdrop is opaque.
        let glass = KaraokeGlass.isEnabled
        hosting.modalPresentationStyle = glass ? .overFullScreen : .fullScreen
        hosting.view.backgroundColor = glass ? .clear : .black

        isPresented = true
        screen = hosting
        if karaoke, #available(iOS 16.0, *) {
            KaraokeReturnButton.shared.hide()
            KaraokeSession.shared.begin()
            idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        }
        host.present(hosting, animated: true)
    }

    private static weak var screen: UIViewController?

    /// Closes the screen. Karaoke goes on behind a button that brings it back, unless it is `ending`.
    private static func close(ending: Bool, then: (() -> Void)?) {
        guard isPresented else { return }
        isPresented = false
        if #available(iOS 16.0, *), KaraokeSession.shared.isActive {
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
            if ending { KaraokeSession.shared.end() } else { KaraokeReturnButton.shared.show() }
        }
        // From the one under it, so that a sheet on top of the screen goes with it.
        (screen?.presentingViewController ?? topVC())?.dismiss(animated: true, completion: then)
    }

    /// Opens a page of Spotify's. The full-screen player covers its tabs, so a page on them needs it closed first.
    static func openSpotify(_ uri: String, title: String, closingPlayer: Bool) {
        let tab = CustomTab(title: title, uri: uri, sfSymbol: "star")
        let root = WindowHelper.shared.rootViewController
        guard closingPlayer, root.presentedViewController != nil else {
            CustomTabs.navigate(to: tab)
            return
        }
        root.dismiss(animated: true) { CustomTabs.navigate(to: tab) }
    }

    /// True if karaoke is on, or its lyrics exist for the current track — callers (e.g.
    /// whatever decides whether to show a "Karaoke" button at all) should
    /// check this rather than always presenting and risking a no-op.
    static func isAvailableForCurrentTrack() -> Bool {
        guard let trackId = KaraokePlaybackTracker.shared.currentTrackId() else { return false }
        if KaraokeFeature.isOn { return true }
        guard hasLyricsView else { return false }
        return KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) != nil
    }

    /// Walks from WindowHelper's captured-at-launch root view controller
    /// (NOT a fresh `UIApplication.shared...windows` lookup) down to
    /// whatever's actually topmost right now.
    static func topVC() -> UIViewController? {
        var top = WindowHelper.shared.rootViewController
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
}
