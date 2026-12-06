import Foundation
import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreLocation
import UniformTypeIdentifiers

struct UserFacingAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Lightweight preview-only overlay state. The preview renders this as live SwiftUI
/// layers; export still burns overlays with `OverlayRenderer`.
struct LivePreviewOverlayFrame {
    let dataPoint: FITDataPoint
    let activityTime: Date?
    let elapsedTime: TimeInterval?
    let globalPlaybackTime: TimeInterval
    let recordingState: FITRecordingState
    let currentElevationGain: Double?
    let totalDistance: Double?
}

#if DEBUG
/// Append a line to /tmp/avs_export.log and stderr. Nonisolated so @Sendable closures can call it.
func autoExportLog(_ msg: String) {
    let line = msg + "\n"
    guard let data = line.data(using: .utf8) else { return }
    let logURL = URL(fileURLWithPath: "/tmp/avs_export.log")
    if let fh = try? FileHandle(forWritingTo: logURL) {
        fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
    }
    FileHandle.standardError.write(data)
}
#endif

/// ViewModel for the preview screen. Manages video playback, FIT sync, and overlay.
@MainActor
final class PreviewViewModel: ObservableObject {
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var isSeeking = false
    @Published var duration: TimeInterval = 0
    @Published var liveOverlayFrame: LivePreviewOverlayFrame?
    @Published var fitLoaded = false
    @Published var videoLoaded = false
    @Published var syncOffset: Double = 0
    @Published private(set) var isAligningGPS = false
    @Published private(set) var gpsAlignmentMessage: String?
    @Published var pendingGPSAlignment: CameraGPSAlignment.Result?
    @Published private(set) var gpsPreviousOffset: Double?
    private var gpsAlignmentGeneration = 0
    @Published var showFileList = false
    @Published var currentCoordinate: CLLocationCoordinate2D?
    @Published var trackSegments: [[CLLocationCoordinate2D]] = []
    @Published var statusMessage: String?
    @Published var alert: UserFacingAlert?
    @Published var isLoading = false
    @Published var loadingMessage: String?
    @Published var loadingProgress: Double?
    @Published var projectWarningMessage: String?
    @Published var textOverlays: [TextOverlay] = []
    @Published var trimSettings: [TrimSettings] = []
    @Published var playbackRate: Float = 1.0
    @Published var chapterMarkers: [ChapterMarker] = []
    @Published var youtubeDescription: String = ""
    @Published private(set) var projectURL: URL?
    @Published private(set) var isProjectEdited = false
    @Published private(set) var isExporting = false
    @Published private(set) var videoNativeWidth: Int = 0

    let playbackRateOptions: [Float] = [0.5, 1.0, 2.0, 4.0, 8.0, 10.0]

    let player = AVPlayer()
    let overlaySettings = OverlaySettings()

    var canSaveProject: Bool {
        fitURL != nil ||
            !videoURLs.isEmpty ||
            !textOverlays.isEmpty ||
            !chapterMarkers.isEmpty ||
            !overlaySettings.userThemes.isEmpty ||
            overlaySettings.selectedThemeID != OverlayPreset.defaultPreset.themeID
    }

    var canControlPlayback: Bool {
        videoLoaded && duration > 0 && player.currentItem != nil
    }

    var windowTitle: String {
        projectURL?.deletingPathExtension().lastPathComponent ?? "無題"
    }

    func showError(title: String, message: String) {
        alert = UserFacingAlert(title: title, message: message)
    }

    private func showError(title: String, error: Error, recovery: String? = nil) {
        var details: [String] = []
        details.append(error.localizedDescription)
        if let localizedError = error as? LocalizedError {
            if let failureReason = localizedError.failureReason {
                details.append(failureReason)
            }
            if let recoverySuggestion = localizedError.recoverySuggestion {
                details.append(recoverySuggestion)
            }
        }
        if let recovery {
            details.append(recovery)
        }
        alert = UserFacingAlert(title: title, message: details.joined(separator: "\n\n"))
    }

    private func beginLoading(_ message: String, progress: Double? = nil) {
        loadingMessage = message
        loadingProgress = progress
        isLoading = true
    }

    private func endLoading() {
        isLoading = false
        loadingMessage = nil
        loadingProgress = nil
    }

    private func updateLoading(_ message: String, progress: Double? = nil) {
        loadingMessage = message
        loadingProgress = progress
    }

    private var projectEditedCancellables: Set<AnyCancellable> = []
    private(set) var timeSync: TimeSync?
    private var overlayRenderer: OverlayRenderer?
    private var timeObserver: Any?
    private var playbackEndObserver: NSObjectProtocol?
    private var trimPreviewSeekTask: Task<Void, Never>?
    private var scrollSeekCoarseTask: Task<Void, Never>?
    private var scrollSeekExactTask: Task<Void, Never>?
    private var pendingScrollSeekTarget: TimeInterval?
    private var seekSequence: UInt64 = 0
    private var compositionRebuildTask: Task<Bool, Never>?
    private var compositionRebuildGeneration: UInt64 = 0
    private var didApplyDefaultFITStartAlignment = false
    private var projectSecurityScopedURLs: [URL] = []
    private var refreshedProjectFileReferencesByPath: [String: ProjectFileReference] = [:]
    private(set) var fitDataPoints: [FITDataPoint] = []
    private(set) var fitURLs: [URL] = []
    var fitPointCounts: [Int] {
        fitURLs.map { url in
            fitSources.first { $0.url.standardizedFileURL == url.standardizedFileURL }?.result.dataPoints.count ?? 0
        }
    }
    var fitURL: URL? { fitURLs.first }
    private var fitSources: [(url: URL, result: FITParser.ParseResult)] = []
    private(set) var videoURLs: [URL] = []
    private(set) var videoMetadatas: [VideoMetadata] = []
    private var didInitializeYouTubeDescription = false

    /// Durations of individual video segments, for mapping playback time to segment.
    private var segmentDurations: [TimeInterval] = []

