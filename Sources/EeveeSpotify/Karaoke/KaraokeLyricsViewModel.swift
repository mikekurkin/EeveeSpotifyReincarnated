import SwiftUI

/// Keeps the open custom lyrics view in step with the playing track. When a song ends and the
/// next one starts, it swaps in that song's lyrics (fetching them if Spotify hasn't), and gives up
/// — closing the view, or saying so where the view has more to show — only if none turn up.
@available(iOS 15.0, *)
final class KaraokeLyricsViewModel: ObservableObject {
    @Published private(set) var trackId: String?
    @Published private(set) var lyrics: KaraokeLyricsDto?
    @Published private(set) var layouts: [KaraokeLineLayout] = []
    /// The song has none, after they were asked for.
    @Published private(set) var hasNone = false

    /// Any source's lyrics will do, not only the chosen one's (KaraokeLyricsSearch).
    private let asksEverywhere: Bool
    /// nil for a view that stays open without lyrics.
    private let onNoLyrics: (() -> Void)?
    private var observer: NSObjectProtocol?
    private var retryWork: DispatchWorkItem?
    private var attempts = 0

    private let maxAttempts = 4
    private let retryInterval: TimeInterval = 2.0

    init(trackId: String?, lyrics: KaraokeLyricsDto?, asksEverywhere: Bool, onNoLyrics: (() -> Void)?) {
        self.trackId = trackId
        self.asksEverywhere = asksEverywhere
        self.onNoLyrics = onNoLyrics
        apply(lyrics)
        observer = NotificationCenter.default.addObserver(
            forName: .eeveeKaraokeLyricsChanged, object: nil, queue: .main
        ) { [weak self] _ in self?.sync() }
        if lyrics == nil { DispatchQueue.main.async { [weak self] in self?.sync() } }
    }

    deinit {
        retryWork?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func apply(_ lyrics: KaraokeLyricsDto?) {
        self.lyrics = lyrics
        let songIsRTL = lyrics?.isRTL ?? false
        layouts = lyrics?.lines.map { line in
            let direction = line.strongDirection
            return KaraokeLineLayout(words: line.words, isRTL: direction.map { $0 == .rightToLeft } ?? songIsRTL)
        } ?? []
    }

    private func sync() {
        guard let playing = KaraokePlaybackTracker.shared.heardTrackId() else {
            // A podcast or an ad: the song's lyrics are over.
            if onNoLyrics == nil {
                retryWork?.cancel()
                retryWork = nil
                trackId = nil
                apply(nil)
                hasNone = true
            }
            return
        }

        let stored = bestLyrics(playing)
        if playing != trackId {
            retryWork?.cancel()
            retryWork = nil
            attempts = 0
            hasNone = false
            trackId = playing
            apply(stored)
        } else if let stored, lyrics == nil || (stored.isWordSynced && lyrics?.isWordSynced == false) {
            // Shown ones make way only for better ones: words that light up one by one.
            apply(stored)
        }

        if lyrics == nil {
            if asksChosen || asksEverywhere { fetchMissingLyrics() } else { hasNone = true }
        } else {
            hasNone = false
            retryWork?.cancel()
            retryWork = nil
        }
    }

    private var asksChosen: Bool {
        (asksEverywhere || UserDefaults.karaokeOptions.enabled) && UserDefaults.lyricsSource.supportsCustomLyricsView
    }

    private func bestLyrics(_ trackId: String) -> KaraokeLyricsDto? {
        let chosen = asksChosen ? KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) : nil
        guard asksEverywhere, chosen?.isWordSynced != true else { return chosen }
        let other = KaraokeLyricsSearch.shared.lyrics(forTrackId: trackId)
        return other?.isWordSynced == true ? other : chosen ?? other
    }

    private func fetchMissingLyrics() {
        guard retryWork == nil, let trackId else { return }
        let chosenIsOver = !asksChosen || attempts >= maxAttempts
        guard !chosenIsOver || (asksEverywhere && !KaraokeLyricsSearch.shared.isOver(trackId)) else {
            hasNone = true
            guard let onNoLyrics else { return }
            writeDebugLog("[Karaoke] no lyrics for \(trackId) after \(attempts) attempts, closing custom lyrics view")
            onNoLyrics()
            return
        }
        attempts += 1
        if !chosenIsOver {
            writeDebugLog("[Karaoke] track changed to \(trackId) with the custom lyrics view open, fetching lyrics (attempt \(attempts))")
            prefetchLyricsIfNeeded(trackId: trackId)
        }
        if asksEverywhere {
            let song = KaraokePlaybackTracker.shared.info(ofURI: "spotify:track:\(trackId)")
            KaraokeLyricsSearch.shared.start(.init(trackId: trackId, title: song?.title ?? "", artist: song?.artist ?? "", duration: song?.duration ?? 0))
        }

        let work = DispatchWorkItem { [weak self] in
            self?.retryWork = nil
            self?.sync()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryInterval, execute: work)
    }
}
