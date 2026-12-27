import Foundation

extension KaraokeLyricsSearch {
    static let shared = KaraokeLyricsSearch(
        headStart: { UserDefaults.lyricsSource.supportsCustomLyricsView ? 2.5 : 0 },
        limit: 20,
        sources: others,
        isAnswered: { KaraokeLyricsStore.shared.lyrics(forTrackId: $0) != nil },
        changed: { KaraokeLyricsStore.shared.notify() }
    )

    // Genius is not here: its lyrics have no timing. LRCLIB is even when it is the chosen source, which takes one of its
    // entries for a song, synced or not.
    private static func others() -> [Source] {
        let chosen = UserDefaults.lyricsSource
        var sources = [Source]()
        if chosen != .spicylyrics { sources.append(Source(name: LyricsSource.spicylyrics.description, find: spicy)) }
        sources.append(Source(name: LyricsSource.lrclib.description, find: lrclib))
        if chosen != .petit { sources.append(Source(name: LyricsSource.petit.description, find: petit)) }
        return sources
    }

    private static func query(_ song: Song) -> LyricsSearchQuery {
        LyricsSearchQuery(title: song.title, primaryArtist: song.artist, spotifyTrackId: song.trackId)
    }

    private static func spicy(_ song: Song) throws -> KaraokeLyricsDto? {
        let (lyrics, karaoke) = try LyricsDownloadHTTP.collectingKaraoke {
            try SpicyLyricsRepository.shared.getLyrics(query(song), options: UserDefaults.lyricsOptions)
        }
        return karaoke ?? .lineSynced(from: lyrics, providerName: LyricsSource.spicylyrics.description)
    }

    private static func lrclib(_ song: Song) throws -> KaraokeLyricsDto? {
        guard !song.title.isEmpty, !song.artist.isEmpty else { return nil }
        let lyrics = try LrclibLyricsRepository.shared.getSyncedLyrics(query(song), duration: song.duration)
        return .lineSynced(from: lyrics, providerName: LyricsSource.lrclib.description)
    }

    private static let petitRepository = PetitLyricsRepository()

    private static func petit(_ song: Song) throws -> KaraokeLyricsDto? {
        guard !song.title.isEmpty, !song.artist.isEmpty else { return nil }
        let lyrics = try petitRepository.getLyricsOfSameTitle(query(song))
        return .lineSynced(from: lyrics, providerName: LyricsSource.petit.description)
    }

    /// Spotify's answer to a lyrics request of its own, before a source's lyrics take its place.
    func noteSpotify(_ lyrics: Lyrics, trackId: String) {
        let data = lyrics.data
        guard lyrics.hasData, data.timeSynchronized, data.restriction != .monthlyLimitReached,
              data.lines.contains(where: { $0.offsetMs > 0 }) else { return }
        let dto = LyricsDto(lines: data.lines.map { LyricsLineDto(content: $0.content, offsetMs: Int($0.offsetMs)) }, timeSynced: true,
                            romanization: data.lines.map(\.content).canBeRomanized ? .canBeRomanized : .original)
        let provider = data.providedBy.isEmpty ? "Spotify" : "Spotify · \(data.providedBy)"
        guard let karaoke = KaraokeLyricsDto.lineSynced(from: dto, providerName: provider) else { return }
        eeveeLog("[EeveeSpotify][Karaoke][Lyrics] %@ from Spotify itself: %d lines", trackId, karaoke.lines.count)
        keepSpotify(karaoke, trackId: trackId)
    }
}