    private static let timelineComparisonEpsilon: TimeInterval = 0.001
    private static let chapterMarkerTimelineWarningPrefix = "動画タイムライン変更により"
    private static let missingCreationDateWarningToken = "撮影日時なし:"
    private static let playbackEndEpsilon: TimeInterval = 0.05
    private static let scrollSeekCoarseDelayNanoseconds: UInt64 = 50_000_000
    private static let scrollSeekExactDelayNanoseconds: UInt64 = 180_000_000
    private static let scrollSeekTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)

    private struct TimelineSegmentSnapshot {
        let identity: String
        let start: TimeInterval
        let duration: TimeInterval

        var end: TimeInterval {
            start + duration
        }

        func contains(_ time: TimeInterval, isLast: Bool) -> Bool {
            let epsilon: TimeInterval = 0.001
            if isLast {
                return time >= start - epsilon && time <= end + epsilon
            }
            return time >= start - epsilon && time < end - epsilon
        }
    }

    init() {
        setupTimeObserver()
        setupProjectEditedObservers()
        #if DEBUG
        Task { await autoLoadDebugFiles() }
        #endif
    }

    #if DEBUG
    /// Auto-load files from command-line arguments or environment for faster debugging.
    /// Usage: --fit /path/to.fit --video /path/to.mp4 --video /path/to2.mp4
    ///        --trim-start 0 --trim-end 0 --text "Overlay text"
    ///        --export-to /path/output.mp4   (optional: auto-start export without save panel)
    private func autoLoadDebugFiles() async {
        let args = ProcessInfo.processInfo.arguments
        var fitPaths: [String] = []
        var videoPaths: [String] = []
        var exportPath: String?
        var trimStart: TimeInterval = 0
        var trimEnd: TimeInterval = 0
        var overlayText: String?
        var overlayPos: TextOverlay.Position = .center
        var overlayFontSize: CGFloat = 48
        var overlayPreset: OverlayPreset?
        var cliOffset: Double?
        var alignFitStart = false

        var i = 1
        while i < args.count {
            switch args[i] {
            case "--fit":
                if i + 1 < args.count { fitPaths.append(args[i + 1]); i += 1 }
            case "--video":
                if i + 1 < args.count { videoPaths.append(args[i + 1]); i += 1 }
            case "--trim-start":
                if i + 1 < args.count, let value = TimeInterval(args[i + 1]) {
                    trimStart = value
                    i += 1
                }
            case "--trim-end":
                if i + 1 < args.count, let value = TimeInterval(args[i + 1]) {
                    trimEnd = value
                    i += 1
                }
            case "--text":
                if i + 1 < args.count { overlayText = args[i + 1]; i += 1 }
            case "--text-pos":
                if i + 1 < args.count {
                    switch args[i + 1] {
                    case "topCenter": overlayPos = .topCenter
                    case "center": overlayPos = .center
                    case "bottomCenter": overlayPos = .bottomCenter
                    default: break
                    }
                    i += 1
                }
            case "--text-size":
                if i + 1 < args.count, let value = Double(args[i + 1]) {
                    overlayFontSize = CGFloat(value)
                    i += 1
                }
            case "--overlay-preset":
                if i + 1 < args.count {
                    overlayPreset = OverlayPreset(rawValue: args[i + 1])
                    i += 1
                }
            case "--export-to":
                if i + 1 < args.count { exportPath = args[i + 1]; i += 1 }
            case "--offset":
                if i + 1 < args.count, let value = Double(args[i + 1]) {
                    cliOffset = value
                    i += 1
                }
            case "--align-fit-start":
                alignFitStart = true
            default: break
            }
            i += 1
        }

        if let overlayPreset {
            overlaySettings.overlayPreset = overlayPreset
        }

        for fp in fitPaths { loadFITFile(url: URL(fileURLWithPath: fp)) }
        for vp in videoPaths {
            await loadVideo(url: URL(fileURLWithPath: vp))
        }

        // Apply a manual sync offset before export (GoPro clock-skew correction).
        if let cliOffset { updateSyncOffset(cliOffset) }
        if alignFitStart { alignFitStartToCurrentFrame() }

        let cliTrimSettings = TrimSettings(startTrim: trimStart, endTrim: trimEnd)
        if trimSettings.isEmpty {
            trimSettings = [cliTrimSettings]
        } else {
            trimSettings = trimSettings.indices.map { _ in cliTrimSettings }
        }

        // Per-segment trim override: --trim-start-N <sec> / --trim-end-N <sec>
        for segIdx in 0..<trimSettings.count {
            if let idx = args.firstIndex(of: "--trim-start-\(segIdx)"),
               idx + 1 < args.count, let v = TimeInterval(args[idx + 1]) {
                trimSettings[segIdx].startTrim = v
            }
            if let idx = args.firstIndex(of: "--trim-end-\(segIdx)"),
               idx + 1 < args.count, let v = TimeInterval(args[idx + 1]) {
                trimSettings[segIdx].endTrim = v
            }
        }

        if let overlayText, !overlayText.isEmpty {
            var overlay = TextOverlay(text: overlayText, startTime: 0, duration: 9999)
            overlay.position = overlayPos
            overlay.fontSize = overlayFontSize
            textOverlays = [overlay]
            overlayRenderer?.textOverlays = [overlay]
        }

        if let ep = exportPath {
            await autoExport(to: URL(fileURLWithPath: ep))
        }
    }

    /// Headless export for CLI testing — bypasses NSSavePanel.
    private func autoExport(to outputURL: URL) async {
        let logURL = URL(fileURLWithPath: "/tmp/avs_export.log")
        // Truncate log on start
        try? "".write(to: logURL, atomically: true, encoding: .utf8)

        guard videoLoaded, fitLoaded,
              let timeSync = timeSync,
              let renderer = overlayRenderer else {
            autoExportLog("[AutoExport] Not ready: videoLoaded=\(videoLoaded) fitLoaded=\(fitLoaded)")
            return
        }

        autoExportLog("[AutoExport] Starting export to \(outputURL.path)")
        let exporter = VideoExporter()
        var config = VideoExporter.ExportConfig(outputURL: outputURL)
        // Honor CLI --width/--height overrides (read from ProcessInfo; default preserved)
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--width"), idx + 1 < args.count, let w = Int(args[idx + 1]) { config.width = w }
        if let idx = args.firstIndex(of: "--height"), idx + 1 < args.count, let h = Int(args[idx + 1]) { config.height = h }
        do {
            if videoURLs.count > 1 {
                try await exporter.exportConcatenated(
                    videoURLs: videoURLs,
                    trimSettings: trimSettings,
                    timeSync: timeSync,
                    overlayRenderer: renderer,
                    config: config,
                    onStatus: { autoExportLog("[AutoExport] \($0)") },
                    progress: { fraction, _ in
                        autoExportLog("[AutoExport] progress: \(Int(fraction * 100))%")
                    }
                )
            } else {
                try await exporter.exportSingleVideo(
                    videoURL: videoURLs[0],
                    timeSync: timeSync,
                    segmentIndex: 0,
                    trimSettings: trimSettings.first ?? TrimSettings(),
                    overlayRenderer: renderer,
                    config: config,
                    progress: { fraction, _ in
                        autoExportLog("[AutoExport] progress: \(Int(fraction * 100))%")
                    }
                )
            }
            autoExportLog("[AutoExport] DONE ✓ \(outputURL.path)")
        } catch {
            autoExportLog("[AutoExport] FAILED: \(error.localizedDescription)")
        }
    }
    #endif

    deinit {
        trimPreviewSeekTask?.cancel()
        scrollSeekCoarseTask?.cancel()
        scrollSeekExactTask?.cancel()
        compositionRebuildTask?.cancel()
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
        }
        for url in projectSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
        }
    }

    // MARK: - Project save/load

    func presentSaveProjectPanel() {
        let panel = makeProjectSavePanel()

        panel.begin { [weak self] response in
            Task { @MainActor in
                guard response == .OK, let url = panel.url else { return }
                self?.saveProject(to: url)
            }
        }
    }

    func presentOpenProjectPanel() {
        if !confirmReplaceEditedProject() {
            return
        }

        let panel = NSOpenPanel()
        panel.title = "プロジェクトを開く"
        panel.allowedContentTypes = [Self.projectFileType]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "保存したプロジェクトを開く"
        panel.prompt = "開く"

        panel.begin { [weak self] response in
            Task { @MainActor in
                guard response == .OK, let url = panel.url else { return }
                await self?.loadProject(from: url)
            }
        }
    }

    func openExternalFiles(_ urls: [URL]) async {
        for url in urls {
            switch url.pathExtension.lowercased() {
            case "avsproj":
                guard confirmReplaceEditedProject() else { return }
                await loadProject(from: url)
            case "avstheme":
                loadOverlayTheme(from: url)
            default:
                showError(
                    title: "対応していないファイル形式です",
                    message: "\(url.lastPathComponent) は読み込めません。対応形式は .avsproj / .avstheme です。"
                )
            }
        }
    }

    func presentImportThemePanel() {
        let panel = NSOpenPanel()
        panel.title = "テーマを読み込み"
        panel.allowedContentTypes = [Self.themeFileType]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = ".avstheme(JSON) テーマファイルを読み込み"
        panel.prompt = "読み込み"

        panel.begin { [weak self] response in
            Task { @MainActor in
                guard response == .OK, let url = panel.url else { return }
                self?.loadOverlayTheme(from: url)
            }
        }
    }

    func presentExportThemePanel() {
        let theme = overlaySettings.selectedTheme
        let panel = NSSavePanel()
        panel.title = "テーマを書き出し"
        panel.allowedContentTypes = [Self.themeFileType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = theme.fileBaseName + ".avstheme"
        panel.message = "選択中のオーバーレイテーマを .avstheme(JSON) として保存"
        panel.prompt = "保存"

        panel.begin { [weak self] response in
            Task { @MainActor in
                guard response == .OK, let url = panel.url else { return }
                self?.saveSelectedOverlayTheme(to: url)
            }
        }
    }

    func loadOverlayTheme(from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access { url.stopAccessingSecurityScopedResource() }
        }

        do {
            let data = try Data(contentsOf: url)
            let theme = try JSONDecoder().decode(OverlayTheme.self, from: data)
            overlaySettings.installUserTheme(theme)
            statusMessage = "テーマ読み込み完了: \(theme.displayName)"
            markProjectEdited()
        } catch {
            showError(
                title: "テーマを読み込めませんでした",
                error: error,
                recovery: ".avstheme JSON の形式とファイルアクセス権を確認してください。"
            )
        }
    }

    func saveSelectedOverlayTheme(to url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access { url.stopAccessingSecurityScopedResource() }
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let theme = overlaySettings.selectedTheme
            let data = try encoder.encode(theme)
            try data.write(to: url, options: .atomic)
            statusMessage = "テーマ書き出し完了: \(url.lastPathComponent)"
        } catch {
            showError(
                title: "テーマを書き出せませんでした",
                error: error,
                recovery: "保存先の空き容量とアクセス権を確認して、もう一度保存してください。"
            )
        }
    }

    @discardableResult
    func saveProject(to url: URL) -> Bool {
        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access { url.stopAccessingSecurityScopedResource() }
        }

        do {
            var bookmarkWarnings: [String] = []
            let fitFiles = fitURLs.map { projectFileReference(for: $0, warnings: &bookmarkWarnings) }
            let videoFiles = videoURLs.map { projectFileReference(for: $0, warnings: &bookmarkWarnings) }
            let document = ProjectDocument(
                version: ProjectDocument.currentVersion,
                fitFile: fitFiles.first,
                fitFiles: fitFiles,
                videoFiles: videoFiles,
                syncOffset: syncOffset,
                trimSettings: trimSettings,
                overlaySettings: OverlaySettingsSnapshot(settings: overlaySettings),
                textOverlays: textOverlays,
                chapterMarkers: chapterMarkers
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(document)
            try data.write(to: url, options: .atomic)
            projectURL = url
            isProjectEdited = false
            refreshedProjectFileReferencesByPath.removeAll()
            projectWarningMessage = warningMessage(from: bookmarkWarnings)
            statusMessage = bookmarkWarnings.isEmpty
                ? "プロジェクト保存完了: \(url.lastPathComponent)"
                : "プロジェクト保存完了（警告あり）: \(url.lastPathComponent)"
            return true
        } catch {
            showError(
                title: "プロジェクトを保存できませんでした",
                error: error,
                recovery: "保存先の空き容量とアクセス権を確認して、もう一度保存してください。"
            )
            return false
        }
    }

    func loadProject(from url: URL) async {
        beginLoading("プロジェクトを読み込み中...")
        defer { endLoading() }

        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access { url.stopAccessingSecurityScopedResource() }
        }

        do {
            let data = try Data(contentsOf: url)
            let document = try JSONDecoder().decode(ProjectDocument.self, from: data)
            let didRefreshBookmarks = await restoreProject(document, sourceName: url.lastPathComponent)
            projectURL = url
            isProjectEdited = didRefreshBookmarks
        } catch {
            showError(
                title: "プロジェクトを読み込めませんでした",
                error: error,
                recovery: ".avsprojファイルが壊れていないか、参照先にアクセスできるか確認してください。"
            )
        }
    }

    private func restoreProject(_ document: ProjectDocument, sourceName: String) async -> Bool {
        resetProjectState()

        var warnings: [String] = []
        var didRefreshStaleBookmarks = false
        if document.version > ProjectDocument.currentVersion {
            warnings.append("新しいプロジェクト形式です")
        }

        for fitFile in document.fitFiles ?? document.fitFile.map({ [$0] }) ?? [] {
            if let url = resolveProjectFile(
                fitFile,
                warnings: &warnings,
                didRefreshStaleBookmarks: &didRefreshStaleBookmarks
            ) {
                loadFITFile(url: url)
                if !fitLoaded {
                    warnings.append("FITを読み込めません: \(url.lastPathComponent)")
                }
            }
        }

        document.overlaySettings.apply(to: overlaySettings)
        syncOffset = document.syncOffset

        let reader = VideoMetadataReader()
        for (index, file) in document.videoFiles.enumerated() {
            guard let url = resolveProjectFile(
                file,
                warnings: &warnings,
                didRefreshStaleBookmarks: &didRefreshStaleBookmarks
            ) else { continue }
            loadingMessage = "動画を読み込み中... \(index + 1) / \(document.videoFiles.count)"

            do {
                let metadata = try await reader.read(url: url)
                videoURLs.append(url)
                videoMetadatas.append(metadata)
                if index < document.trimSettings.count {
                    trimSettings.append(document.trimSettings[index])
                } else {
                    trimSettings.append(TrimSettings())
                }
            } catch {
                warnings.append("動画を読み込めません: \(url.lastPathComponent)")
            }
        }

        segmentDurations = videoMetadatas.map { $0.duration }
        videoLoaded = !videoURLs.isEmpty
        updateNativeVideoWidth()
        setupTimeSync()
        warnings.append(contentsOf: missingCreationDateWarnings())

        textOverlays = document.textOverlays
        chapterMarkers = document.chapterMarkers.sorted { $0.time < $1.time }

        if videoLoaded {
            if await rebuildComposition() {
                overlayRenderer?.textOverlays = textOverlays
                overlayRenderer?.trackSegments = trackSegments
                overlayRenderer?.allDataPoints = fitDataPoints
                overlayRenderer?.buildElevationGainCache()
            } else {
                warnings.append("動画タイムラインを復元できませんでした")
            }
        }

        seek(to: 0)
        didApplyDefaultFITStartAlignment = true
        projectWarningMessage = warningMessage(from: warnings)
        statusMessage = "プロジェクト読み込み完了: \(sourceName)"
        return didRefreshStaleBookmarks
    }

    private func resetProjectState() {
        cancelPendingSeekTasks()
        cancelCurrentRebuild()
        stopAccessingProjectResources()
        player.pause()
        observePlaybackEnd(for: nil)
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        currentTime = 0
        isSeeking = false
        duration = 0
        liveOverlayFrame = nil
        currentCoordinate = nil
        trackSegments = []
        fitDataPoints = []
        fitLoaded = false
        videoLoaded = false
        fitURLs = []
        fitSources = []
        videoURLs = []
        videoMetadatas = []
        trimSettings = []
        textOverlays = []
        chapterMarkers = []
        youtubeDescription = ""
        invalidateGPSAlignment()
        syncOffset = 0
        timeSync = nil
        timelineProfiles.removeAll()
        overlayRenderer = nil
        segmentDurations = []
        videoNativeWidth = 0
        projectWarningMessage = nil
        projectURL = nil
        isProjectEdited = false
        didApplyDefaultFITStartAlignment = false
        didInitializeYouTubeDescription = false
        refreshedProjectFileReferencesByPath.removeAll()
    }

    func confirmCloseEditedProject() -> Bool {
        confirmInterruptExportIfNeeded(
            informativeText: "このウィンドウを閉じるかアプリを終了すると、進行中のエクスポートが中断され、作成中の動画が失われる可能性があります。",
            continueButtonTitle: "続行"
        ) && confirmSaveDiscardOrCancelEditedProject(clearsEditedStateOnDiscard: true)
    }

    private func confirmReplaceEditedProject() -> Bool {
        confirmInterruptExportIfNeeded(
            informativeText: "別のプロジェクトを開くと、進行中のエクスポートが中断され、作成中の動画が失われる可能性があります。",
            continueButtonTitle: "開く"
        ) && confirmSaveDiscardOrCancelEditedProject(clearsEditedStateOnDiscard: false)
    }

    private func confirmInterruptExportIfNeeded(
        informativeText: String,
        continueButtonTitle: String
    ) -> Bool {
        guard isExporting else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "エクスポート中です"
        alert.informativeText = informativeText
        alert.addButton(withTitle: continueButtonTitle)
        alert.addButton(withTitle: "キャンセル")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmSaveDiscardOrCancelEditedProject(clearsEditedStateOnDiscard: Bool) -> Bool {
        guard isProjectEdited else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "変更内容を保存しますか？"
        alert.informativeText = "保存していない編集内容があります。保存しない場合、変更は破棄されます。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "破棄")
        alert.addButton(withTitle: "キャンセル")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return saveProjectToExistingURLOrPrompt()
        case .alertSecondButtonReturn:
            if clearsEditedStateOnDiscard {
                isProjectEdited = false
            }
            return true
        default:
            return false
        }
    }

    private func saveProjectToExistingURLOrPrompt() -> Bool {
        if let projectURL {
            return saveProject(to: projectURL)
        }

        let panel = makeProjectSavePanel()
        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }
        return saveProject(to: url)
    }

    private func makeProjectSavePanel() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.title = "プロジェクトを保存"
        panel.allowedContentTypes = [Self.projectFileType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultProjectFileName()
        panel.message = "編集状態をプロジェクトとして保存"
        panel.prompt = "保存"
        return panel
    }

    private func resolveProjectFile(
        _ reference: ProjectFileReference,
        warnings: inout [String],
        didRefreshStaleBookmarks: inout Bool
    ) -> URL? {
        let resolved = reference.resolve()
        if resolved.isStale {
            warnings.append("参照情報が古くなっています: \(resolved.url.lastPathComponent)")
        }
        if resolved.usesSecurityScope,
           resolved.url.startAccessingSecurityScopedResource() {
            projectSecurityScopedURLs.append(resolved.url)
        }

        guard FileManager.default.fileExists(atPath: resolved.url.path) else {
            warnings.append("見つかりません: \(reference.displayName)")
            return nil
        }
        if resolved.isStale,
           let refreshedReference = ProjectFileReference.refreshedBookmarkReference(
               for: resolved.url,
               warnings: &warnings
           ) {
            refreshedProjectFileReferencesByPath[resolved.url.path] = refreshedReference
            didRefreshStaleBookmarks = true
            warnings.append("参照情報を更新しました: \(resolved.url.lastPathComponent)")
        }
        return resolved.url
    }

    private func projectFileReference(for url: URL, warnings: inout [String]) -> ProjectFileReference {
        var reference = ProjectFileReference(url: url, warnings: &warnings)
        if reference.bookmarkData == nil,
           let refreshedReference = refreshedProjectFileReferencesByPath[url.path],
           refreshedReference.bookmarkData != nil {
            reference.bookmarkData = refreshedReference.bookmarkData
        }
        return reference
    }

    private func stopAccessingProjectResources() {
        for url in projectSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        projectSecurityScopedURLs.removeAll()
    }

    private func warningMessage(from warnings: [String]) -> String? {
        guard !warnings.isEmpty else { return nil }
        let visible = warnings.prefix(3).joined(separator: " / ")
        let hiddenCount = warnings.count - 3
        if hiddenCount > 0 {
            return "警告: \(visible) ほか\(hiddenCount)件"
        }
        return "警告: \(visible)"
    }

    private func missingCreationDateWarnings() -> [String] {
        zip(videoURLs, videoMetadatas).compactMap { url, metadata in
            guard metadata.creationDate == nil else { return nil }
            return "\(Self.missingCreationDateWarningToken) \(url.lastPathComponent)"
        }
    }

    private func refreshMissingCreationDateWarning() {
        let warnings = missingCreationDateWarnings()
        guard !warnings.isEmpty else {
            if projectWarningMessage?.contains(Self.missingCreationDateWarningToken) == true {
                projectWarningMessage = nil
            }
            return
        }
        projectWarningMessage = warningMessage(from: warnings)
    }

    private func defaultProjectFileName() -> String {
        let baseName = videoURLs.first?.deletingPathExtension().lastPathComponent ?? "ActivityVideoStudio"
        return baseName + ".avsproj"
    }

    private static let projectFileType = UTType(exportedAs: "com.activityvideostudio.project", conformingTo: .json)
    private static let themeFileType = UTType(exportedAs: "com.activityvideostudio.theme", conformingTo: .json)

    // MARK: - File loading

    func loadFITFile(url: URL) {
        do {
            let parser = FITParser()
            let result = try parser.parse(url: url)
            guard !result.dataPoints.isEmpty else {
                showError(
                    title: "FITを読み込めませんでした",
                    message: "\(url.lastPathComponent) にデータポイントがありません。別のFITファイルを選択してください。"
                )
                return
            }
            guard !fitURLs.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) else { return }
            let wasEmpty = fitSources.isEmpty
            fitSources.append((url, result))
            let merged = FITMerger.merge(fitSources.map { FITMerger.Source(dataPoints: $0.result.dataPoints, hrZoneConfig: $0.result.hrZoneConfig) })
            fitDataPoints = merged.dataPoints
            fitLoaded = !fitDataPoints.isEmpty
            fitURLs = merged.chronologicalSourceIndices.map { fitSources[$0].url }

            // Apply HR zones from FIT
            if let zoneConfig = merged.hrZoneConfig {
                overlaySettings.z1Max = zoneConfig.z1Max
                overlaySettings.z2Max = zoneConfig.z2Max
                overlaySettings.z3Max = zoneConfig.z3Max
                overlaySettings.z4Max = zoneConfig.z4Max
                statusMessage = "FIT: \(fitDataPoints.count) データポイント, HR Zone: max \(zoneConfig.maxHeartRate)bpm"
            }

            trackSegments = FITMerger.trackSegments(from: fitDataPoints)

            setupTimeSync()
            if wasEmpty { applyDefaultFITStartAlignmentIfPossible() }

            // Update renderer if already exists
            if let renderer = overlayRenderer {
                renderer.allDataPoints = fitDataPoints
                renderer.trackSegments = trackSegments
                renderer.buildElevationGainCache()
            }

            statusMessage = "FIT: \(fitDataPoints.count) データポイント読み込み完了"
            markProjectEdited()
        } catch {
            showError(
                title: "FITを読み込めませんでした",
                error: error,
                recovery: "対応している.fitファイルか確認してください。"
            )
        }
    }

    func removeFIT(at index: Int) {
        guard fitURLs.indices.contains(index) else { return }
        let url = fitURLs.remove(at: index)
        fitSources.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
        let merged = FITMerger.merge(fitSources.map { FITMerger.Source(dataPoints: $0.result.dataPoints, hrZoneConfig: $0.result.hrZoneConfig) })
        fitDataPoints = merged.dataPoints; fitLoaded = !fitDataPoints.isEmpty
        trackSegments = FITMerger.trackSegments(from: fitDataPoints)
        setupTimeSync(); markProjectEdited()
    }

    func loadVideo(url: URL) async {
        let markerTimelineBeforeLoad = makeTimelineSnapshot()
        beginLoading("動画を読み込み中...")
        defer { endLoading() }

        let reader = VideoMetadataReader()
        do {
            try await appendVideo(url: url, reader: reader)
            await finishVideoLoading(markerTimelineBeforeChange: markerTimelineBeforeLoad)
        } catch {
            showError(
                title: "動画を読み込めませんでした",
                error: error,
                recovery: "対応形式は .mp4 / .mov / .m4v です。ファイルが破損していないか確認してください。"
            )
        }
    }

    func loadVideos(urls: [URL]) async {
        guard !urls.isEmpty else { return }
        guard urls.count > 1 else {
            await loadVideo(url: urls[0])
            return
        }

        let markerTimelineBeforeLoad = makeTimelineSnapshot()
        beginLoading("0 / \(urls.count) 本 読み込み中...", progress: 0)
        defer { endLoading() }

        let reader = VideoMetadataReader()
        var loadedCount = 0
        var failedNames: [String] = []

        for (index, url) in urls.enumerated() {
            updateLoading(
                "\(index + 1) / \(urls.count) 本 読み込み中...",
                progress: Double(index) / Double(urls.count)
            )

            do {
                try await appendVideo(url: url, reader: reader)
                loadedCount += 1
                updateLoading(
                    "\(index + 1) / \(urls.count) 本 読み込み中...",
                    progress: Double(index + 1) / Double(urls.count)
                )
            } catch {
                failedNames.append(url.lastPathComponent)
            }
        }

        guard loadedCount > 0 else {
            showError(
                title: "動画を読み込めませんでした",
                message: "ドロップされた動画を読み込めませんでした。対応形式は .mp4 / .mov / .m4v です。ファイルが破損していないか確認してください。"
            )
            return
        }

        await finishVideoLoading(
            loadedCount: loadedCount,
            requestedCount: urls.count,
            markerTimelineBeforeChange: markerTimelineBeforeLoad
        )

        if !failedNames.isEmpty {
            showError(
                title: "一部の動画を読み込めませんでした",
                message: "\(failedNames.joined(separator: ", ")) を読み込めませんでした。ファイルが破損していないか確認してください。"
            )
        }
    }

    private func appendVideo(url: URL, reader: VideoMetadataReader) async throws {
        let metadata = try await reader.read(url: url)
        videoURLs.append(url)
        videoMetadatas.append(metadata)
        trimSettings.append(TrimSettings())
    }

    private func finishVideoLoading(
        loadedCount: Int? = nil,
        requestedCount: Int? = nil,
        markerTimelineBeforeChange: [TimelineSegmentSnapshot]? = nil
    ) async {
        sortVideosByCreationDate()
        if let markerTimelineBeforeChange {
            remapChapterMarkers(from: markerTimelineBeforeChange)
        }
        videoLoaded = true
        setupTimeSync()
        refreshMissingCreationDateWarning()

        guard await rebuildComposition() else { return }
        applyDefaultFITStartAlignmentIfPossible()

        statusMessage = videoLoadStatusMessage(loadedCount: loadedCount, requestedCount: requestedCount)
        markProjectEdited()
    }

    private func videoLoadStatusMessage(loadedCount: Int? = nil, requestedCount: Int? = nil) -> String {
        let loadSummary: String
        if let loadedCount, let requestedCount, requestedCount > 1 {
            if loadedCount == requestedCount {
                loadSummary = "\(loadedCount)本 読み込み完了"
            } else {
                loadSummary = "\(loadedCount) / \(requestedCount)本 読み込み完了"
            }
        } else {
            loadSummary = "動画読み込み完了"
        }

        var message = "\(loadSummary) (\(videoURLs.count)本, 合計 \(formatDuration(duration)))"
        if let ts = timeSync, let firstSeg = ts.firstSyncedSegment,
           let fitStart = ts.activityStartTime,
           let firstSegmentStart = firstSeg.fitStartTime {
            let offset = fitStart.timeIntervalSince(firstSegmentStart)
            if offset > 0 {
                message += " | FIT記録開始: \(formatDuration(offset))後"
            }
        }
        return message
    }

    /// Sort videos chronologically.
    /// GoPro chaptered files share the same creationDate, so use filename as tiebreaker.
    /// GoPro naming: GXnnXXXX.MP4 where nn = chapter number.
    private func sortVideosByCreationDate() {
        let indices = videoURLs.indices.sorted { a, b in
            let dateA = videoMetadatas[a].creationDate ?? .distantPast
            let dateB = videoMetadatas[b].creationDate ?? .distantPast
            if dateA != dateB { return dateA < dateB }
            return videoURLs[a].lastPathComponent < videoURLs[b].lastPathComponent
        }
        videoURLs = indices.map { videoURLs[$0] }
        videoMetadatas = indices.map { videoMetadatas[$0] }
        trimSettings = indices.map { trimSettings[$0] }
        segmentDurations = videoMetadatas.map { $0.duration }
        updateNativeVideoWidth()
    }

    private func makeTimelineSnapshot() -> [TimelineSegmentSnapshot] {
        var cursor: TimeInterval = 0
        var occurrenceCounts: [String: Int] = [:]

        return zip(videoURLs, videoMetadatas).map { url, metadata in
            let baseIdentity = timelineSegmentIdentity(url: url, metadata: metadata)
            let occurrence = occurrenceCounts[baseIdentity, default: 0]
            occurrenceCounts[baseIdentity] = occurrence + 1
            defer { cursor += metadata.duration }

            return TimelineSegmentSnapshot(
                identity: "\(baseIdentity)#\(occurrence)",
                start: cursor,
                duration: metadata.duration
            )
        }
    }

    private func timelineSegmentIdentity(url: URL, metadata: VideoMetadata) -> String {
        let creationTime = metadata.creationDate?.timeIntervalSinceReferenceDate ?? Double.nan
        return [
            url.standardizedFileURL.path,
            String(format: "%.6f", metadata.duration),
            String(format: "%.6f", creationTime)
        ].joined(separator: "|")
    }

    private func segment(containing time: TimeInterval, in segments: [TimelineSegmentSnapshot]) -> TimelineSegmentSnapshot? {
        for (index, segment) in segments.enumerated() {
            if segment.contains(time, isLast: index == segments.count - 1) {
                return segment
            }
        }
        return nil
    }

    private func remapChapterMarkers(from oldSegments: [TimelineSegmentSnapshot]) {
        guard !chapterMarkers.isEmpty, !oldSegments.isEmpty else { return }

        let newSegments = makeTimelineSnapshot()
        guard !newSegments.isEmpty else {
            let droppedCount = chapterMarkers.count
            chapterMarkers.removeAll()
            warnAboutDroppedChapterMarkers(droppedCount)
            return
        }

        var droppedCount = 0
        var didMoveMarker = false
        var remappedMarkers: [ChapterMarker] = []

        for marker in chapterMarkers {
            guard let oldSegment = segment(containing: marker.time, in: oldSegments),
                  let newSegment = newSegments.first(where: { $0.identity == oldSegment.identity }) else {
                droppedCount += 1
                continue
            }

            let localTime = min(max(marker.time - oldSegment.start, 0), oldSegment.duration)
            guard localTime <= newSegment.duration + Self.timelineComparisonEpsilon else {
                droppedCount += 1
                continue
            }

            var remappedMarker = marker
            remappedMarker.time = newSegment.start + min(localTime, newSegment.duration)
            if abs(remappedMarker.time - marker.time) > Self.timelineComparisonEpsilon {
                didMoveMarker = true
            }
            remappedMarkers.append(remappedMarker)
        }

        if droppedCount > 0 || didMoveMarker {
            chapterMarkers = remappedMarkers.sorted { $0.time < $1.time }
        }
        if droppedCount > 0 {
            warnAboutDroppedChapterMarkers(droppedCount)
        }
    }

    private func warnAboutDroppedChapterMarkers(_ count: Int) {
        let message = count == 1
            ? "\(Self.chapterMarkerTimelineWarningPrefix)、対応する動画がないチャプターマーカーを1件削除しました"
            : "\(Self.chapterMarkerTimelineWarningPrefix)、対応する動画がないチャプターマーカーを\(count)件削除しました"
        projectWarningMessage = message
        statusMessage = message
    }

    private func clearChapterMarkerTimelineWarning() {
        if projectWarningMessage?.hasPrefix(Self.chapterMarkerTimelineWarningPrefix) == true {
            projectWarningMessage = nil
        }
        if statusMessage?.hasPrefix(Self.chapterMarkerTimelineWarningPrefix) == true {
            statusMessage = nil
        }
    }

    /// Remove a video at the given index.
    func removeVideo(at index: Int, undoManager: UndoManager? = nil) {
        guard index < videoURLs.count else { return }
        cancelPendingSeekTasks()
        cancelCurrentRebuild()
        player.pause()
        isPlaying = false
        observePlaybackEnd(for: nil)
        player.replaceCurrentItem(with: nil)

        let markerTimelineBeforeRemoval = makeTimelineSnapshot()
        let chapterMarkersBeforeRemoval = chapterMarkers
        let removedURL = videoURLs.remove(at: index)
        let removedMetadata = videoMetadatas.remove(at: index)
        let removedTrim = trimSettings.remove(at: index)
        undoManager?.registerUndo(withTarget: self) { target in
            Task { @MainActor in
                target.insertVideo(
                    removedURL,
                    metadata: removedMetadata,
                    trim: removedTrim,
                    at: index,
                    restoringChapterMarkers: chapterMarkersBeforeRemoval
                )
            }
        }
        undoManager?.setActionName("動画削除")

        segmentDurations = videoMetadatas.map { $0.duration }
        duration = segmentDurations.reduce(0, +)
        currentTime = min(currentTime, duration)
        videoLoaded = !videoURLs.isEmpty
        remapChapterMarkers(from: markerTimelineBeforeRemoval)
        if !videoLoaded {
            resetSyncOffsetForAutomaticAlignment()
        }
        updateNativeVideoWidth()
        setupTimeSync()
        refreshMissingCreationDateWarning()
        if videoLoaded {
            Task { await rebuildComposition() }
        } else {
            duration = 0
            currentTime = 0
            liveOverlayFrame = nil
            overlayRenderer = nil
        }
        markProjectEdited()
    }

    private func insertVideo(
        _ url: URL,
        metadata: VideoMetadata,
        trim: TrimSettings,
        at index: Int,
        restoringChapterMarkers restoredChapterMarkers: [ChapterMarker]? = nil
    ) {
        cancelPendingSeekTasks()
        let markerTimelineBeforeInsertion = makeTimelineSnapshot()
        let insertionIndex = min(max(index, 0), videoURLs.count)
        videoURLs.insert(url, at: insertionIndex)
        videoMetadatas.insert(metadata, at: insertionIndex)
        trimSettings.insert(trim, at: insertionIndex)
        segmentDurations = videoMetadatas.map { $0.duration }
        duration = segmentDurations.reduce(0, +)
        videoLoaded = true
        if let restoredChapterMarkers {
            chapterMarkers = restoredChapterMarkers.sorted { $0.time < $1.time }
            clearChapterMarkerTimelineWarning()
        } else {
            remapChapterMarkers(from: markerTimelineBeforeInsertion)
        }
        updateNativeVideoWidth()
        setupTimeSync()
        refreshMissingCreationDateWarning()
        Task {
            guard await rebuildComposition() else { return }
            applyDefaultFITStartAlignmentIfPossible()
        }
        markProjectEdited()
    }

    // MARK: - Composition

    /// Build or rebuild AVMutableComposition from all loaded videos.
    @discardableResult
    private func rebuildComposition() async -> Bool {
        compositionRebuildTask?.cancel()
        compositionRebuildGeneration &+= 1
        let generation = compositionRebuildGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.buildComposition(generation: generation)
        }
        compositionRebuildTask = task
        let result = await task.value
        if compositionRebuildGeneration == generation {
            compositionRebuildTask = nil
        }
        return result
    }

    private func cancelCurrentRebuild() {
        compositionRebuildTask?.cancel()
        compositionRebuildTask = nil
        compositionRebuildGeneration &+= 1
    }

    private func buildComposition(generation: UInt64) async -> Bool {
        let urls = videoURLs
        let durations = segmentDurations
        let dataPoints = fitDataPoints
        let trackSegments = trackSegments

        guard !urls.isEmpty else {
            guard isCurrentRebuild(generation) else { return false }
            observePlaybackEnd(for: nil)
            player.replaceCurrentItem(with: nil)
            duration = 0
            overlayRenderer = nil
            return true
        }

        do {
            if urls.count == 1 {
                // Single video: play directly
                let url = urls[0]
                let item = AVPlayerItem(url: url)

                let tracks = try await AVURLAsset(url: url).load(.tracks)
                try Task.checkCancellation()
                var videoSize: CGSize?
                if let videoTrack = tracks.first(where: { $0.mediaType == .video }) {
                    videoSize = try await videoTrack.load(.naturalSize)
                }
                try Task.checkCancellation()
                guard isCurrentRebuild(generation) else { return false }

                player.replaceCurrentItem(with: item)
                observePlaybackEnd(for: item)
                duration = durations.first ?? 0
                currentTime = min(currentTime, duration)
                configureOverlayRenderer(
                    videoSize: videoSize,
                    dataPoints: dataPoints,
                    trackSegments: trackSegments
                )
            } else {
                // Multiple videos: compose into one timeline
                let composition = AVMutableComposition()
                let videoCompositionTrack = composition.addMutableTrack(
                    withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
                )
                let audioCompositionTrack = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                )

                var insertTime = CMTime.zero
                var firstVideoSize: CGSize?

                for url in urls {
                    try Task.checkCancellation()
                    let asset = AVURLAsset(url: url)
                    let tracks = try await asset.load(.tracks)
                    let assetDuration = try await asset.load(.duration)
                    let timeRange = CMTimeRange(start: .zero, duration: assetDuration)

                    if let vTrack = tracks.first(where: { $0.mediaType == .video }) {
                        try videoCompositionTrack?.insertTimeRange(timeRange, of: vTrack, at: insertTime)
                        if firstVideoSize == nil {
                            firstVideoSize = try await vTrack.load(.naturalSize)
                        }
                    }
                    if let aTrack = tracks.first(where: { $0.mediaType == .audio }) {
                        try audioCompositionTrack?.insertTimeRange(timeRange, of: aTrack, at: insertTime)
                    }
                    insertTime = CMTimeAdd(insertTime, assetDuration)
                }
                try Task.checkCancellation()

                let item = AVPlayerItem(asset: composition)
                guard isCurrentRebuild(generation) else { return false }

                player.replaceCurrentItem(with: item)
                observePlaybackEnd(for: item)
                duration = CMTimeGetSeconds(insertTime)
                currentTime = min(currentTime, duration)

                configureOverlayRenderer(
                    videoSize: firstVideoSize,
                    dataPoints: dataPoints,
                    trackSegments: trackSegments
                )
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard isCurrentRebuild(generation) else { return false }
            showError(
                title: "動画タイムラインを作成できませんでした",
                error: error,
                recovery: "動画ファイルの読み込み権限と空き容量を確認してください。"
            )
            return false
        }
    }

    private func isCurrentRebuild(_ generation: UInt64) -> Bool {
        !Task.isCancelled && compositionRebuildGeneration == generation
    }

    private func configureOverlayRenderer(
        videoSize: CGSize?,
        dataPoints: [FITDataPoint],
        trackSegments: [[CLLocationCoordinate2D]]
    ) {
        guard let videoSize else {
            overlayRenderer = nil
            return
        }

        overlayRenderer = OverlayRenderer(videoSize: videoSize, settings: overlaySettings)
        overlayRenderer?.allDataPoints = dataPoints
        overlayRenderer?.trackSegments = trackSegments
        overlayRenderer?.buildElevationGainCache()
    }

    // MARK: - Playback controls

    func pausePlayback() {
        player.pause()
        isPlaying = false
    }

    func togglePlayback() {
        if isPlaying {
            pausePlayback()
            return
        }

        guard canControlPlayback, player.currentItem != nil else {
            isPlaying = false
            return
        }

        if isAtPlaybackEnd {
            performSeek(
                to: trimmedTimelineStart(),
                tolerance: .zero,
                finishSeeking: true,
                resumePlaybackAfterSeek: true
            )
            return
        }

        startPlayback()
    }

    private func startPlayback() {
        guard canControlPlayback, player.currentItem != nil else {
            isPlaying = false
            return
        }

        // Clear only stale/manual seeking here. In-flight seeks keep observer
        // updates suppressed until their completion callback runs.
        if !isSeeking {
            currentTime = clampedSeekTime(currentTime)
        }
        player.rate = playbackRate
        isPlaying = true
    }

    private var isAtPlaybackEnd: Bool {
        guard duration > 0 else { return false }
        let playerSeconds = CMTimeGetSeconds(player.currentTime())
        let observedTime = playerSeconds.isFinite ? max(currentTime, playerSeconds) : currentTime
        return observedTime >= duration - Self.playbackEndEpsilon
    }

    private func observePlaybackEnd(for item: AVPlayerItem?) {
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
            self.playbackEndObserver = nil
        }

        guard let item else { return }
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handlePlaybackEnded()
            }
        }
    }

    private func handlePlaybackEnded() {
        guard videoLoaded else { return }
        player.pause()
        isPlaying = false
        seek(to: trimmedTimelineStart())
    }

    func beginSeeking() {
        guard canControlPlayback else { return }
        cancelPendingSeekTasks()
        isSeeking = true
    }

    func seek(to time: TimeInterval) {
        cancelPendingSeekTasks()
        performSeek(to: time, tolerance: .zero, finishSeeking: true)
    }

    func previewTrimSeek(to time: TimeInterval) {
        guard canControlPlayback, player.currentItem != nil else { return }
        cancelScrollSeekTasks()
        seekSequence &+= 1
        let target = clampedSeekTime(time)
        currentTime = target
        isSeeking = true

        // Preview seeks use a loose tolerance so the player can settle on a nearby
        // keyframe instead of decoding to an exact frame. On a multi-hour
        // composition an exact (.zero) seek costs seconds of decode, so the exact
        // frame is deferred to commitTrimSeek (drag release / field commit). This
        // is what kept the trim slider feeling heavy on long videos.
        trimPreviewSeekTask?.cancel()
        trimPreviewSeekTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                // finishSeeking: true clears isSeeking once the preview lands. The
                // previous version left it false, so a trim drag could leave
                // isSeeking stuck true and freeze the overlay during playback
                // (the periodic time observer skips updates while seeking).
                self?.performSeek(
                    to: target,
                    tolerance: CMTime(seconds: 0.5, preferredTimescale: 600),
                    finishSeeking: true
                )
                self?.trimPreviewSeekTask = nil
            }
        }
    }

    func commitTrimSeek(to time: TimeInterval) {
        cancelPendingSeekTasks()
        performSeek(to: time, tolerance: .zero, finishSeeking: true)
    }

    func seekToTrimmedTime(_ time: TimeInterval) {
        seek(to: absoluteTime(forTrimmed: time))
    }

    func seekBy(_ seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func scrollSeekBy(_ seconds: TimeInterval) {
        guard canControlPlayback, player.currentItem != nil, seconds != 0 else { return }
        trimPreviewSeekTask?.cancel()
        trimPreviewSeekTask = nil
        seekSequence &+= 1

        let base = pendingScrollSeekTarget ?? currentTime
        let target = clampedSeekTime(base + seconds)
        pendingScrollSeekTarget = target
        currentTime = target
        isSeeking = true
        updateOverlay()
        scheduleScrollSeek(to: target)
    }

    private func scheduleScrollSeek(to target: TimeInterval) {
        scrollSeekCoarseTask?.cancel()
        scrollSeekCoarseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.scrollSeekCoarseDelayNanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.pendingScrollSeekTarget == target else {
                    return
                }
                self.performSeek(
                    to: target,
                    tolerance: Self.scrollSeekTolerance,
                    finishSeeking: false
                )
                self.scrollSeekCoarseTask = nil
            }
        }

        scrollSeekExactTask?.cancel()
        scrollSeekExactTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.scrollSeekExactDelayNanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      let finalTarget = self.pendingScrollSeekTarget else {
                    return
                }
                self.pendingScrollSeekTarget = nil
                self.scrollSeekCoarseTask?.cancel()
                self.scrollSeekCoarseTask = nil
                self.scrollSeekExactTask = nil
                self.performSeek(to: finalTarget, tolerance: .zero, finishSeeking: true)
            }
        }
    }

    private func cancelPendingSeekTasks() {
        trimPreviewSeekTask?.cancel()
        trimPreviewSeekTask = nil
        cancelScrollSeekTasks()
        seekSequence &+= 1
        isSeeking = false
    }

    private func cancelScrollSeekTasks() {
        scrollSeekCoarseTask?.cancel()
        scrollSeekCoarseTask = nil
        scrollSeekExactTask?.cancel()
        scrollSeekExactTask = nil
        pendingScrollSeekTarget = nil
    }

    func skipForward(_ seconds: TimeInterval = 5) {
        seekBy(seconds)
    }

    func skipBackward(_ seconds: TimeInterval = 5) {
        seekBy(-seconds)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        player.rate = isPlaying ? rate : 0
    }

    func cyclePlaybackRate() {
        if let idx = playbackRateOptions.firstIndex(of: playbackRate) {
            setPlaybackRate(playbackRateOptions[(idx + 1) % playbackRateOptions.count])
        } else {
            setPlaybackRate(1.0)
        }
    }

    /// Seek to the start of trimmed content.
    func seekToTrimStart() {
        seek(to: trimmedTimelineStart())
    }

    private func trimmedTimelineStart() -> TimeInterval {
        absoluteTime(forTrimmed: 0)
    }

    private func clampedSeekTime(_ time: TimeInterval) -> TimeInterval {
        guard duration > 0 else { return max(0, time) }
        return min(max(time, 0), duration)
    }

    private func performSeek(
        to time: TimeInterval,
        tolerance: CMTime,
        finishSeeking: Bool,
        resumePlaybackAfterSeek: Bool = false
    ) {
        guard canControlPlayback, player.currentItem != nil else {
            currentTime = 0
            isSeeking = false
            isPlaying = false
            liveOverlayFrame = nil
            currentCoordinate = nil
            return
        }

        let target = clampedSeekTime(time)
        currentTime = target
        isSeeking = true
        seekSequence &+= 1
        let sequence = seekSequence
        let cmTime = CMTime(seconds: target, preferredTimescale: 600)
        updateOverlay()

        player.seek(to: cmTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekSequence == sequence else { return }
                self.currentTime = target
                if finishSeeking {
                    self.isSeeking = false
                }
                self.updateOverlay()
                if resumePlaybackAfterSeek && finished {
                    self.startPlayback()
                }
            }
        }
    }

    func alignCameraGPS() async {
        guard !isAligningGPS else { return }
        let generation = gpsAlignmentGeneration
        let videos = videoMetadatas
        let activity = fitDataPoints
        isAligningGPS = true
        defer { isAligningGPS = false }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let samples = try videos.map { try CameraGPSReader.read(url: $0.url) }
                return CameraGPSAlignment.calculate(videos: videos, samples: samples, activity: activity)
            }.value
            guard generation == gpsAlignmentGeneration else { return }
            guard let result else {
                gpsAlignmentMessage = "カメラのGPS記録がありません（GPS5の有効な時刻・座標と撮影日時が必要です）。同期は変更していません"
                return
            }
            if result.needsConfirmation {
                pendingGPSAlignment = result
            } else {
                applyGPSAlignment(result)
            }
        } catch {
            guard generation == gpsAlignmentGeneration else { return }
            gpsAlignmentMessage = "カメラのGPSを読み取れませんでした: \(error.localizedDescription)。同期は変更していません"
        }
    }

    func applyGPSAlignment(_ result: CameraGPSAlignment.Result) {
        let previous = syncOffset
        updateSyncOffset(result.offsetSeconds)
        gpsPreviousOffset = previous
        gpsAlignmentMessage = result.summary
    }

    func undoGPSAlignment() {
        guard let previous = gpsPreviousOffset else { return }
        updateSyncOffset(previous)
        gpsAlignmentMessage = "GPS補正前の値に戻しました"
    }

    private func invalidateGPSAlignment() {
        gpsAlignmentGeneration += 1
        pendingGPSAlignment = nil
        gpsAlignmentMessage = nil
        gpsPreviousOffset = nil
    }

    func updateSyncOffset(_ offset: Double) {
        invalidateGPSAlignment()
        syncOffset = offset
        // Rebuild every segment so the offset applies uniformly across all
        // chapters (not just segment 0). Cheap: only a handful of segments.
        if timeSync != nil { setupTimeSync() }
        updateOverlay()
    }

    /// Map the FIT activity start (0:00 / 0 km) onto the frame currently shown in
    /// the preview. Scrub to the moment the activity actually begins (e.g. crossing
    /// the start line), press this, then fine-tune with the ± nudge controls.
    /// Also handles a large clock offset in one step — e.g. a GoPro whose date was
    /// never set records a 2016 timestamp while the activity is years later.
    /// At playback position 0 this is equivalent to aligning the video start to the
    /// FIT start (the behavior used by the headless --align-fit-start path).
    func alignFitStartToCurrentFrame() {
        guard let creationDate = videoMetadatas.first?.creationDate else {
            showError(
                title: "同期できません",
                message: "動画の撮影時刻を読み取れませんでした。別の動画を読み込むか、手動で同期オフセットを調整してください。"
            )
            return
        }
        guard let fitStart = fitDataPoints.first?.timestamp else {
            showError(
                title: "同期できません",
                message: "FITの開始時刻がありません。データポイントを含むFITファイルを読み込んでください。"
            )
            return
        }
        // Offset so the FIT start lands on the current playback position: at global
        // time `currentTime` the mapped FIT time = creationDate + syncOffset + currentTime,
        // and we want that to equal fitStart.
        updateSyncOffset(fitStart.timeIntervalSince(creationDate) - currentTime)
        statusMessage = "再生位置を活動開始（0:00 / 0km）に合わせました"
    }

    private func applyDefaultFITStartAlignmentIfPossible() {
        guard !didApplyDefaultFITStartAlignment,
              videoLoaded,
              fitLoaded,
              let videoTimeline = videoTimelineRange(),
              let fitStart = fitDataPoints.first?.timestamp,
              let fitEnd = fitDataPoints.last?.timestamp else {
            return
        }

        didApplyDefaultFITStartAlignment = true
        let timelinesOverlap = videoTimeline.start <= fitEnd && fitStart <= videoTimeline.end
        guard !timelinesOverlap else {
            updateOverlay()
            return
        }

        updateSyncOffset(fitStart.timeIntervalSince(videoTimeline.start))
    }

    private func resetSyncOffsetForAutomaticAlignment() {
        syncOffset = 0
        didApplyDefaultFITStartAlignment = false
    }

    private func videoTimelineRange() -> (start: Date, end: Date)? {
        var cumulativeOffset: TimeInterval = 0
        var rangeStart: Date?
        var rangeEnd: Date?

        for metadata in videoMetadatas {
            guard let creationDate = metadata.creationDate else { continue }

            let segmentStart = creationDate.addingTimeInterval(cumulativeOffset)
            let segmentEnd = segmentStart.addingTimeInterval(metadata.duration)
            rangeStart = rangeStart.map { min($0, segmentStart) } ?? segmentStart
            rangeEnd = rangeEnd.map { max($0, segmentEnd) } ?? segmentEnd
            cumulativeOffset += metadata.duration
        }

        guard let rangeStart, let rangeEnd else { return nil }
        return (rangeStart, rangeEnd)
    }

    /// Wall-clock time mapped to the first frame of the first video, given the
    /// current sync offset. nil until both a video and FIT are loaded.
    var videoStartDate: Date? { timeSync?.segments.first?.fitStartTime }

    /// Localized (device timezone) description of the current video-start time.
    func videoStartDescription() -> String? {
        guard let date = videoStartDate else { return nil }
        return Self.videoStartFormatter.string(from: date)
    }

    var timeZoneCorrectionCandidateLabel: String? {
        guard let candidate = firstTimeZoneCorrectionCandidate else { return nil }
        return "TZ補正 \(formatSignedTimeZoneOffset(candidate.offsetSeconds))"
    }

    func applyTimeZoneCorrectionCandidate() {
        guard let candidate = firstTimeZoneCorrectionCandidate else { return }
        let label = formatSignedTimeZoneOffset(candidate.offsetSeconds)
        updateSyncOffset(syncOffset + candidate.offsetSeconds)
        statusMessage = "タイムゾーン補正を適用: \(label)"
    }

    private var firstTimeZoneCorrectionCandidate: TimeSync.TimeZoneCorrectionCandidate? {
        timeSync?.segments.compactMap(\.timeZoneCorrectionCandidate).first
    }

    private static let videoStartFormatter: DateFormatter = {
        let f = DateFormatter()
        // Tenths so a ±0.5s fine nudge is visible in the readout.
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.S"
        return f
    }()

    // MARK: - YouTube description

    func initializeYouTubeDescriptionIfNeeded() {
        guard !didInitializeYouTubeDescription,
              youtubeDescription.isEmpty,
              fitLoaded else {
            return
        }
        regenerateYouTubeDescription()
    }

    func regenerateYouTubeDescription() {
        didInitializeYouTubeDescription = true

        guard let summary = YouTubeDescriptionGenerator.summarize(dataPoints: fitDataPoints) else {
            youtubeDescription = "FIT データがありません"
            return
        }

        let chapters = chapterMarkers.map { marker in
            (time: trimmedTime(for: marker.time), label: marker.label)
        }

        youtubeDescription = YouTubeDescriptionGenerator.generate(
            summary: summary,
            chapters: chapters
        )
    }

    // MARK: - Chapter markers

    func addChapterMarker(undoManager: UndoManager? = nil) {
        let marker = ChapterMarker(time: currentTime)
        chapterMarkers.append(marker)
        chapterMarkers.sort { $0.time < $1.time }
        undoManager?.registerUndo(withTarget: self) { target in
            Task { @MainActor in
                target.removeChapterMarker(id: marker.id)
            }
        }
        undoManager?.setActionName("チャプターマーカー追加")
        statusMessage = "チャプターマーカー追加: \(formatDuration(trimmedTime(for: marker.time)))"
    }

    func removeChapterMarker(id: UUID, undoManager: UndoManager? = nil) {
        guard let index = chapterMarkers.firstIndex(where: { $0.id == id }) else { return }
        let removedMarker = chapterMarkers.remove(at: index)
        undoManager?.registerUndo(withTarget: self) { target in
            Task { @MainActor in
                target.insertChapterMarker(removedMarker, at: index)
            }
        }
        undoManager?.setActionName("チャプターマーカー削除")
    }

    private func insertChapterMarker(_ marker: ChapterMarker, at index: Int) {
        let insertionIndex = min(max(index, 0), chapterMarkers.count)
        chapterMarkers.insert(marker, at: insertionIndex)
        chapterMarkers.sort { $0.time < $1.time }
    }

    func seekToMarker(_ marker: ChapterMarker) {
        seek(to: marker.time)
    }

    // MARK: - Export

    func makeExportViewModel() -> ExportViewModel {
        let vm = ExportViewModel()
        vm.videoURLs = videoURLs
        vm.trimSettings = trimSettings
        vm.nativeVideoWidth = videoNativeWidth
        vm.resetOutputFileName()
        vm.timeSync = timeSync
        overlayRenderer?.textOverlays = textOverlays
        overlayRenderer?.trackSegments = trackSegments
        vm.overlayRenderer = overlayRenderer?.makeExportCopy()
        vm.onExportingChanged = { [weak self] isExporting in
            self?.isExporting = isExporting
        }
        return vm
    }

    // MARK: - Private

    var trimTimeline: TrimTimeline {
        TrimTimeline(trimSettings: trimSettings, durations: segmentDurations)
    }

    func setTimelineTrimPosition(_ position: TimeInterval, isStart: Bool, commit: Bool) {
        var timeline = trimTimeline
        if isStart { timeline.setStartPosition(position) } else { timeline.setEndPosition(position) }
        trimSettings = timeline.trimSettings
        let target = isStart ? timeline.startPosition : timeline.endPosition
        if commit { commitTrimSeek(to: target) } else { previewTrimSeek(to: target) }
    }

    var syncStatus: SyncStatus {
        SyncStatus.evaluate(
            segments: timeSync?.segments.map { ($0.fitStartTime, $0.metadata.duration) } ?? [],
            activityStart: fitDataPoints.first?.timestamp, activityEnd: fitDataPoints.last?.timestamp
        )
    }

    func resetToCaptureTimeSync() {
        updateSyncOffset(0)
        didApplyDefaultFITStartAlignment = false
        applyDefaultFITStartAlignmentIfPossible()
    }

    private var timelineProfiles: [TimelineMetric: TimelineProfile] = [:]
    private var profileDurations: [TimeInterval] = []
    private var profileTotalDuration: TimeInterval = -1

    func timelineProfile(metric: TimelineMetric) -> TimelineProfile {
        if profileDurations != segmentDurations || profileTotalDuration != duration {
            timelineProfiles.removeAll()
            profileDurations = segmentDurations
            profileTotalDuration = duration
        }
        if let cached = timelineProfiles[metric] { return cached }
        let profile = TimelineProfile.sample(count: 400, duration: duration, metric: metric) { time in
            let (index, localTime) = self.resolveSegment(globalTime: time)
            guard let sync = self.timeSync,
                  let date = sync.activityTime(segmentIndex: index, playbackTime: localTime),
                  let first = self.fitDataPoints.first?.timestamp,
                  let last = self.fitDataPoints.last?.timestamp,
                  date >= first, date <= last,
                  sync.recordingState(segmentIndex: index, playbackTime: localTime) == .recording else { return nil }
            return sync.dataPoint(segmentIndex: index, playbackTime: localTime)
        }
        timelineProfiles[metric] = profile
        return profile
    }

    private func setupTimeSync() {
        timelineProfiles.removeAll()
        invalidateGPSAlignment()
        timeSync = TimeSync(dataPoints: fitDataPoints)

        // For GoPro chaptered files: all chapters share the same creationDate.
        // Each subsequent chapter's real start = creationDate + sum of preceding durations.
        var cumulativeOffset: TimeInterval = 0
        for metadata in videoMetadatas {
            // Create a metadata with adjusted creationDate for chaptered files
            let adjustedMetadata = VideoMetadata(
                url: metadata.url,
                creationDate: metadata.creationDate?.addingTimeInterval(cumulativeOffset),
                quickTimeCreationDate: metadata.quickTimeCreationDate?.addingTimeInterval(cumulativeOffset),
                duration: metadata.duration,
                naturalSize: metadata.naturalSize
            )
            // Apply the manual sync offset to every segment so the whole video
            // timeline shifts uniformly against the FIT timeline. Applying it to
            // segment 0 only would leave later GoPro chapters mis-aligned.
            timeSync?.addVideo(adjustedMetadata, offsetSeconds: syncOffset)
            if metadata.creationDate != nil {
                cumulativeOffset += metadata.duration
            }
        }
    }

    private func setupProjectEditedObservers() {
        let textOverlayEdits = $textOverlays.dropFirst().map { _ in () }.eraseToAnyPublisher()
        let overlaySettingEdits = overlaySettings.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        let overlayEditPublishers: [AnyPublisher<Void, Never>] = [textOverlayEdits, overlaySettingEdits]
        let editedPublishers: [AnyPublisher<Void, Never>] = [
            $syncOffset.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $trimSettings.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            textOverlayEdits,
            $chapterMarkers.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            overlaySettingEdits
        ]

        Publishers.MergeMany(editedPublishers)
            .sink { [weak self] in
                self?.markProjectEdited()
            }
            .store(in: &projectEditedCancellables)

        Publishers.MergeMany(overlayEditPublishers)
            .debounce(for: .milliseconds(16), scheduler: RunLoop.main)
            .sink { [weak self] in
                self?.refreshOverlayAfterEdit()
            }
            .store(in: &projectEditedCancellables)
    }

    private func markProjectEdited() {
        isProjectEdited = true
    }

    private func refreshOverlayAfterEdit() {
        overlayRenderer?.textOverlays = textOverlays
    }

    func registerTextOverlayMoveUndo(
        id: TextOverlay.ID,
        originalRelativeX: CGFloat,
        originalRelativeY: CGFloat,
        undoManager: UndoManager?
    ) {
        guard let overlay = textOverlays.first(where: { $0.id == id }),
              abs(overlay.relativeX - originalRelativeX) > 0.0001 ||
                abs(overlay.relativeY - originalRelativeY) > 0.0001 else { return }

        undoManager?.registerUndo(withTarget: self) { target in
            target.restoreTextOverlayPosition(
                id: id,
                relativeX: originalRelativeX,
                relativeY: originalRelativeY
            )
        }
        undoManager?.setActionName("テキスト移動")
    }

    private func restoreTextOverlayPosition(id: TextOverlay.ID, relativeX: CGFloat, relativeY: CGFloat) {
        guard let index = textOverlays.firstIndex(where: { $0.id == id }) else { return }
        textOverlays[index].relativeX = relativeX
        textOverlays[index].relativeY = relativeY
        textOverlays[index].clampRelativePosition()
        refreshOverlayAfterEdit()
        markProjectEdited()
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self = self, !self.isSeeking else { return }
                self.currentTime = CMTimeGetSeconds(time)
                self.updateOverlay()
            }
        }
    }

    private func updateOverlay() {
        guard let timeSync = timeSync,
              let renderer = overlayRenderer,
              !timeSync.segments.isEmpty else {
            liveOverlayFrame = nil
            currentCoordinate = nil
            return
        }

        // Map combined playback time to the correct segment
        let (segmentIndex, segmentPlaybackTime) = resolveSegment(globalTime: currentTime)

        if let dataPoint = timeSync.dataPoint(segmentIndex: segmentIndex, playbackTime: segmentPlaybackTime),
           let elapsed = timeSync.elapsedTime(segmentIndex: segmentIndex, playbackTime: segmentPlaybackTime) {
            let recordingState = timeSync.recordingState(segmentIndex: segmentIndex, playbackTime: segmentPlaybackTime)
            let displayedDataPoint = recordingState == .noRecording ? dataPoint.withoutLiveMetrics() : dataPoint
            renderer.recordingState = recordingState
            renderer.textOverlays = textOverlays
            liveOverlayFrame = LivePreviewOverlayFrame(
                dataPoint: displayedDataPoint,
                activityTime: timeSync.activityTime(segmentIndex: segmentIndex, playbackTime: segmentPlaybackTime),
                elapsedTime: recordingState == .noRecording ? nil : elapsed,
                globalPlaybackTime: trimmedPlaybackTime(),
                recordingState: recordingState,
                currentElevationGain: displayedDataPoint.distance.map { renderer.cumulativeElevationGain(upTo: $0) },
                totalDistance: recordingState == .noRecording ? nil : renderer.totalDistance
            )
            currentCoordinate = displayedDataPoint.coordinate
        } else {
            liveOverlayFrame = nil
            currentCoordinate = nil
        }
    }

    /// Convert combined timeline position to (segmentIndex, timeWithinSegment).
    private func resolveSegment(globalTime: TimeInterval) -> (Int, TimeInterval) {
        var remaining = globalTime
        for (i, dur) in segmentDurations.enumerated() {
            if remaining <= dur || i == segmentDurations.count - 1 {
                return (i, remaining)
            }
            remaining -= dur
        }
        return (0, globalTime)
    }

    private func updateNativeVideoWidth() {
        let widths = videoMetadatas.compactMap { $0.nativeWidth }.filter { $0 > 0 }
        videoNativeWidth = widths.min() ?? 0
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func formatSignedTimeZoneOffset(_ seconds: TimeInterval) -> String {
        let sign = seconds < 0 ? "-" : "+"
        let totalMinutes = Int((abs(seconds) / 60).rounded())
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if minutes == 0 {
            return "\(sign)\(hours)h"
        }
        return String(format: "%@%d:%02d", sign, hours, minutes)
    }

    // MARK: - Trim helpers

    struct TrimRange {
        let startFrac: CGFloat
        let widthFrac: CGFloat
    }

    /// Get trim ranges mapped to the combined timeline for seekbar display.
    func trimRangesForSeekbar() -> [TrimRange] {
        guard duration > 0 else { return [] }

        var ranges: [TrimRange] = []
        var segmentStart: TimeInterval = 0

        for index in segmentDurations.indices {
            let segmentDuration = max(segmentDurations[index], 0)
            defer { segmentStart += segmentDuration }
            guard segmentDuration > 0 else { continue }

            let trim = index < trimSettings.count ? trimSettings[index] : TrimSettings()
            let startTrim = min(max(trim.startTrim, 0), segmentDuration)
            let remainingAfterStart = max(segmentDuration - startTrim, 0)
            let endTrim = min(max(trim.endTrim, 0), remainingAfterStart)

            if startTrim > 0 {
                ranges.append(TrimRange(
                    startFrac: CGFloat(segmentStart / duration),
                    widthFrac: CGFloat(startTrim / duration)
                ))
            }
            if endTrim > 0 {
                ranges.append(TrimRange(
                    startFrac: CGFloat((segmentStart + segmentDuration - endTrim) / duration),
                    widthFrac: CGFloat(endTrim / duration)
                ))
            }
        }

        return ranges
    }

    /// Total duration after trimming.
    func trimmedTotalDuration() -> TimeInterval {
        zip(segmentDurations, trimSettings).reduce(0) { sum, pair in
            sum + pair.1.trimmedDuration(original: pair.0)
        }
    }

    /// Convert current playback time to trimmed time (time after trim start).
    func trimmedPlaybackTime() -> TimeInterval {
        trimmedTime(for: currentTime)
    }

    /// Convert a trimmed/exported timeline position back to the absolute combined timeline.
    func absoluteTime(forTrimmed trimmedTime: TimeInterval) -> TimeInterval {
        guard !segmentDurations.isEmpty else { return max(0, trimmedTime) }

        let clampedTrimmedTime = min(max(trimmedTime, 0), trimmedTotalDuration())
        var absoluteCursor: TimeInterval = 0
        var trimmedCursor: TimeInterval = 0

        for (index, duration) in segmentDurations.enumerated() {
            let trim = index < trimSettings.count ? trimSettings[index] : TrimSettings()
            let trimmedDuration = trim.trimmedDuration(original: duration)
            let segmentAbsoluteStart = absoluteCursor

            if clampedTrimmedTime <= trimmedCursor + trimmedDuration || index == segmentDurations.count - 1 {
                let localTrimmedTime = min(max(clampedTrimmedTime - trimmedCursor, 0), trimmedDuration)
                return segmentAbsoluteStart + trim.startTrim + localTrimmedTime
            }

            trimmedCursor += trimmedDuration
            absoluteCursor += duration
        }

        return absoluteCursor
    }

    /// Convert an absolute combined-timeline position to the trimmed/exported timeline.
    func trimmedTime(for absoluteTime: TimeInterval) -> TimeInterval {
        guard !segmentDurations.isEmpty else { return max(0, absoluteTime) }

        var absoluteCursor: TimeInterval = 0
        var trimmedCursor: TimeInterval = 0

        for (index, duration) in segmentDurations.enumerated() {
            let trim = index < trimSettings.count ? trimSettings[index] : TrimSettings()
            let segmentStart = absoluteCursor
            let segmentEnd = segmentStart + duration

            if absoluteTime <= segmentEnd || index == segmentDurations.count - 1 {
                let clampedLocalTime = min(max(absoluteTime - segmentStart, 0), duration)
                return trimmedCursor + min(max(clampedLocalTime - trim.startTrim, 0), trim.trimmedDuration(original: duration))
            }

            trimmedCursor += trim.trimmedDuration(original: duration)
            absoluteCursor = segmentEnd
        }

        return trimmedCursor
    }
}

