import Foundation
import XCTest

final class EditorTimelineTests: XCTestCase {
    func testStartStaysInsideFirstClip() {
        var timeline = TrimTimeline(trimSettings: [TrimSettings(), TrimSettings()], durations: [10, 20])
        timeline.setStartPosition(100)
        XCTAssertEqual(timeline.startPosition, 9.5)
        timeline.setStartPosition(-1)
        XCTAssertEqual(timeline.startPosition, 0)
    }

    func testEndTrimsBackwardsAcrossClips() {
        var timeline = TrimTimeline(trimSettings: Array(repeating: TrimSettings(), count: 3), durations: [10, 20, 30])
        timeline.setEndPosition(15)
        XCTAssertEqual(timeline.trimSettings.map(\.endTrim), [0, 15, 30])
        XCTAssertEqual(timeline.endPosition, 15)
        timeline.setEndPosition(60)
        XCTAssertEqual(timeline.trimSettings.map(\.endTrim), [0, 0, 0])
    }

    func testEndPreservesMinimumOutput() {
        var timeline = TrimTimeline(trimSettings: [TrimSettings(startTrim: 4)], durations: [10])
        timeline.setEndPosition(0)
        XCTAssertEqual(timeline.endPosition, 4.5)
        XCTAssertEqual(timeline.trimSettings[0].trimmedDuration(original: 10), 0.5)
        timeline.setStartPosition(10)
        XCTAssertEqual(timeline.startPosition, 4)
    }

    func testEmptyAndShortTimeline() {
        var empty = TrimTimeline(trimSettings: [], durations: [])
        empty.setStartPosition(10)
        empty.setEndPosition(-10)
        XCTAssertEqual(empty.startPositionRange, 0...0)
        XCTAssertEqual(empty.endPositionRange, 0...0)
        var short = TrimTimeline(trimSettings: [TrimSettings()], durations: [0.2])
        short.setEndPosition(0)
        XCTAssertEqual(short.endPosition, 0.2)
    }

    private let origin = Date(timeIntervalSince1970: 1_000)
    private func status(_ clips: [(Double?, Double)]) -> SyncStatus {
        SyncStatus.evaluate(segments: clips.map { ($0.0.map { origin.addingTimeInterval($0) }, $0.1) },
                            activityStart: origin, activityEnd: origin.addingTimeInterval(100))
    }

    func testSyncCoverageAndThreshold() {
        XCTAssertEqual(status([(0, 100)]).kind, .covered)
        XCTAssertEqual(status([(-1, 100)]).kind, .covered)
        XCTAssertEqual(status([(-1.01, 100)]).kind, .partial)
        XCTAssertEqual(status([(-50, 100)]).coveredFraction, 0.5)
        XCTAssertEqual(status([(-50, 100)]).kind, .partial)
        XCTAssertEqual(status([(100, 10)]).kind, .outside)
        XCTAssertEqual(status([(-20, 10)]).kind, .outside)
    }

    func testSyncAggregatesClipsAndHandlesMissingDates() {
        XCTAssertEqual(status([(0, 50), (100, 50)]).coveredFraction, 0.5)
        XCTAssertEqual(status([(nil, 50)]).kind, .unknown)
        XCTAssertEqual(status([(0, 50), (nil, 50)]).kind, .unknown)
        XCTAssertEqual(status([]).kind, .unknown)
        XCTAssertEqual(SyncStatus.evaluate(segments: [(origin, 10)], activityStart: nil, activityEnd: nil).kind, .unknown)
    }

    private func point(_ value: Double) -> FITDataPoint {
        FITDataPoint(timestamp: origin, coordinate: nil, heartRate: UInt8(value), speed: value * 2,
                     altitude: value, cadence: nil, distance: nil, grade: nil, temperature: nil,
                     coreTemperature: nil, skinTemperature: nil)
    }

    func testProfileNormalizesEachMetricAndKeepsMissingValues() {
        for metric in TimelineMetric.allCases {
            let profile = TimelineProfile.sample(count: 5, duration: 4, metric: metric) { time in
                time == 2 ? nil : self.point(time + 10)
            }
            XCTAssertEqual(profile.values, [0, 0.25, nil, 0.75, 1])
        }
    }

    func testMetricReadsItsOwnFieldAndPreservesMissingField() {
        let point = FITDataPoint(timestamp: origin, coordinate: nil, heartRate: 140, speed: 3,
                                 altitude: nil, cadence: nil, distance: nil, grade: nil, temperature: nil,
                                 coreTemperature: nil, skinTemperature: nil)
        XCTAssertEqual(TimelineMetric.heartRate.value(in: point), 140)
        XCTAssertEqual(TimelineMetric.speed.value(in: point), 3)
        XCTAssertNil(TimelineMetric.altitude.value(in: point))
        XCTAssertEqual(TimelineProfile.sample(count: 2, duration: 1, metric: .altitude) { _ in point }.values, [nil, nil])
    }

    func testProfileFlatMissingAndEmptyData() {
        XCTAssertEqual(TimelineProfile.sample(count: 3, duration: 10, metric: .altitude) { _ in self.point(10) }.values, [0.5, 0.5, 0.5])
        XCTAssertEqual(TimelineProfile.sample(count: 3, duration: 10, metric: .altitude) { _ in nil }.values, [nil, nil, nil])
        XCTAssertTrue(TimelineProfile.sample(count: 0, duration: 10, metric: .altitude) { _ in nil }.values.isEmpty)
        XCTAssertTrue(TimelineProfile.sample(count: 3, duration: 0, metric: .altitude) { _ in nil }.values.isEmpty)
    }
}
