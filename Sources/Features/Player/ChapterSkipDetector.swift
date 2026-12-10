import Foundation

enum SkipSegmentKind: String, Equatable {
    case opening
    case ending
}

struct SkipSegment: Equatable {
    let chapterIndex: Int
    let kind: SkipSegmentKind
    let title: String
    let startTime: Double
    let endTime: Double
    let hasFollowingChapter: Bool

    var duration: Double {
        return max(0, endTime - startTime)
    }
}

/// Pure-Swift detector for embedded Opening (OP) and Ending (ED) chapters in MKV/MP4 files.
/// Applies strict duration (30–150s) and positional sanity guards so main episode chapters never false-trigger.
enum ChapterSkipDetector {
    static let minSegmentDuration: Double = 30.0
    static let maxSegmentDuration: Double = 150.0

    private static let openingRegex: NSRegularExpression? = {
        let pattern = #"^(?:op(?:\s*\d+)?|opening(?:\s*\d+)?|intro|opening\s*(?:song|theme|credits)|theme\s*song|start\s*credits|オープニング|片头)(?:$|[\s:\-–—/|(\[])"#
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let endingRegex: NSRegularExpression? = {
        let pattern = #"^(?:ed(?:\s*\d+)?|ending(?:\s*\d+)?|outro|ending\s*(?:song|theme|credits)|end\s*credits|credits|closing|エンディング|片尾)(?:$|[\s:\-–—/|(\[])"#
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    static func detect(chapters: [MediaChapter], totalDuration: Double) -> [SkipSegment] {
        guard !chapters.isEmpty else { return [] }
        let effectiveTotal = totalDuration.isFinite && totalDuration > 0
            ? totalDuration
            : (chapters.last?.endTime ?? 0)

        var results: [SkipSegment] = []

        for (index, chapter) in chapters.enumerated() {
            let trimmed = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let kind: SkipSegmentKind
            if matches(trimmed, regex: openingRegex) {
                kind = .opening
            } else if matches(trimmed, regex: endingRegex) {
                kind = .ending
            } else {
                continue
            }

            let segDuration = chapter.endTime - chapter.startTime
            guard segDuration >= minSegmentDuration && segDuration <= maxSegmentDuration else {
                continue
            }

            // Positional sanity guards on full-length episodes (> 5 min)
            if effectiveTotal > 300.0 {
                switch kind {
                case .opening:
                    let maxAllowedStart = max(600.0, effectiveTotal * 0.45)
                    guard chapter.startTime <= maxAllowedStart else { continue }
                case .ending:
                    let minAllowedStart = effectiveTotal * 0.55
                    guard chapter.startTime >= minAllowedStart else { continue }
                }
            }

            let hasFollowing: Bool
            if index + 1 < chapters.count {
                let nextChapter = chapters[index + 1]
                let remainingAfter = effectiveTotal > 0
                    ? (effectiveTotal - nextChapter.startTime)
                    : nextChapter.duration
                hasFollowing = remainingAfter >= 5.0
            } else {
                hasFollowing = false
            }

            results.append(
                SkipSegment(
                    chapterIndex: chapter.id,
                    kind: kind,
                    title: trimmed,
                    startTime: chapter.startTime,
                    endTime: chapter.endTime,
                    hasFollowingChapter: hasFollowing
                )
            )
        }

        return results
    }

    static func activeSegment(at position: Double, in segments: [SkipSegment]) -> SkipSegment? {
        guard position.isFinite, position >= 0 else { return nil }
        return segments.first { seg in
            position >= seg.startTime && position < (seg.endTime - 1.5)
        }
    }

    private static func matches(_ text: String, regex: NSRegularExpression?) -> Bool {
        guard let regex = regex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}