private struct ProjectDocument: Codable {
    static let currentVersion = 3

    var version: Int
    var fitFile: ProjectFileReference?
    var fitFiles: [ProjectFileReference]?
    var videoFiles: [ProjectFileReference]
    var syncOffset: Double
    var trimSettings: [TrimSettings]
    var overlaySettings: OverlaySettingsSnapshot
    var textOverlays: [TextOverlay]
    var chapterMarkers: [ChapterMarker]
}

private struct ProjectFileReference: Codable {
    var path: String
    var bookmarkData: String?

    init(url: URL) {
        var warnings: [String] = []
        self.init(url: url, warnings: &warnings)
    }

    init(url: URL, warnings: inout [String]) {
        path = url.path
        do {
            let data = try Self.makeBookmarkData(for: url)
            bookmarkData = data.base64EncodedString()
        } catch {
            Self.logBookmarkCreationFailure(url: url, error: error)
            warnings.append("参照情報を保存できません: \(url.lastPathComponent)")
        }
    }

    private init(path: String, bookmarkData: String?) {
        self.path = path
        self.bookmarkData = bookmarkData
    }

    var displayName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    func resolve() -> ResolvedProjectFile {
        if let bookmarkData,
           let data = Data(base64Encoded: bookmarkData) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                return ResolvedProjectFile(url: url, isStale: isStale, usesSecurityScope: true)
            }
        }

        return ResolvedProjectFile(
            url: URL(fileURLWithPath: path),
            isStale: false,
            usesSecurityScope: false
        )
    }

    static func refreshedBookmarkReference(for url: URL, warnings: inout [String]) -> ProjectFileReference? {
        do {
            let data = try makeBookmarkData(for: url)
            return ProjectFileReference(path: url.path, bookmarkData: data.base64EncodedString())
        } catch {
            logBookmarkCreationFailure(url: url, error: error)
            warnings.append("参照情報を更新できません: \(url.lastPathComponent)")
            return nil
        }
    }

    private static func makeBookmarkData(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    private static func logBookmarkCreationFailure(url: URL, error: Error) {
        NSLog(
            "ActivityVideoStudio: failed to create security-scoped bookmark for %@: %@",
            url.path,
            error.localizedDescription
        )
    }
}

