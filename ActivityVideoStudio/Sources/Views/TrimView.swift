import SwiftUI
import Foundation

/// Trim controls on the combined video timeline.
struct TrimView: View {
    @Binding var trimSettings: [TrimSettings]
    let videoNames: [String]
    let videoDurations: [TimeInterval]
    var cutRanges: [CutRange] = []
    var onPreviewSeek: ((TimeInterval) -> Void)?
    var onCommitSeek: ((TimeInterval) -> Void)?
    /// Reports whether any trim time field is currently being edited, so the
    /// parent can suspend playback keyboard shortcuts while the user is typing.
    var onEditingChanged: (Bool) -> Void = { _ in }

    @FocusState private var focusedField: String?

    private static let durationFormatter = TrimDurationFormatter()
    private static let minimumOutputDuration: TimeInterval = 0.5

    private var timeline: TrimTimeline {
        TrimTimeline(trimSettings: trimSettings, durations: videoDurations)
    }
    private var totalDuration: TimeInterval { timeline.totalDuration }
    private var startPosition: TimeInterval { timeline.startPosition }
    private var totalEndTrim: TimeInterval { timeline.totalEndTrim }
    private var endPosition: TimeInterval { timeline.endPosition }
    private var startPositionRange: ClosedRange<TimeInterval> { timeline.startPositionRange }
    private var endPositionRange: ClosedRange<TimeInterval> { timeline.endPositionRange }

    private var startPositionBinding: Binding<TimeInterval> {
        Binding(get: { startPosition }, set: { value in
            var timeline = timeline
            timeline.setStartPosition(value)
            trimSettings = timeline.trimSettings
        })
    }

    private var totalEndTrimBinding: Binding<TimeInterval> {
        Binding(
            get: { totalEndTrim },
            set: { newValue in
                applyEndPosition(totalDuration - newValue)
            }
        )
    }

