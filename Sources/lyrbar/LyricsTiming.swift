import Foundation

/// Pure lyric-timeline operations shared by the engine and interaction layer.
/// Keeping these calculations in one place prevents display and seeking from
/// applying global/per-song offsets differently.
enum LyricsTiming {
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
