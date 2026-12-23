import Foundation

enum RendererOption: String, CaseIterable, Codable, Identifiable {
    case gpuNext = "gpu-next"
    case gpu = "gpu"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gpuNext:
            return "gpu-next (Default)"
        case .gpu:
            return "gpu (Cadangan)"
        }
    }
}

enum MediaSource: Equatable {
    case localFile(URL)
    case drive(accountId: String, fileId: String)
}

struct MediaRef: Equatable {
    let source: MediaSource
    let fileName: String
    let parentFolderId: String?
    let localBookmarkData: Data?
    let expectedFileSize: Int64?
    /// Stable UUID used for WatchRecord & ContinueThumbCache keys on `.localFile` sources
    /// so progress/thumbnails survive iOS/TrollStore sandbox container UUID changes.
    let localStableId: String?

    init(
        source: MediaSource,
        fileName: String,
        parentFolderId: String? = nil,
        localBookmarkData: Data? = nil,
        expectedFileSize: Int64? = nil,
        localStableId: String? = nil
    ) {
        self.source = source
        self.fileName = fileName
        self.parentFolderId = parentFolderId
        self.localBookmarkData = localBookmarkData
        self.expectedFileSize = expectedFileSize
        self.localStableId = localStableId
    }

    var mpvURLString: String {
        switch source {
        case .localFile(let url):
            return url.path
        case .drive(let accountId, let fileId):
            return "drive://\(accountId)/\(fileId)"
        }
    }

    var accountId: String {
        switch source {
        case .localFile:
            return "local"
        case .drive(let accountId, _):
            return accountId
        }
    }

    var fileId: String {
        switch source {
        case .localFile(let url):
            return localStableId ?? url.path
        case .drive(_, let fileId):
            return fileId
        }
    }

    var sourceKind: PersistedSourceKind {
        switch source {
        case .localFile:
            return .localFile
        case .drive:
            return .googleDrive
        }
    }
}

enum TrackKind: String, Codable {
    case video
    case audio
    case subtitle
}

struct MediaTrack: Identifiable, Equatable {
    let id: Int
    let kind: TrackKind
    let title: String?
    let language: String?
    let codec: String?
    let isSelected: Bool
    let isDefault: Bool
    let isExternal: Bool

    var displayTitle: String {
        var parts: [String] = ["#\(id)"]
        if let lang = language, !lang.isEmpty {
            parts.append(lang)
        }
        if let title = title, !title.isEmpty {
            parts.append(title)
        }
        if let codec = codec, !codec.isEmpty {
            parts.append("(\(codec))")
        }
        if isDefault {
            parts.append("[default]")
        }
        return parts.joined(separator: " ")
    }
}

struct VideoFilterSettings: Equatable {
    var brightness: Int = 0   // -100...100
    var contrast: Int = 0     // -100...100
    var hue: Int = 0          // -100...100
    var saturation: Int = 0   // -100...100
    var gamma: Int = 0        // -100...100

    var isActive: Bool {
        brightness != 0 || contrast != 0 || hue != 0 || saturation != 0 || gamma != 0
    }
}

enum SubtitleEdgeStyle: String, Codable, CaseIterable, Equatable {
    case outline
    case dropShadow
    case outlineAndShadow
    case none

    var label: String {
        switch self {
        case .outline:
            return "Garis Tepi"
        case .dropShadow:
            return "Bayangan"
        case .outlineAndShadow:
            return "Tepi + Bayangan"
        case .none:
            return "Tanpa Tepi"
        }
    }
}

struct SubtitleStyleSettings: Codable, Equatable {
    var fontName: String = ""                     // "" = default system sans-serif
    var colorHex: String = "#FFFFFFFF"            // #AARRGGBB
    var scale: Double = 1.0                       // 0.6...1.8
    var isBold: Bool = false
    var hasBackgroundBox: Bool = false            // false = outline-and-shadow, true = background-box
    var overrideASSStyles: Bool = false           // false = "no", true = "force"
    var edgeStyle: SubtitleEdgeStyle = .outline
    var bottomOffset: Int = 0                     // 0...20 (maps to sub-pos = 100 - bottomOffset)

    static let `default` = SubtitleStyleSettings()

    var isCustom: Bool {
        self != .default
    }

