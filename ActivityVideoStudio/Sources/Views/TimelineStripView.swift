import SwiftUI

/// A single absolute time axis for playback, profiles, chapters and trim handles.
struct TimelineStripView: View {
    @ObservedObject var viewModel: PreviewViewModel
    var disabled: Bool
    @AppStorage("editorTimelineMetric") private var metric: TimelineMetric = .altitude
    @State private var trimDragOrigin: TimeInterval?
    private let coordinateSpace = "editorTimelineStrip"

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let duration = max(viewModel.duration, 0.001)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    profileView(viewModel.timelineProfile(metric: metric))
                        .allowsHitTesting(false)
                    ForEach(Array(viewModel.trimRangesForSeekbar().enumerated()), id: \.offset) { _, range in
                        Rectangle().fill(.black.opacity(0.55))
                            .frame(width: width * range.widthFrac)
                            .offset(x: width * range.startFrac)
                            .allowsHitTesting(false)
                    }
                    ForEach(viewModel.chapterMarkers) { marker in
                        Rectangle().fill(.orange).frame(width: 2)
                            .offset(x: width * min(max(marker.time / duration, 0), 1))
                            .allowsHitTesting(false)
                    }
                    Rectangle().fill(.white).frame(width: 2)
                        .offset(x: width * min(max(viewModel.currentTime / duration, 0), 1))
                        .allowsHitTesting(false)
                    Color.clear.contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpace))
                            .onChanged { viewModel.previewTrimSeek(to: time($0.location.x, width: width)) }
                            .onEnded { viewModel.commitTrimSeek(to: time($0.location.x, width: width)) })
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
                Text("黄色の取っ手を動かすと、前後を切り落とせます")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Picker("グラフ", selection: $metric) {
                    ForEach(TimelineMetric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 180)
            }
        }
    }

    private func time(_ x: CGFloat, width: CGFloat) -> TimeInterval {
        guard width > 0 else { return 0 }
        return min(max(x / width, 0), 1) * viewModel.duration
    }

    private func handle(isStart: Bool, width: CGFloat, duration: TimeInterval) -> some View {
        let timeline = viewModel.trimTimeline
        let position = isStart ? timeline.startPosition : timeline.endPosition
        return Rectangle().fill(.yellow).frame(width: 8)
            .frame(width: 20)
            .contentShape(Rectangle())
            .offset(x: min(max(width * position / duration - 10, 0), max(0, width - 20)))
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
                    run.append(CGPoint(x: size.width * Double(index) / Double(max(1, profile.values.count - 1)),
                                       y: 4 + (size.height - 8) * (1 - value)))
                } else { drawRun() }
            }
            drawRun()
        }
    }
}
