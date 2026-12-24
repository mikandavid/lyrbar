import Foundation

/// Pure lyric-timeline operations shared by the engine and interaction layer.
/// Keeping these calculations in one place prevents display and seeking from
/// applying global/per-song offsets differently.
enum LyricsTiming {
    /// Spotify's reported position is a few tenths of a second off, differently
    /// each time, because of the network. Following it exactly makes lyrics step
    /// back and forth, so small differences are only worked off gradually.
    static func smoothedPosition(server: Int, local: Int) -> Int {
        let difference = server - local
        return abs(difference) < 700 ? local + difference / 4 : server
    }

    /// When a line appears, which is before it is sung, so there is time to read
    /// the first words. It never takes more than a part of the previous line, and
    /// an instrumental break does not cut off the words before it. After a break
    /// or an intro nothing is lost by coming earlier still.
    static func displayStart(of index: Int, in lines: [LyricLine], leadMs: Int) -> Int {
        let line = lines[index]
        guard leadMs > 0, !line.text.isEmpty else { return line.timeMs }
        guard index > 0 else { return line.timeMs - leadMs * 2 }
        let previous = lines[index - 1]
        let gap = max(0, line.timeMs - previous.timeMs)
        return previous.text.isEmpty
            ? line.timeMs - min(leadMs * 2, gap / 2)
            : line.timeMs - min(leadMs, gap * 3 / 10)
    }

    /// The line to show, `leadMs` ahead of the singing.
    static func displayLineIndex(at positionMs: Int, in lines: [LyricLine], leadMs: Int) -> Int? {
        let sung = currentLineIndex(at: positionMs, in: lines)
        let next = (sung ?? -1) + 1
        guard lines.indices.contains(next),
              positionMs >= displayStart(of: next, in: lines, leadMs: leadMs) else { return sung }
        return next
    }

    /// Stays on the line that just appeared if the clock falls back slightly.
    static func steadyLineIndex(_ index: Int?, current: Int?, at positionMs: Int,
                                in lines: [LyricLine], leadMs: Int = 0) -> Int? {
        guard let current, lines.indices.contains(current), (index ?? -1) == current - 1,
              displayStart(of: current, in: lines, leadMs: leadMs) - positionMs <= 300
        else { return index }
        return current
    }

    static func currentLineIndex(at positionMs: Int, in lines: [LyricLine]) -> Int? {
        guard let first = lines.first, positionMs >= first.timeMs else { return nil }
        var low = 0
        var high = lines.count - 1
        var answer = 0
        while low <= high {
            let middle = (low + high) / 2
            if lines[middle].timeMs <= positionMs {
                answer = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return answer
    }

    static func playbackPosition(
        forLyricAt lyricTimeMs: Int,
        effectiveOffsetMs: Int,
        durationMs: Int? = nil
    ) -> Int {
        let position = max(0, lyricTimeMs - effectiveOffsetMs)
        guard let durationMs else { return position }
        return min(max(0, durationMs), position)
    }
}
