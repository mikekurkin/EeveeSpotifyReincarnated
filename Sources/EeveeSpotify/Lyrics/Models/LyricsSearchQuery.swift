import Foundation

struct LyricsSearchQuery: Hashable {
    var title: String
    var primaryArtist: String
    var spotifyTrackId: String

    /// Whether a found title is this song's, whatever its case, accents and punctuation.
    func isTitled(_ found: String) -> Bool {
        func plain(_ text: String) -> String {
            String(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber })
        }
        let mine = plain(title), theirs = plain(found)
        return mine.isEmpty ? title == found : mine == theirs
    }
}