    private var endPositionBinding: Binding<TimeInterval> {
        Binding(
            get: { endPosition },
            set: { newValue in
                applyEndPosition(newValue)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("トリミング")
                    .font(.headline)
                Spacer()
                let trimmedDur = trimmedTotalDuration()
                Text("出力: \(formatTime(trimmedDur)) / \(formatTime(totalDuration))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !trimSettings.isEmpty && !videoDurations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("先頭カット")
                        .font(.subheadline.bold())

                    TrimBarView(
                        startTrim: startPositionBinding,
                        endTrim: .constant(0),
                        duration: totalDuration,
                        segmentOffset: 0,
                        adjustableStart: true,
                        adjustableEnd: false,
                        minimumActiveDuration: Self.minimumOutputDuration,
                        onPreviewSeek: onPreviewSeek,
                        onCommitSeek: onCommitSeek
                    )
                    .frame(height: 36)

                    trimValueControl(
                        title: "開始位置",
                        value: startPositionBinding,
                        range: startPositionRange,
                        resetValue: 0,
                        unitLabel: "H:MM:SS",
                        accessibilityLabel: "先頭カット開始位置",
                        seekTime: { $0 }
                    )
                }
                .padding(8)
                .background(.quaternary.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 6) {
                    Text("末尾カット")
                        .font(.subheadline.bold())

                    TrimBarView(
                        startTrim: .constant(startPosition),
                        endTrim: totalEndTrimBinding,
                        duration: totalDuration,
                        segmentOffset: 0,
                        adjustableStart: false,
                        adjustableEnd: true,
                        minimumActiveDuration: Self.minimumOutputDuration,
                        onPreviewSeek: onPreviewSeek,
                        onCommitSeek: onCommitSeek
                    )
                    .frame(height: 36)

                    trimValueControl(
                        title: "終了位置",
                        value: endPositionBinding,
                        range: endPositionRange,
                        resetValue: totalDuration,
                        unitLabel: "H:MM:SS",
                        accessibilityLabel: "末尾カット終了位置",
                        seekTime: { $0 }
                    )
                }
                .padding(8)
                .background(.quaternary.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding()
        .contentShape(Rectangle())
        .onTapGesture {
            focusedField = nil
        }
        .onChange(of: focusedField) { _, field in
            onEditingChanged(field != nil)
        }
    }

    private func trimmedTotalDuration() -> TimeInterval {
        EditedTimeline(durations: videoDurations, trims: trimSettings, cuts: cutRanges).duration
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        let total = tenths / 10
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        let fraction = tenths % 10
        let secondsText = fraction == 0 ? "\(s)秒" : "\(s).\(fraction)秒"
        if h > 0 { return "\(h)時間\(m)分\(secondsText)" }
        if m > 0 { return "\(m)分\(secondsText)" }
        return secondsText
    }

    private func trimValueControl(
        title: String,
        value: Binding<TimeInterval>,
        range: ClosedRange<TimeInterval>,
        resetValue: TimeInterval,
        unitLabel: String,
        accessibilityLabel: String,
        seekTime: @escaping (TimeInterval) -> TimeInterval
    ) -> some View {
        let binding = clampedTrimBinding(value, range: range) { newValue in
            onPreviewSeek?(seekTime(newValue))
        }
        let commitValue: () -> Void = {
            onCommitSeek?(seekTime(binding.wrappedValue))
        }

        return HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(formatTime(binding.wrappedValue))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 72, alignment: .trailing)

            TrimTimeField(
                value: binding,
                placeholder: unitLabel,
                accessibilityLabel: accessibilityLabel,
                focusedField: $focusedField,
                fieldID: title,
                onCommit: commitValue
            )

            Text(unitLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)

            Stepper(value: binding, in: range, step: 0.5, onEditingChanged: { editing in
                if !editing { commitValue() }
            }) {
                Text(title)
            }
            .labelsHidden()
            .controlSize(.small)

            Spacer(minLength: 0)

            Button("リセット") {
                binding.wrappedValue = resetValue
                commitValue()
            }
            .font(.caption)
        }
    }

    private func clampedTrimBinding(
        _ value: Binding<TimeInterval>,
        range: ClosedRange<TimeInterval>,
        onValueChanged: @escaping (TimeInterval) -> Void
    ) -> Binding<TimeInterval> {
        Binding(
            get: { clampedTime(value.wrappedValue, to: range) },
            set: { newValue in
                let clamped = clampedTime(newValue, to: range)
                value.wrappedValue = clamped
                onValueChanged(clamped)
            }
        )
    }

    private func clampedTime(_ value: TimeInterval, to range: ClosedRange<TimeInterval>) -> TimeInterval {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private func applyEndPosition(_ position: TimeInterval) {
        var timeline = timeline
        timeline.setEndPosition(position)
        trimSettings = timeline.trimSettings
    }

}

/// Visual bar showing the trim range with draggable handles.
struct TrimBarView: View {
    @Binding var startTrim: TimeInterval
    @Binding var endTrim: TimeInterval
    let duration: TimeInterval
    var segmentOffset: TimeInterval = 0
    var adjustableStart = true
    var adjustableEnd = true
    var minimumActiveDuration: TimeInterval = 0.5
    var onPreviewSeek: ((TimeInterval) -> Void)?
    var onCommitSeek: ((TimeInterval) -> Void)?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let clampedStartTrim = min(max(startTrim, 0), max(duration, 0))
            let clampedEndTrim = min(max(endTrim, 0), max(duration, 0))
            let startFrac = duration > 0 ? CGFloat(clampedStartTrim / duration) : 0
            let endFrac = duration > 0 ? CGFloat(clampedEndTrim / duration) : 0
            let minGapFrac = duration > 0 ? CGFloat(min(max(minimumActiveDuration, 0), duration) / duration) : 0
            let activeStart = startFrac * w
            let activeEnd = w - endFrac * w

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.secondary.opacity(0.15))

                // Trimmed regions
                if startFrac > 0 {
                    Rectangle().fill(Color.red.opacity(0.25)).frame(width: activeStart)
                }
                if endFrac > 0 {
                    Rectangle().fill(Color.red.opacity(0.25)).frame(width: endFrac * w)
                        .offset(x: activeEnd)
                }

                // Active region border
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .frame(width: max(activeEnd - activeStart, 0))
                    .offset(x: activeStart)

                if adjustableStart {
                    TrimHandle(color: .accentColor)
                        .offset(x: activeStart - 6)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    guard w > 0 else { return }
                                    let frac = max(0, min(value.location.x / w, 1 - endFrac - minGapFrac))
                                    startTrim = Double(frac) * duration
                                    onPreviewSeek?(segmentOffset + startTrim)
                                }
                                .onEnded { _ in
                                    onCommitSeek?(segmentOffset + startTrim)
                                }
                        )
                }

                if adjustableEnd {
                    TrimHandle(color: .accentColor)
                        .offset(x: activeEnd - 6)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    guard w > 0 else { return }
                                    let frac = max(0, min((w - value.location.x) / w, 1 - startFrac - minGapFrac))
                                    endTrim = Double(frac) * duration
                                    onPreviewSeek?(segmentOffset + duration - endTrim)
                                }
                                .onEnded { _ in
                                    onCommitSeek?(segmentOffset + duration - endTrim)
                                }
                        )
                }
            }
        }
    }
}