    init(
        fontName: String = "",
        colorHex: String = "#FFFFFFFF",
        scale: Double = 1.0,
        isBold: Bool = false,
        hasBackgroundBox: Bool = false,
        overrideASSStyles: Bool = false,
        edgeStyle: SubtitleEdgeStyle = .outline,
        bottomOffset: Int = 0
    ) {
        self.fontName = fontName
        self.colorHex = colorHex
        self.scale = scale
        self.isBold = isBold
        self.hasBackgroundBox = hasBackgroundBox
        self.overrideASSStyles = overrideASSStyles
        self.edgeStyle = edgeStyle
        self.bottomOffset = bottomOffset
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fontName = try container.decodeIfPresent(String.self, forKey: .fontName) ?? ""
        self.colorHex = try container.decodeIfPresent(String.self, forKey: .colorHex) ?? "#FFFFFFFF"
        self.scale = try container.decodeIfPresent(Double.self, forKey: .scale) ?? 1.0
        self.isBold = try container.decodeIfPresent(Bool.self, forKey: .isBold) ?? false
        self.hasBackgroundBox = try container.decodeIfPresent(Bool.self, forKey: .hasBackgroundBox) ?? false
        self.overrideASSStyles = try container.decodeIfPresent(Bool.self, forKey: .overrideASSStyles) ?? false
        self.edgeStyle = try container.decodeIfPresent(SubtitleEdgeStyle.self, forKey: .edgeStyle) ?? .outline
        self.bottomOffset = try container.decodeIfPresent(Int.self, forKey: .bottomOffset) ?? 0
    }
}

struct MediaChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    let startTime: Double
    let endTime: Double

    var duration: Double {
        return max(0, endTime - startTime)
    }
}

enum EngineLifecycleState: String {
    case idle
    case loading
    case ready
    case background
    case restoring
    case failed
}

struct PlayerTelemetry: Equatable {
    var vo: String = "-"
    var hwdecCurrent: String = "-"
    var frameDropCount: Int64 = 0
    var decoderFrameDropCount: Int64 = 0
    var demuxerCacheDuration: Double = 0
    var position: Double = 0
    var duration: Double = 0
    var isPaused: Bool = false
    var isBuffering: Bool = false
    var audioSessionCategory: String = "-"
    var audioSessionMode: String = "-"
    var activeHTTPRequests: Int = 0
    var state: EngineLifecycleState = .idle
    var statusMessage: String? = nil
}

enum PlayerEvent {
    case stateChanged(EngineLifecycleState)
    case fileLoaded(generation: Int)
    case playbackRestart(generation: Int)
    case videoReconfigCompleted
    case timeChanged(position: Double, duration: Double)
    case pauseChanged(Bool)
    case tracksChanged([MediaTrack])
    case chaptersChanged([MediaChapter])
    case currentChapterChanged(Int)
    case telemetryUpdated(PlayerTelemetry)
    case statusMessage(String?)
    case ended(reason: String, errorMessage: String?)
    case error(String)
}

/// Core playback abstraction (PRD §3).
protocol PlayerEngine: AnyObject {
    var onEvent: ((PlayerEvent) -> Void)? { get set } // selalu dipanggil di main
    func load(_ item: MediaRef, startAt: Double, paused: Bool)
    func setPaused(_ paused: Bool)
    func seek(to seconds: Double, exact: Bool)
    func beginScrubbing()
    func previewScrub(to seconds: Double)
    func endScrubbing(seekTo seconds: Double)
    func cancelScrubbing()
    func setSpeed(_ speed: Double)
    func setMuted(_ muted: Bool)
    func setVolume(_ percent: Double)
    func setVideoFilters(_ filters: VideoFilterSettings)
    func resetVideoFilters()
    func setSubtitleStyle(_ style: SubtitleStyleSettings)
    func tracks() -> [MediaTrack]
    func chapters() -> [MediaChapter]
    func select(_ track: MediaTrack?, kind: TrackKind)
    func addSubtitle(fileURL: URL)
    func setVideoEnabled(_ enabled: Bool)
    func setMemoryTrimmed(_ trimmed: Bool) // kecilkan demuxer cache saat background
    func setZoom(scale: Double, panX: Double, panY: Double)
    func setFill(_ fill: Bool)
    func shutdown()
}
