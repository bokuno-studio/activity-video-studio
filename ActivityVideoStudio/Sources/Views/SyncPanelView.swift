import SwiftUI

/// Synchronization controls use the preview model's public operations.
struct SyncPanelView: View {
    @ObservedObject var viewModel: PreviewViewModel
    var isTextFocused: FocusState<Bool>.Binding

    private var offset: Binding<Double> {
        Binding(get: { viewModel.syncOffset }, set: { viewModel.updateSyncOffset($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !viewModel.fitLoaded {
                Text("記録（FIT）を読み込むと時刻を合わせられます")
                    .foregroundStyle(.secondary)
            } else {
                statusCard
                Text("合わせ方").font(.headline)
                VStack(alignment: .leading, spacing: 12) {
                    method("撮影時刻で合わせ直す", explanation: "スマホで撮った動画など、ふつうはこれで合います") {
                        viewModel.resetToCaptureTimeSync()
                    }
                    method(viewModel.isAligningGPS ? "GPSを確認中…" : "カメラのGPSで合わせる",
                           explanation: "GPS を記録するアクションカメラの動画で使えます") {
                        Task { await viewModel.alignCameraGPS() }
                    }
                    .disabled(viewModel.isAligningGPS)
                    if viewModel.gpsPreviousOffset != nil {
                        Button("GPS補正を取り消す") { viewModel.undoGPSAlignment() }
                    }
                    method("いまの場面を記録の開始にする", explanation: "カメラの時計が大きくずれているとき") {
                        viewModel.alignFitStartToCurrentFrame()
                    }
                    if let label = viewModel.timeZoneCorrectionCandidateLabel {
                        Button(label) { viewModel.applyTimeZoneCorrectionCandidate() }
                    }
                    if let message = viewModel.gpsAlignmentMessage {
                        Text(message).font(.caption).textSelection(.enabled)
                    }
                }
                .disabled(!viewModel.videoLoaded)
                Divider()
                Text("微調整").font(.headline)
                Text(String(format: "%+.1f 秒", viewModel.syncOffset))
                    .font(.title.monospacedDigit())
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3)) {
                    nudge("−1分", delta: -60)
                    nudge("−10秒", delta: -10)
                    nudge("−0.5秒", delta: -0.5)
                    nudge("+0.5秒", delta: 0.5)
                    nudge("+10秒", delta: 10)
                    nudge("+1分", delta: 60)
                }
                HStack {
                    TextField("秒", value: offset, format: .number.precision(.fractionLength(1)))
                        .textFieldStyle(.roundedBorder)
                        .focused(isTextFocused)
                        .accessibilityLabel("同期オフセット秒")
                    Text("秒")
                }
                Text("動画の先頭: \(viewModel.videoStartDescription() ?? "—")")
                    .font(.caption.monospacedDigit())
                Text("地図の点や数字が、映像の場面とずれて見えるときに動かします")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private var statusCard: some View {
        let status = viewModel.syncStatus
        return VStack(alignment: .leading, spacing: 8) {
            switch status.kind {
            case .covered:
                Label("動画全体が記録の時間に入っています", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .partial:
                Label("動画の \(Int((status.coveredFraction * 100).rounded()))% が記録の時間に入っています", systemImage: "info.circle")
                Text("スタート前やゴール後の場面は数字が出ません").font(.caption)
            case .outside:
                Label("動画が記録の時間から外れています", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("下の『いまの場面を記録の開始にする』か、タイムゾーン補正を試してください").font(.caption)
            case .unknown:
                Label("動画の撮影時刻を読み取れません", systemImage: "questionmark.circle")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func method(_ title: String, explanation: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(title, action: action)
            Text(explanation).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func nudge(_ label: String, delta: Double) -> some View {
        Button(label) { viewModel.updateSyncOffset(viewModel.syncOffset + delta) }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("同期を\(abs(delta))秒\(delta < 0 ? "戻す" : "進める")")
    }
}
