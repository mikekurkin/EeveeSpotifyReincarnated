import Foundation

func check(_ value: @autoclosure () -> Bool, _ message: String) { if !value() { fatalError(message) } }

/// Each word lights up on its own where `byWord`, else all with the line.
func line(_ text: String, _ start: Int, _ end: Int, byWord: Bool) -> KaraokeLineDto {
    let words = text.split(separator: " ").map(String.init)
    return KaraokeLineDto(syllables: words.enumerated().map { number, word in
        let at = byWord ? start + (end - start) * number / words.count : start
        return KaraokeSyllableDto(text: word, startMs: at, endMs: byWord ? at + 100 : at, isPartOfWord: false)
    }, startMs: start, endMs: end)
}
func rows(byWord: Bool, _ lines: [(String, Int, Int)]) -> [KaraokeTVRow] {
    KaraokeTVRow.rows(of: KaraokeLyricsDto(lines: lines.map { line($0.0, $0.1, $0.2, byWord: byWord) }, songWriters: []))
}
func sung(_ index: Int, _ start: Int) -> KaraokeTVRow { KaraokeTVRow(startMs: start, kind: .line(index)) }
func countdown(_ start: Int, _ until: Int) -> KaraokeTVRow { KaraokeTVRow(startMs: start, kind: .countdown(untilMs: until)) }

// The beginning.
check(rows(byWord: true, [("a b", 12_000, 14_000)]) == [countdown(0, 12_000), sung(0, 12_000)], "an intro")
check(rows(byWord: true, [("a b", 2_900, 4_000)]) == [sung(0, 2_900)], "a short intro")

// Pauses where the ends are known.
check(rows(byWord: true, [("a b", 0, 2_000), ("c d", 10_000, 12_000)]) == [sung(0, 0), countdown(2_500, 10_000), sung(1, 10_000)], "a pause")
check(rows(byWord: true, [("a b", 0, 2_000), ("c d", 7_400, 9_000)]) == [sung(0, 0), sung(1, 7_400)], "a breath")
check(rows(byWord: true, [("a b", 0, 9_000), ("c d", 1_000, 2_000), ("e f", 12_000, 13_000)]) == [sung(0, 0), sung(1, 1_000), sung(2, 12_000)], "a line is still sung under the next")

// Notes in place of words.
check(rows(byWord: false, [("♪", 0, 9_000), ("a b", 9_000, 12_000), ("♪", 12_000, 30_000), ("c d", 30_000, 34_000)])
    == [countdown(0, 9_000), sung(1, 9_000), countdown(12_500, 30_000), sung(3, 30_000)], "notes are pauses")
check(rows(byWord: false, [("a b", 0, 3_000), ("♪", 3_000, 5_000), ("c d", 5_000, 9_000)]) == [sung(0, 0), sung(2, 5_000)], "notes over a breath")
check(rows(byWord: false, [("♪", 0, 4_000)]).isEmpty, "nothing is sung")
check(rows(byWord: false, [("99", 0, 4_000), ("夜", 4_000, 8_000), ("ليل", 8_000, 9_000)]).count == 3, "numbers and other scripts are words")

// A line that lasts until the next, as only the starts are known.
check(rows(byWord: false, [("a b", 0, 8_000), ("c d", 8_000, 12_000)]) == [sung(0, 0), sung(1, 8_000)], "a slow line")
check(rows(byWord: false, [("a b", 0, 40_000), ("c d", 40_000, 44_000)]) == [sung(0, 0), countdown(5_500, 40_000), sung(1, 40_000)], "a pause no line would fill")
check(rows(byWord: false, []).isEmpty, "none")
print("KaraokeTVRow passed")