private struct ResolvedProjectFile {
    var url: URL
    var isStale: Bool
    var usesSecurityScope: Bool
}

private struct OverlaySettingsSnapshot: Codable {
    var overlayPreset: OverlayPreset?
    var selectedThemeID: String?
    var userThemes: [OverlayTheme]?
    var showTime: Bool
    var showDistance: Bool
    var showHeartRate: Bool
    var showPace: Bool
    var showGrade: Bool
    var showAltitude: Bool
    var showCadence: Bool
    var showElevationGain: Bool
    var showCoreTemp: Bool
    var showMiniMap: Bool
    var showElevationProfile: Bool
    var overlayOpacity: Double
    var z1Max: UInt8
    var z2Max: UInt8
    var z3Max: UInt8
    var z4Max: UInt8

    init(settings: OverlaySettings) {
        overlayPreset = settings.overlayPreset
        selectedThemeID = settings.selectedThemeID
        userThemes = settings.userThemes
        showTime = settings.showTime
        showDistance = settings.showDistance
        showHeartRate = settings.showHeartRate
        showPace = settings.showPace
        showGrade = settings.showGrade
        showAltitude = settings.showAltitude
        showCadence = settings.showCadence
        showElevationGain = settings.showElevationGain
        showCoreTemp = settings.showCoreTemp
        showMiniMap = settings.showMiniMap
        showElevationProfile = settings.showElevationProfile
        overlayOpacity = settings.overlayOpacity
        z1Max = settings.z1Max
        z2Max = settings.z2Max
        z3Max = settings.z3Max
        z4Max = settings.z4Max
    }

    func apply(to settings: OverlaySettings) {
        settings.replaceUserThemes(userThemes ?? [])
        if let selectedThemeID {
            settings.selectTheme(id: selectedThemeID)
        } else {
            settings.overlayPreset = overlayPreset ?? .defaultPreset
        }
        settings.showTime = showTime
        settings.showDistance = showDistance
        settings.showHeartRate = showHeartRate
        settings.showPace = showPace
        settings.showGrade = showGrade
        settings.showAltitude = showAltitude
        settings.showCadence = showCadence
        settings.showElevationGain = showElevationGain
        settings.showCoreTemp = showCoreTemp
        settings.showMiniMap = showMiniMap
        settings.showElevationProfile = showElevationProfile
        settings.overlayOpacity = overlayOpacity
        settings.z1Max = z1Max
        settings.z2Max = z2Max
        settings.z3Max = z3Max
        settings.z4Max = z4Max
    }
}
