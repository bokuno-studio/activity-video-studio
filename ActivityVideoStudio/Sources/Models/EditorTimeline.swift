import Foundation

/// Shared trim calculations for numeric controls and the timeline strip.
struct TrimTimeline {
    var trimSettings: [TrimSettings]
    let durations: [TimeInterval]
    private static let minimumOutputDuration: TimeInterval = 0.5

    var totalDuration: TimeInterval {
        durations.reduce(0, +)
    }

    var firstSegmentDuration: TimeInterval {
        durations.first ?? 0
    }

    var startPosition: TimeInterval {
        guard !trimSettings.isEmpty else { return 0 }
        return min(max(trimSettings[0].startTrim, 0), firstSegmentDuration)
    }

    var totalEndTrim: TimeInterval {
        trimSettings.indices.reduce(0) { total, index in
            guard index < durations.count else { return total }
            return total + min(max(trimSettings[index].endTrim, 0), max(durations[index], 0))
        }
    }

    var endPosition: TimeInterval {
        min(max(totalDuration - totalEndTrim, minimumEndPosition), totalDuration)
    }

    var minimumEndPosition: TimeInterval {
        min(totalDuration, startPosition + Self.minimumOutputDuration)
    }

    var startPositionRange: ClosedRange<TimeInterval> {
        let firstEndTrim = trimSettings.isEmpty ? 0 : trimSettings[0].endTrim
        let segmentLimit = max(0, firstSegmentDuration - max(firstEndTrim, 0) - Self.minimumOutputDuration)
        let timelineLimit = max(0, endPosition - Self.minimumOutputDuration)
        let upperBound = min(segmentLimit, timelineLimit)
        return 0...max(0, upperBound)
    }

    var endPositionRange: ClosedRange<TimeInterval> {
        let lowerBound = min(max(0, minimumEndPosition), totalDuration)
        return lowerBound...max(lowerBound, totalDuration)
    }

    mutating func setStartPosition(_ value: TimeInterval) {
        guard !trimSettings.isEmpty else { return }
        let clamped = clampedTime(value, to: startPositionRange)
        trimSettings[0].startTrim = clamped
        if endPosition < clamped + Self.minimumOutputDuration {
            setEndPosition(clamped + Self.minimumOutputDuration)
        }
    }

    private func clampedTime(_ value: TimeInterval, to range: ClosedRange<TimeInterval>) -> TimeInterval {
        min(max(value, range.lowerBound), range.upperBound)
    }
    mutating func setEndPosition(_ position: TimeInterval) {
        let usableCount = min(trimSettings.count, durations.count)
        guard usableCount > 0 else { return }

        let clampedPosition = clampedTime(position, to: endPositionRange)
        var remainingEndTrim = max(0, totalDuration - clampedPosition)

        for index in stride(from: usableCount - 1, through: 0, by: -1) {
            let duration = max(durations[index], 0)
            let trim = min(remainingEndTrim, duration)
            trimSettings[index].endTrim = trim
            remainingEndTrim -= trim
        }
    }
}

/// A removed half-open interval on the original combined video timeline.
struct CutRange: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: TimeInterval
    var end: TimeInterval
}

/// The sole source of time mapping for preview, export, text and chapters.
struct EditedTimeline {
    struct Segment: Equatable {
        let sourceIndex: Int
        let sourceStart: TimeInterval
        let absoluteStart: TimeInterval
        let duration: TimeInterval
        let outputStart: TimeInterval
        var absoluteEnd: TimeInterval { absoluteStart + duration }
    }

    let cuts: [CutRange]
    let segments: [Segment]
    var duration: TimeInterval { segments.reduce(0) { $0 + $1.duration } }