struct TrimHandle: View {
    let color: Color
    var body: some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(color)
            .frame(width: 12, height: 36)
            .shadow(radius: 2)
    }
}

final class TrimDurationFormatter: Formatter {
    override func string(for obj: Any?) -> String? {
        let seconds: TimeInterval
        if let number = obj as? NSNumber {
            seconds = number.doubleValue
        } else if let value = obj as? Double {
            seconds = value
        } else {
            return nil
        }
        return Self.string(from: seconds)
    }

    override func getObjectValue(
        _ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?,
        for string: String,
        errorDescription: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) -> Bool {
        guard let seconds = Self.parse(string) else {
            errorDescription?.pointee = "分:秒形式で入力してください" as NSString
            return false
        }

        obj?.pointee = NSNumber(value: seconds)
        return true
    }

    static func string(from seconds: TimeInterval) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        let total = tenths / 10
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        let fraction = tenths % 10
        let secondText = fraction == 0 ? String(format: "%02d", s) : String(format: "%02d.%d", s, fraction)

        if h > 0 {
            return String(format: "%d:%02d:%@", h, m, secondText)
        }
        return "\(m):\(secondText)"
    }

    static func parse(_ string: String) -> TimeInterval? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = trimmed
            .replacingOccurrences(of: "時間", with: ":")
            .replacingOccurrences(of: "分", with: ":")
            .replacingOccurrences(of: "秒", with: "")

        let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 {
            return Double(String(parts[0]))
        }
        if parts.count == 2,
           let minutes = Double(String(parts[0])),
           let seconds = Double(String(parts[1])) {
            return minutes * 60 + seconds
        }
        if parts.count == 3,
           let hours = Double(String(parts[0])),
           let minutes = Double(String(parts[1])),
           let seconds = Double(String(parts[2])) {
            return hours * 3600 + minutes * 60 + seconds
        }
        return nil
    }
}

/// Editable m:ss time field backed by a string buffer.
///
/// Typed input is applied live (the slider, output total and preview react
/// without pressing Return), while changes coming from the slider/stepper/reset
/// are reflected straight back into the field.
private struct TrimTimeField: View {
    @Binding var value: TimeInterval
    let placeholder: String
    let accessibilityLabel: String
    @FocusState.Binding var focusedField: String?
    let fieldID: String
    let onCommit: () -> Void

    @State private var editText: String = ""

    private var isFocused: Bool {
        focusedField == fieldID
    }

