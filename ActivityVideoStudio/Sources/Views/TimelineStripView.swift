import SwiftUI
import AppKit

/// A single absolute time axis for playback, profiles, chapters and trim handles.
struct TimelineStripView: View {
    @ObservedObject var viewModel: PreviewViewModel
    var disabled: Bool
    @AppStorage("editorTimelineMetric") private var metric: TimelineMetric = .altitude
    @State private var trimDragOrigin: TimeInterval?
    @State private var zoom: Double = 0
    @State private var windowStart: Double = 0
    @State private var seekDragOrigin: Double?
    private var visibleDuration: Double { max(0.001, zoom == 0 ? viewModel.duration : min(zoom, viewModel.duration)) }
    private var visibleStart: Double { zoom == 0 ? 0 : windowStart }
    private let coordinateSpace = "editorTimelineStrip"

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let duration = visibleDuration
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    profileView(viewModel.timelineProfile(metric: metric))
                        .allowsHitTesting(false)
                    ForEach(Array(viewModel.trimRangesForSeekbar().enumerated()), id: \.offset) { _, range in
                        Rectangle().fill(.black.opacity(0.55))
                            .frame(width: width * range.widthFrac * viewModel.duration / duration)
                            .offset(x: width * (range.startFrac * viewModel.duration - visibleStart) / duration)
                            .allowsHitTesting(false)
                    }
                    ForEach(viewModel.editedTimeline.cuts) { cut in
                        Rectangle().fill(.red.opacity(0.5))
                            .frame(width: width * (cut.end - cut.start) / duration)
                            .offset(x: width * (cut.start - visibleStart) / duration)
                            .allowsHitTesting(false)
                    }
                    if let start = viewModel.pendingCutStart {
                        Rectangle().fill(.red.opacity(0.3))
                            .frame(width: max(2, width * max(0, viewModel.currentTime - start) / duration))
                            .offset(x: width * (start - visibleStart) / duration)
                            .allowsHitTesting(false)
                    }
                    ForEach(viewModel.chapterMarkers) { marker in
                        Rectangle().fill(.orange).frame(width: 2)
                            .offset(x: width * ((marker.time - visibleStart) / duration))
                            .allowsHitTesting(false)
                    }
                    Rectangle().fill(.white).frame(width: 2)
                        .offset(x: width * ((viewModel.currentTime - visibleStart) / duration))
                        .allowsHitTesting(false)
                    Color.clear.contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpace))
                            .onChanged { value in
                                if seekDragOrigin == nil {
                                    seekDragOrigin = NSEvent.modifierFlags.contains(.option) ? viewModel.currentTime : time(value.startLocation.x, width: width)
                                }
                                viewModel.previewTrimSeek(to: dragTarget(value, width: width))
                            }
                            .onEnded { value in
                                viewModel.commitTrimSeek(to: dragTarget(value, width: width))
                                seekDragOrigin = nil
                                followPlayhead(force: false)
                            })
                        .accessibilityLabel("再生位置")
                        .accessibilityValue("\(viewModel.currentTime, specifier: "%.1f")秒")
                        .accessibilityAdjustableAction { direction in
                            viewModel.commitTrimSeek(to: min(max(0, viewModel.currentTime + (direction == .increment ? 5 : -5)), viewModel.duration))
                        }
                    handle(isStart: true, width: width, duration: duration)
                    handle(isStart: false, width: width, duration: duration)
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .coordinateSpace(name: coordinateSpace)
            }
            .frame(height: 56)
            .disabled(disabled)
            HStack {
                Text(TrimDurationFormatter.string(from: visibleStart))
                Spacer()
                Text(TrimDurationFormatter.string(from: visibleStart + visibleDuration))
            }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            HStack {
                Text("黄色: 前後カット / 赤: 抜く区間 / Option: 微調整")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Picker("グラフ", selection: $metric) {
                    ForEach(TimelineMetric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 180)
                Picker("表示範囲", selection: $zoom) {
                    Text("全体").tag(0.0)
                    Text("10分").tag(600.0)
                    Text("1分").tag(60.0)
                }.pickerStyle(.segmented).frame(width: 150)
            }
        }
        .onChange(of: zoom) { _, _ in followPlayhead(force: true) }
        .onChange(of: viewModel.currentTime) { _, _ in
            if seekDragOrigin == nil && trimDragOrigin == nil { followPlayhead(force: false) }
        }
        .onChange(of: viewModel.duration) { _, _ in followPlayhead(force: true) }
    }

    private func followPlayhead(force: Bool) {
        guard zoom > 0 else { windowStart = 0; return }
        let span = visibleDuration
        if force || viewModel.currentTime < windowStart + span * 0.1 || viewModel.currentTime > windowStart + span * 0.9 {
            windowStart = min(max(0, viewModel.currentTime - span / 2), max(0, viewModel.duration - span))
        }
    }

    private func dragTarget(_ value: DragGesture.Value, width: CGFloat) -> Double {
        guard width > 0 else { return viewModel.currentTime }
        let scale = NSEvent.modifierFlags.contains(.option) ? 0.1 : 1.0
        let target = (seekDragOrigin ?? viewModel.currentTime) + value.translation.width / width * visibleDuration * scale
        return min(max(0, target), viewModel.duration)
    }

    private func time(_ x: CGFloat, width: CGFloat) -> TimeInterval {
        guard width > 0 else { return 0 }
        return visibleStart + min(max(x / width, 0), 1) * visibleDuration
    }

    private func handle(isStart: Bool, width: CGFloat, duration: TimeInterval) -> some View {
        let timeline = viewModel.trimTimeline
        let position = isStart ? timeline.startPosition : timeline.endPosition
        return Rectangle().fill(.yellow).frame(width: 8)
            .frame(width: 20)
            .contentShape(Rectangle())
            .offset(x: width * (position - visibleStart) / duration - 10)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpace))
                .onChanged { value in
                    guard width > 0 else { return }
                    if trimDragOrigin == nil { trimDragOrigin = position }
                    let target = (trimDragOrigin ?? position) + value.translation.width / width * duration
                    viewModel.setTimelineTrimPosition(target, isStart: isStart, commit: false)
                }
                .onEnded { value in
                    guard width > 0 else { trimDragOrigin = nil; return }
                    let target = (trimDragOrigin ?? position) + value.translation.width / width * duration
                    viewModel.setTimelineTrimPosition(target, isStart: isStart, commit: true)
                    trimDragOrigin = nil
                })
            .accessibilityLabel(isStart ? "カット開始位置" : "カット終了位置")
            .accessibilityValue("\(position, specifier: "%.1f")秒")
            .accessibilityAdjustableAction { direction in
                viewModel.setTimelineTrimPosition(position + (direction == .increment ? 1 : -1), isStart: isStart, commit: true)
            }
    }

    private func profileView(_ profile: TimelineProfile) -> some View {
        Canvas { context, size in
            var run: [CGPoint] = []
            func drawRun() {
                guard let first = run.first, let last = run.last else { return }
                var line = Path()
                line.addLines(run)
                var area = line
                area.addLine(to: CGPoint(x: last.x, y: size.height))
                area.addLine(to: CGPoint(x: first.x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .color(.accentColor.opacity(0.25)))
                context.stroke(line, with: .color(.accentColor), lineWidth: 1.5)
                run.removeAll(keepingCapacity: true)
            }
            for (index, value) in profile.values.enumerated() {
                if let value {
                    run.append(CGPoint(x: size.width * (viewModel.duration * Double(index) / Double(max(1, profile.values.count - 1)) - visibleStart) / visibleDuration,
                                       y: 4 + (size.height - 8) * (1 - value)))
                } else { drawRun() }
            }
            drawRun()
        }
    }
}
