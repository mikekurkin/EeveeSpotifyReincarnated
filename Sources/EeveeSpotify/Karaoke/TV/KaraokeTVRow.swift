import Foundation

/// One of the rows the TV scrolls through: a line, or a countdown to the next one where nothing is sung for long.
struct KaraokeTVRow: Equatable {
    enum Kind: Equatable {
        /// Its place in the lyrics.
        case line(Int)
        case countdown(untilMs: Int)
    }

    var startMs: Int
    var kind: Kind

    private static let shortestIntro = 3000, shortestPause = 5000
    /// The last word is left alone for a moment.
    private static let rest = 500

    static func rows(of lyrics: KaraokeLyricsDto) -> [KaraokeTVRow] {
        // a line with nothing but "♪" stands for a pause.
        let sung = lyrics.lines.indices.filter { lyrics.lines[$0].plainText.contains { $0.isLetter || $0.isNumber } }
        let byWord = lyrics.isWordSynced
        var rows: [KaraokeTVRow] = [], end = 0
        for (number, index) in sung.enumerated() {
            let line = lyrics.lines[index], first = number == 0
            let start = first ? 0 : end + rest
            if line.startMs - start >= (first ? shortestIntro : shortestPause) {
                rows.append(KaraokeTVRow(startMs: start, kind: .countdown(untilMs: line.startMs)))
            }
            rows.append(KaraokeTVRow(startMs: line.startMs, kind: .line(index)))
            let next = number + 1 < sung.count ? lyrics.lines[sung[number + 1]].startMs : .max
            end = max(end, byWord || line.endMs < next ? line.endMs : longestEnd(of: line))
        }
        return rows
    }

    /// Where only the starts are known a line lasts until the next, over any pause. No line is sung slower than this.
    private static func longestEnd(of line: KaraokeLineDto) -> Int {
        min(line.endMs, line.startMs + 3000 + 1000 * line.words.count)
    }
}
