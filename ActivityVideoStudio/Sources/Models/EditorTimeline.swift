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
