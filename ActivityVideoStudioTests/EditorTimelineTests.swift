import Foundation
import AVFoundation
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

    func testCutsNormalizeAndMapJoinsForward() {
        let timeline = EditedTimeline(durations: [100], trims: [TrimSettings(startTrim: 10, endTrim: 10)],
            cuts: [CutRange(start: 20, end: 30), CutRange(start: 25, end: 40),
                   CutRange(start: 70, end: 60), CutRange(start: 50, end: 50.4),
                   CutRange(start: -20, end: 12), CutRange(start: 95, end: 105)])
        XCTAssertEqual(timeline.cuts.map(\.start), [10, 20])
        XCTAssertEqual(timeline.cuts.map(\.end), [12, 40])
        XCTAssertEqual(timeline.duration, 58)
        XCTAssertEqual(timeline.outputTime(forSource: 30), 8)
        XCTAssertEqual(timeline.sourceTime(forOutput: 8), 40)
        XCTAssertEqual(timeline.sourceTime(forOutput: -1), 12)
        XCTAssertEqual(timeline.sourceTime(forOutput: 100), 90)
        XCTAssertEqual(timeline.nextPlayableTime(at: 21), 40)
        XCTAssertNil(timeline.nextPlayableTime(at: 90))
    }

    func testCutCrossingMultipleClipsKeepsSourceOffsets() {
        let timeline = EditedTimeline(durations: [10, 10, 10], trims: [], cuts: [CutRange(start: 8, end: 22)])
        XCTAssertEqual(timeline.segments.map(\.sourceIndex), [0, 2])
        XCTAssertEqual(timeline.segments.map(\.sourceStart), [0, 2])
        XCTAssertEqual(timeline.segments.map(\.duration), [8, 8])
        XCTAssertEqual(timeline.segments.map(\.outputStart), [0, 8])
        XCTAssertEqual(timeline.sourceTime(forOutput: 8), 22)
        XCTAssertEqual(timeline.outputTime(forSource: 15), 8)
    }

    func testTrimOnlyMappingAndRoundTrips() {
        let timeline = EditedTimeline(durations: [10, 20], trims: [TrimSettings(startTrim: 2, endTrim: 1), TrimSettings(startTrim: 3, endTrim: 2)], cuts: [])
        XCTAssertEqual(timeline.duration, 22)
        XCTAssertEqual(timeline.sourceTime(forOutput: 7), 13)
        for time in stride(from: 0.0, to: timeline.duration, by: 0.25) {
            XCTAssertEqual(timeline.outputTime(forSource: timeline.sourceTime(forOutput: time)), time, accuracy: 0.000001)
        }
    }

    func testHitachiSpecifiedCutAndEnd() {
        let timeline = EditedTimeline(durations: [13850], trims: [TrimSettings(endTrim: 12)],
                                      cuts: [CutRange(start: 1778, end: 2024)])
        XCTAssertEqual(timeline.duration, 13592)
        XCTAssertEqual(timeline.sourceTime(forOutput: 1778), 2024)
        XCTAssertEqual(timeline.sourceTime(forOutput: timeline.duration), 13838)
    }

    func testEmptyFullyRemovedAndNonFiniteCuts() {
        let empty = EditedTimeline(durations: [], trims: [], cuts: [])
        XCTAssertEqual(empty.duration, 0)
        XCTAssertEqual(empty.sourceTime(forOutput: 1), 0)
        let full = EditedTimeline(durations: [10], trims: [], cuts: [CutRange(start: 0, end: 10)])
        XCTAssertTrue(full.segments.isEmpty)
        let invalid = EditedTimeline(durations: [10], trims: [], cuts: [CutRange(start: .nan, end: 8), CutRange(start: 2, end: .infinity)])
        XCTAssertEqual(invalid.duration, 10)
    }

    func testProjectRoundTripAndLegacyWithoutCuts() throws {
        let document = ProjectDocument(version: 4, fitFile: nil, fitFiles: [], videoFiles: [], syncOffset: 2,
            trimSettings: [TrimSettings(endTrim: 12)], overlaySettings: OverlaySettingsSnapshot(settings: OverlaySettings()),
            textOverlays: [], chapterMarkers: [], cutRanges: [CutRange(start: 1778, end: 2024)])
        let encoded = try JSONEncoder().encode(document)
        let decoded = try JSONDecoder().decode(ProjectDocument.self, from: encoded)
        XCTAssertEqual(decoded.cutRanges, document.cutRanges)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "cutRanges")
        legacy["version"] = 3
        let old = try JSONDecoder().decode(ProjectDocument.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue((old.cutRanges ?? []).isEmpty)
        XCTAssertEqual(old.trimSettings.first?.endTrim, 12)
    }

    /// Optional real-data contract check; no personal recordings are committed.
    func testRealRecordingTimelineWhenProvided() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fitPath = env["AVS_REAL_FIT"], let videoPath = env["AVS_REAL_VIDEO"] else {
            throw XCTSkip("Set AVS_REAL_FIT and AVS_REAL_VIDEO to run the Hitachi data check")
        }
        let points = try FITParser().parse(url: URL(fileURLWithPath: fitPath)).dataPoints
        XCTAssertFalse(points.isEmpty)
        let url = URL(fileURLWithPath: videoPath)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        XCTAssertGreaterThan(duration, 13838)
        let timeline = EditedTimeline(durations: [duration],
            trims: [TrimSettings(endTrim: duration - 13838)], cuts: [CutRange(start: 1778, end: 2024)])
        XCTAssertEqual(timeline.duration, 13592, accuracy: 0.0001)
        XCTAssertEqual(timeline.segments.count, 2)
        XCTAssertEqual(timeline.sourceTime(forOutput: 1778), 2024)
        XCTAssertEqual(timeline.outputTime(forSource: 1900), 1778)
        let first = try XCTUnwrap(points.first?.timestamp)
        let sync = TimeSync(dataPoints: points)
        sync.addVideo(VideoMetadata(url: url, creationDate: first, duration: duration, naturalSize: CGSize(width: 1920, height: 1080)))
        let before = try XCTUnwrap(sync.elapsedTime(segmentIndex: 0, playbackTime: timeline.sourceTime(forOutput: 1777)))
        let after = try XCTUnwrap(sync.elapsedTime(segmentIndex: 0, playbackTime: timeline.sourceTime(forOutput: 1778)))
        XCTAssertEqual(after - before, 247, accuracy: 0.001)
        XCTAssertNotNil(sync.dataPoint(segmentIndex: 0, playbackTime: 2024))
        print("REAL_DATA records=\(points.count) sourceSeconds=\(duration) outputSeconds=\(timeline.duration) retainedRanges=\(timeline.segments.count) elapsedJump=\(after - before)")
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