    init(durations: [TimeInterval], trims: [TrimSettings], cuts: [CutRange]) {
        var bases: [(Int, Double, Double, Double)] = []
        var cursor = 0.0
        for (index, rawDuration) in durations.enumerated() {
            let duration = rawDuration.isFinite ? max(0, rawDuration) : 0
            let trim = index < trims.count ? trims[index] : TrimSettings()
            let start = min(max(trim.startTrim.isFinite ? trim.startTrim : 0, 0), duration)
            let end = max(start, duration - min(max(trim.endTrim.isFinite ? trim.endTrim : 0, 0), duration))
            if end > start { bases.append((index, cursor, cursor + start, cursor + end)) }
            cursor += duration
        }
        // Normalize before clipping so tiny fragments at a clip boundary still disappear.
        var merged: [CutRange] = []
        let valid = cuts.filter { $0.start.isFinite && $0.end.isFinite && $0.end - $0.start >= 0.5 }
            .sorted { $0.start < $1.start }
        for cut in valid {
            if let last = merged.last, cut.start <= last.end {
                merged[merged.count - 1].end = max(last.end, cut.end)
            } else { merged.append(cut) }
        }
        let lower = bases.first?.2 ?? 0
        let upper = bases.last?.3 ?? 0
        self.cuts = merged.compactMap { cut in
            let start = max(lower, cut.start), end = min(upper, cut.end)
            guard end - start >= 0.5, bases.contains(where: { min($0.3, end) > max($0.2, start) }) else { return nil }
            return CutRange(id: cut.id, start: start, end: end)
        }
        var result: [Segment] = []
        var output = 0.0
        for (index, offset, start, end) in bases {
            var position = start
            func append(_ a: Double, _ b: Double) {
                guard b > a else { return }
                result.append(Segment(sourceIndex: index, sourceStart: a - offset,
                                      absoluteStart: a, duration: b - a, outputStart: output))
                output += b - a
            }
            for cut in self.cuts where cut.end > start && cut.start < end {
                append(position, max(position, min(cut.start, end)))
                position = max(position, min(cut.end, end))
            }
            append(position, end)
        }
        segments = result
    }

    /// Removed positions collapse to the join; chapters therefore move to the next frame.
    func outputTime(forSource time: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return 0 }
        for segment in segments {
            if time < segment.absoluteEnd {
                return segment.outputStart + max(0, time - segment.absoluteStart)
            }
        }
        return duration
    }

    /// At a join select the next retained source frame, never the removed interval.
    func sourceTime(forOutput time: TimeInterval) -> TimeInterval {
        let target = time.isFinite ? max(0, time) : 0
        for segment in segments where target < segment.outputStart + segment.duration {
            return segment.absoluteStart + max(0, target - segment.outputStart)
        }
        return segments.last?.absoluteEnd ?? 0
    }

    func nextPlayableTime(at time: TimeInterval) -> TimeInterval? {
        for segment in segments where time < segment.absoluteEnd {
            return max(time, segment.absoluteStart)
        }
        return nil
    }
}

struct SyncStatus {
    enum Kind { case covered, partial, outside, unknown }
    let kind: Kind
    let coveredFraction: Double

    static func evaluate(segments: [(start: Date?, duration: TimeInterval)],
                         activityStart: Date?, activityEnd: Date?) -> SyncStatus {
        let total = segments.reduce(0) { $0 + max(0, $1.duration) }
        guard total > 0, let activityStart, let activityEnd, activityEnd >= activityStart,
              segments.allSatisfy({ $0.start != nil }) else {
            return SyncStatus(kind: .unknown, coveredFraction: 0)
        }
        let overlap = segments.reduce(0.0) { result, segment in
            guard let start = segment.start else { return result }
            let end = start.addingTimeInterval(max(0, segment.duration))
            return result + max(0, min(end, activityEnd).timeIntervalSince(max(start, activityStart)))
        }
        let fraction = min(1, overlap / total)
        return SyncStatus(kind: fraction >= 0.99 ? .covered : fraction > 0 ? .partial : .outside,
                          coveredFraction: fraction)
    }
}

enum TimelineMetric: String, CaseIterable {
    case altitude = "標高"
    case heartRate = "心拍"
    case speed = "速さ"

    func value(in point: FITDataPoint) -> Double? {
        switch self {
        case .altitude: return point.altitude
        case .heartRate: return point.heartRate.map(Double.init)
        case .speed: return point.speed
        }
    }
}

struct TimelineProfile {
    let values: [Double?]

    static func sample(count: Int, duration: TimeInterval, metric: TimelineMetric,
                       dataPoint: (TimeInterval) -> FITDataPoint?) -> TimelineProfile {
        guard count > 0, duration > 0 else { return TimelineProfile(values: []) }
        let raw: [Double?] = (0..<count).map { index in
            let time = duration * Double(index) / Double(max(1, count - 1))
            guard let point = dataPoint(time), let value = metric.value(in: point), value.isFinite else { return nil }
            return value
        }
        let present = raw.compactMap { $0 }
        guard let low = present.min(), let high = present.max() else { return TimelineProfile(values: raw) }
        return TimelineProfile(values: raw.map { value in
            value.map { high == low ? 0.5 : ($0 - low) / (high - low) }
        })
    }
}
