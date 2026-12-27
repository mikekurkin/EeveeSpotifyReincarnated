import Foundation

/// Synced lyrics for karaoke's screen from wherever some are, for a song the source chosen in settings has none for or
/// is slow with. Apart from KaraokeLyricsStore, which holds the chosen source's answers alone: the lyrics button and
/// the lyrics saved for offline go by it.
final class KaraokeLyricsSearch {
    struct Song {
        var trackId: String
        var title: String
        var artist: String
        /// 0 when it is not known.
        var duration: Double
    }

    /// In the order they are preferred in; `find` runs on a background thread and may take its time.
    struct Source {
        let name: String
        let find: (Song) throws -> KaraokeLyricsDto?
    }

    private struct Entry {
        var spotify: KaraokeLyricsDto?
        var found: [(rank: Int, lyrics: KaraokeLyricsDto)] = []
        // nil before a search and after one that was not needed.
        var left: Int?
        var search = 0
        var over = false
        var endedAt = 0.0
    }

    private let headStart: () -> Double
    private let limit: Double, askAgainAfter: Double
    private let sources: () -> [Source]
    private let isAnswered: (_ trackId: String) -> Bool
    private let changed: () -> Void

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var searches = 0
    private let capacity = 30

    /// `headStart`: what the chosen source has before the others are asked. `isAnswered`: it has answered by now.
    init(headStart: @escaping () -> Double, limit: Double, askAgainAfter: Double = 300, sources: @escaping () -> [Source],
         isAnswered: @escaping (String) -> Bool, changed: @escaping () -> Void) {
        self.headStart = headStart
        self.limit = limit
        self.askAgainAfter = askAgainAfter
        self.sources = sources
        self.isAnswered = isAnswered
        self.changed = changed
    }

    /// Spotify's own lyrics, which are the playing recording's; it loads them for the songs around it too.
    func keepSpotify(_ lyrics: KaraokeLyricsDto, trackId: String) {
        edit(trackId) { $0.spotify = lyrics }
        changed()
    }

    /// The best so far: by the word before by the line, then Spotify's own, then in the sources' order.
    func lyrics(forTrackId trackId: String) -> KaraokeLyricsDto? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[trackId] else { return nil }
        let found = entry.found.sorted { $0.rank < $1.rank }.map(\.lyrics)
        return found.first(where: \.isWordSynced) ?? entry.spotify ?? found.first
    }

    /// Everything was asked and there are none, or it took too long.
    func isOver(_ trackId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[trackId]?.over ?? false
    }

    func start(_ song: Song) {
        lock.lock()
        let entry = entries[song.trackId] ?? Entry()
        let recent = entry.over && CFAbsoluteTimeGetCurrent() - entry.endedAt < askAgainAfter
        guard entry.spotify == nil, entry.found.isEmpty, entry.left == nil || entry.over, !recent else {
            lock.unlock()
            return
        }
        searches += 1
        let search = searches
        lock.unlock()
        edit(song.trackId) {
            $0.search = search
            $0.left = 0
            $0.over = false
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + headStart()) { [self] in ask(song, search) }
    }

    private func ask(_ song: Song, _ search: Int) {
        let needed = !isAnswered(song.trackId) && lyrics(forTrackId: song.trackId) == nil
        let sources = needed ? self.sources() : []
        edit(song.trackId) {
            guard $0.search == search else { return }
            $0.left = needed ? sources.count : nil
        }
        guard needed else { return }
        guard !sources.isEmpty else { return end(song.trackId, search) }
        for (rank, source) in sources.enumerated() {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let began = CFAbsoluteTimeGetCurrent()
                var lyrics: KaraokeLyricsDto?, why = "none"
                do { lyrics = try source.find(song) } catch { why = "\(error)" }
                let took = CFAbsoluteTimeGetCurrent() - began
                let result = lyrics.map { "\($0.lines.count) lines, synced by the \($0.isWordSynced ? "word" : "line")" } ?? why
                eeveeLog("[EeveeSpotify][Karaoke][Lyrics] %@ from %@ in %.1f s: %@", song.trackId, source.name, took, result)
                var last = false
                edit(song.trackId) {
                    // one that comes after the limit is still of use.
                    if let lyrics { $0.found.append((rank, lyrics)) }
                    guard $0.search == search, let left = $0.left, !$0.over else { return }
                    $0.left = left - 1
                    last = left == 1
                }
                if last { end(song.trackId, search) } else if lyrics != nil { changed() }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { [self] in end(song.trackId, search) }
    }

    private func end(_ trackId: String, _ search: Int) {
        var ended = false
        edit(trackId) {
            guard $0.search == search, !$0.over else { return }
            $0.over = true
            $0.endedAt = CFAbsoluteTimeGetCurrent()
            ended = true
        }
        if ended { changed() }
    }

    private func edit(_ trackId: String, _ change: (inout Entry) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var entry = entries[trackId] ?? Entry()
        change(&entry)
        entries[trackId] = entry
        order.removeAll { $0 == trackId }
        order.append(trackId)
        if order.count > capacity { entries[order.removeFirst()] = nil }
    }
}