    var body: some View {
        TextField(placeholder, text: $editText)
            .textFieldStyle(.roundedBorder)
            .font(.caption.monospacedDigit())
            .frame(width: 84)
            .multilineTextAlignment(.trailing)
            .focused($focusedField, equals: fieldID)
            .onSubmit { commit() }
            .onChange(of: isFocused) { _, focused in
                if focused {
                    // Load the editable text when editing starts.
                    editText = TrimDurationFormatter.string(from: value)
                } else {
                    commit()
                }
            }
            .onChange(of: editText) { _, newText in
                // Apply the typed value live so the slider, output total and
                // preview react immediately — no need to press Return. Partial or
                // invalid input (e.g. "6:") is simply not applied yet.
                guard isFocused else { return }
                if let parsed = TrimDurationFormatter.parse(newText), parsed != value {
                    value = parsed   // binding setter clamps to the valid range
                }
            }
            .onChange(of: value) { _, newValue in
                // Reflect changes coming from the slider / stepper / reset back
                // into the field. When the new value is the echo of our own
                // keystroke the text already represents it, so leave it alone and
                // avoid clobbering the cursor mid-typing.
                if isFocused, TrimDurationFormatter.parse(editText) == newValue { return }
                editText = TrimDurationFormatter.string(from: newValue)
            }
            .onAppear { editText = TrimDurationFormatter.string(from: value) }
            .accessibilityLabel(accessibilityLabel)
    }

    private func commit() {
        if let parsed = TrimDurationFormatter.parse(editText) {
            value = parsed   // binding setter clamps to the valid range
        }
        editText = TrimDurationFormatter.string(from: value)
        onCommit()
    }
}

/// Numeric cut edits commit as a single undoable operation.
struct CutRangesView: View {
    @ObservedObject var viewModel: PreviewViewModel
    var onEditingChanged: (Bool) -> Void
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("抜く区間").font(.headline)
            Text("元の動画の時刻で指定します").font(.caption).foregroundStyle(.secondary)
            ForEach(viewModel.cutRanges) { cut in
                VStack {
                    HStack {
                        cutField(cut, isStart: true)
                        Text("〜")
                        cutField(cut, isStart: false)
                    }
                    HStack {
                        Button("この区間へ") { viewModel.seek(to: cut.start) }
                        Spacer()
                        Button("削除", role: .destructive) {
                            viewModel.setCutRanges(viewModel.cutRanges.filter { $0.id != cut.id }, undoManager: undoManager)
                        }
                    }
                }.padding(8).background(.quaternary.opacity(0.4)).cornerRadius(6)
            }
            Text("出力: " + TrimDurationFormatter.string(from: viewModel.trimmedTotalDuration()))
                .font(.caption.monospacedDigit())
        }.padding()
        .onDisappear { onEditingChanged(false) }
    }

    private func cutField(_ cut: CutRange, isStart: Bool) -> some View {
        CutTimeField(value: isStart ? cut.start : cut.end, onEditingChanged: onEditingChanged) { time in
            var ranges = viewModel.cutRanges
            guard let index = ranges.firstIndex(where: { $0.id == cut.id }) else { return false }
            if isStart { ranges[index].start = time } else { ranges[index].end = time }
            guard ranges[index].end - ranges[index].start >= 0.5 else { return false }
            let timeline = EditedTimeline(durations: viewModel.videoMetadatas.map(\.duration), trims: viewModel.trimSettings, cuts: ranges)
            guard timeline.duration >= 0.5 else { return false }
            viewModel.setCutRanges(ranges, undoManager: undoManager)
            return true
        }
        .accessibilityLabel(isStart ? "抜く区間の開始" : "抜く区間の終了")
    }
}

private struct CutTimeField: View {
    let value: TimeInterval
    let onEditingChanged: (Bool) -> Void
    let commit: (TimeInterval) -> Bool
    @State private var text = ""
    @FocusState private var editing: Bool
    var body: some View {
        TextField("M:SS", text: $text)
            .textFieldStyle(.roundedBorder).font(.caption.monospacedDigit())
            .focused($editing)
            .onAppear { text = TrimDurationFormatter.string(from: value) }
            .onChange(of: value) { _, time in if !editing { text = TrimDurationFormatter.string(from: time) } }
            .onSubmit { apply() }
            .onChange(of: editing) { _, active in
                onEditingChanged(active)
                if !active { apply() }
            }
    }
    private func apply() {
        if let time = TrimDurationFormatter.parse(text), time.isFinite, commit(time) {
            text = TrimDurationFormatter.string(from: time)
        } else { text = TrimDurationFormatter.string(from: value) }
    }
}
