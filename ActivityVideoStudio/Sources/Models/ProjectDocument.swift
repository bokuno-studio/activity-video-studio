import Foundation

struct ProjectDocument: Codable {
    static let currentVersion = 4

    var version: Int
    var fitFile: ProjectFileReference?
    var fitFiles: [ProjectFileReference]?
    var videoFiles: [ProjectFileReference]
    var syncOffset: Double
    var trimSettings: [TrimSettings]
    var overlaySettings: OverlaySettingsSnapshot
    var textOverlays: [TextOverlay]
    var chapterMarkers: [ChapterMarker]
    var cutRanges: [CutRange]? = nil
}

struct ProjectFileReference: Codable {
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

struct ResolvedProjectFile {
    var url: URL
    var isStale: Bool
    var usesSecurityScope: Bool
}

struct OverlaySettingsSnapshot: Codable {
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
