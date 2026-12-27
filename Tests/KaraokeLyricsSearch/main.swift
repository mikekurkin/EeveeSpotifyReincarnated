import Foundation

func eeveeLog(_ format: String, _ args: CVarArg...) {}
func check(_ value: @autoclosure () -> Bool, _ message: String) { if !value() { fatalError(message) } }
func wait(_ limit: Double = 5, until: () -> Bool) -> Bool {
    let end = CFAbsoluteTimeGetCurrent() + limit
    while !until() { if CFAbsoluteTimeGetCurrent() > end { return false }; usleep(2000) }
    return true
}
enum Failure: Error { case some }

func lyrics(_ name: String, words: Bool = false) -> KaraokeLyricsDto {
    let line = KaraokeLineDto(syllables: [KaraokeSyllableDto(text: "a", startMs: 0, endMs: 0, isPartOfWord: false),
                                          KaraokeSyllableDto(text: "b", startMs: words ? 500 : 0, endMs: 900, isPartOfWord: false)], startMs: 0, endMs: 1000)
    return KaraokeLyricsDto(lines: [line], songWriters: [], providerCode: nil, providerName: name)
}
let lock = NSLock()
var asked = 0, changes = 0
func count(_ value: inout Int) { lock.lock(); value += 1; lock.unlock() }
func source(_ name: String, after: Double = 0, _ answer: KaraokeLyricsDto?, fails: Bool = false) -> KaraokeLyricsSearch.Source {
    .init(name: name) { _ in
        count(&asked)
        usleep(useconds_t(after * 1e6))
        if fails { throw Failure.some }
        return answer
    }
}
func search(headStart: Double = 0, limit: Double = 5, again: Double = 300, answered: Bool = false, _ sources: [KaraokeLyricsSearch.Source]) -> KaraokeLyricsSearch {
    asked = 0; changes = 0
    return KaraokeLyricsSearch(headStart: { headStart }, limit: limit, askAgainAfter: again, sources: { sources },
                               isAnswered: { _ in answered }, changed: { count(&changes) })
}
let song = KaraokeLyricsSearch.Song(trackId: "1", title: "Song", artist: "Artist", duration: 200)
func shown(_ search: KaraokeLyricsSearch) -> String? { search.lyrics(forTrackId: "1")?.providerName }

// The chosen source answered in its head start: nobody else is asked, and a later start still can ask.
var s = search(headStart: 0.02, answered: true, [source("a", lyrics("a"))])
s.start(song)
usleep(100_000)
check(asked == 0 && shown(s) == nil && !s.isOver("1"), "asked though the chosen source answered")

// The first answer is shown at once, a preferred one replaces it, and one by the word replaces both.
s = search([source("a", after: 0.15, lyrics("a")), source("b", lyrics("b")), source("c", after: 0.4, lyrics("c", words: true)), source("d", nil, fails: true)])
s.start(song); s.start(song)
check(wait { shown(s) == "b" } && !s.isOver("1"), "the first answer waits for the others")
check(wait { shown(s) == "a" }, "the order of the sources is not kept")
check(wait { shown(s) == "c" }, "lyrics by the word are not preferred")
check(wait { s.isOver("1") } && asked == 4, "asked \(asked) times")
s.start(song)
usleep(50_000)
check(asked == 4, "asked again with lyrics there")

// Spotify's own are taken before the others' by the line, and spare the search.
s = search([source("a", lyrics("a"))])
s.keepSpotify(lyrics("Spotify"), trackId: "1")
s.start(song)
usleep(50_000)
check(shown(s) == "Spotify" && asked == 0 && changes == 1, "Spotify's own lyrics are not used")
s = search([source("a", lyrics("a"))])
s.start(song)
check(wait { s.isOver("1") }, "no end")
s.keepSpotify(lyrics("Spotify"), trackId: "1")
check(shown(s) == "Spotify", "Spotify's own come second")

// None anywhere: over, and asked again only after a while.
s = search(again: 0.2, [source("a", nil), source("b", nil, fails: true)])
s.start(song)
check(wait { s.isOver("1") } && shown(s) == nil, "no end without lyrics")
s.start(song)
usleep(50_000)
check(asked == 2, "asked again at once")
usleep(200_000)
s.start(song)
check(wait { asked == 4 }, "never asked again")

// A slow one does not hold the search past its limit, and is shown when it comes.
s = search(limit: 0.1, [source("a", after: 0.4, lyrics("a"))])
s.start(song)
check(wait { s.isOver("1") } && shown(s) == nil, "no limit")
let before = changes
check(wait { shown(s) == "a" } && wait { changes > before }, "a late answer is lost")

// Only so many songs are kept.
for id in 0..<40 { s.keepSpotify(lyrics("\(id)"), trackId: "t\(id)") }
check(s.lyrics(forTrackId: "t0") == nil && s.lyrics(forTrackId: "t39") != nil, "songs pile up")
print("Karaoke lyrics: the chosen source first, then any, the best of them shown")
