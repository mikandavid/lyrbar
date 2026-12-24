import Foundation

/// A sung word as the speech recogniser heard it, in playback time.
struct HeardWord: Equatable {
    var text: String
    var startMs: Int
    var endMs: Int
}

/// Works out how far a song's lyrics are off from what was heard.
enum LyricsSync {
    struct Estimate: Equatable {
        /// Same meaning as the timing offsets: positive shows lyrics earlier.
        var offsetMs: Int
        var lineCount: Int
    }

    /// A single line can be off by half a second, both in the lyrics and in what
    /// the recogniser reports, so only several lines that agree count.
    static let minimumLines = 4
    static let tolerance = 500
    static let maximumOffset = 5000

    static func estimate(heard: [HeardWord], lines: [LyricLine]) -> Estimate? {
        var samples: [(line: Int, offset: Int)] = []
        let words = heard.flatMap { word in
            tokens(word.text).enumerated().map { (token: $1, word: word, isFirst: $0 == 0) }
        }
        guard let from = words.first?.word.startMs, let to = words.last?.word.endMs else { return nil }

        for (index, line) in lines.enumerated()
        where line.timeMs >= from - maximumOffset && line.timeMs <= to + maximumOffset {
            let wanted = tokens(line.text)
            guard wanted.count >= 3 else { continue }
            for start in words.indices where words[start].isFirst && words[start].token == wanted[0] {
                let offset = line.timeMs - onset(of: words[start].word)
                guard abs(offset) <= maximumOffset else { continue }
                let end = min(words.count, start + wanted.count + 2)
                let matched = commonCount(wanted, words[start..<end].map(\.token))
                guard matched >= 3, matched * 10 >= wanted.count * 6 else { continue }
                samples.append((index, offset))
            }
        }

        // Repeated lines also match their neighbours, at a wrong but regular
        // distance. The right offset is the one most different lines share.
        func lineCount(near offset: Int, within distance: Int) -> Int {
            Set(samples.filter { abs($0.offset - offset) <= distance }.map(\.line)).count
        }
        guard let best = samples.map({ ($0.offset, lineCount(near: $0.offset, within: tolerance)) })
            .max(by: { $0.1 < $1.1 }), best.1 >= minimumLines else { return nil }
        let agreeing = samples.filter { abs($0.offset - best.0) <= tolerance }.map(\.offset).sorted()
        let median = agreeing[agreeing.count / 2]
        let rival = samples.filter { abs($0.offset - median) > tolerance * 2 }
            .map { lineCount(near: $0.offset, within: tolerance) }.max() ?? 0
        guard best.1 * 2 >= Set(samples.map(\.line)).count, best.1 * 2 >= rival * 3 else { return nil }
        return Estimate(offsetMs: median, lineCount: best.1)
    }

    /// After a pause, the recogniser adds the silence to the start of a word.
    /// Its end is reliable, and a word has a usual length.
    static func onset(of word: HeardWord) -> Int {
        max(word.startMs, word.endMs - 300 - 40 * word.text.count)
    }

    /// Lowercase words without accents and punctuation. Scripts written without
    /// spaces are compared character by character.
    static func tokens(_ text: String) -> [String] {
        let plain = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                 locale: nil)
        var result: [String] = []
        var word = ""
        for character in plain {
            if let scalar = character.unicodeScalars.first, (0x3040...0x9FFF).contains(scalar.value) {
                if !word.isEmpty { result.append(word); word = "" }
                result.append(String(character))
            } else if character.isLetter || character.isNumber {
                word.append(character)
            } else if character != "'" && character != "’" {
                if !word.isEmpty { result.append(word); word = "" }
            }
        }
        if !word.isEmpty { result.append(word) }
        return result
    }

    /// Length of the longest common subsequence.
    private static func commonCount(_ a: [String], _ b: [String]) -> Int {
        var row = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var diagonal = 0
            for (j, y) in b.enumerated() {
                let above = row[j + 1]
                row[j + 1] = x == y ? diagonal + 1 : max(above, row[j])
                diagonal = above
            }
        }
        return row[b.count]
    }
}
