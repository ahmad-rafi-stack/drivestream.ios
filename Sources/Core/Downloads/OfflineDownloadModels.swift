import Foundation

/// Lifecycle state of an offline video download.
enum OfflineDownloadStatus: Equatable, Codable {
    case queued
    case downloading
    case paused
    case completed
    case failed(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "queued":
            self = .queued
        case "downloading":
            self = .downloading
        case "paused":
            self = .paused
        case "completed":
            self = .completed
        case "failed":
            let msg = (try? container.decode(String.self, forKey: .message)) ?? "Unduhan gagal"
            self = .failed(msg)
        default:
            self = .paused
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .queued:
            try container.encode("queued", forKey: .kind)
        case .downloading:
            try container.encode("downloading", forKey: .kind)
        case .paused:
            try container.encode("paused", forKey: .kind)
        case .completed:
            try container.encode("completed", forKey: .kind)
        case .failed(let msg):
            try container.encode("failed", forKey: .kind)
            try container.encode(msg, forKey: .message)
        }
    }

    var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    var isActiveOrQueued: Bool {
        switch self {
        case .queued, .downloading:
            return true
        case .paused, .completed, .failed:
            return false
        }
    }

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    var failureMessage: String? {
        if case .failed(let msg) = self { return msg }
        return nil
    }
}

/// Metadata for an external subtitle queued to download alongside a video.
struct PendingSidecarSubtitle: Codable, Equatable {
    let fileId: String
    let fileName: String
    let modifiedTime: String?
}

/// Persisted metadata for a locally downloaded video (private inside Application Support/Downloads).
/// Uses a stable UUID (`id`) and container-relative paths so files & watch progress survive
/// TrollStore / iOS sandbox container UUID changes.
struct OfflineDownloadItem: Codable, Identifiable, Equatable {
    let id: String
    let sourceAccountId: String
    let sourceFileId: String
    var fileName: String
    let fileExtension: String
    /// Original 1-level Drive parent folder display name (e.g. `"Naruto"`), or `""` for root loose files.
    var folderDisplayName: String
    /// Sanitized single-level directory name on disk under `Downloads/` (or `""` for loose files).
    var folderSlug: String
    /// Relative path under `Downloads/` (e.g. `"Naruto/Naruto Ep 01.mkv"`).
    var relativeFilePath: String
    /// Relative path under `Downloads/` while transferring (e.g. `"Naruto/.part_<id>.mkv"`).
    var relativePartPath: String
    /// External sidecar subtitle files already downloaded alongside this video (relative to `Downloads/`).
    var sidecarSubtitleRelativePaths: [String]
    /// External subtitles queued to download once the video completes.
    var pendingSubtitles: [PendingSidecarSubtitle]
    var expectedBytes: Int64
    var downloadedBytes: Int64
    var durationSeconds: Double?
    var status: OfflineDownloadStatus
    let createdAt: Date
    var completedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id
        case sourceAccountId
        case sourceFileId
        case fileName
        case fileExtension
        case folderDisplayName
        case folderSlug
        case relativeFilePath
        case relativePartPath
        case sidecarSubtitleRelativePaths
        case pendingSubtitles
        case expectedBytes
        case downloadedBytes
        case durationSeconds
        case status
        case createdAt
        case completedAt
    }

    init(
        id: String,
        sourceAccountId: String,
        sourceFileId: String,
        fileName: String,
        fileExtension: String,
        folderDisplayName: String,
        folderSlug: String,
        relativeFilePath: String,
        relativePartPath: String,
        sidecarSubtitleRelativePaths: [String],
        pendingSubtitles: [PendingSidecarSubtitle],
        expectedBytes: Int64,
        downloadedBytes: Int64,
        durationSeconds: Double?,
        status: OfflineDownloadStatus,
        createdAt: Date,
        completedAt: Date?
    ) {
        self.id = id
        self.sourceAccountId = sourceAccountId
        self.sourceFileId = sourceFileId
        self.fileName = fileName
        self.fileExtension = fileExtension
        self.folderDisplayName = folderDisplayName
        self.folderSlug = folderSlug
        self.relativeFilePath = relativeFilePath
        self.relativePartPath = relativePartPath
        self.sidecarSubtitleRelativePaths = sidecarSubtitleRelativePaths
        self.pendingSubtitles = pendingSubtitles
        self.expectedBytes = expectedBytes
        self.downloadedBytes = downloadedBytes
        self.durationSeconds = durationSeconds
        self.status = status
        self.createdAt = createdAt
        self.completedAt = completedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.sourceAccountId = try container.decode(String.self, forKey: .sourceAccountId)
        self.sourceFileId = try container.decode(String.self, forKey: .sourceFileId)
        self.fileName = try container.decode(String.self, forKey: .fileName)
        self.fileExtension = try container.decodeIfPresent(String.self, forKey: .fileExtension)
            ?? (self.fileName as NSString).pathExtension.lowercased()
        self.folderDisplayName = try container.decodeIfPresent(String.self, forKey: .folderDisplayName) ?? ""
        self.folderSlug = try container.decodeIfPresent(String.self, forKey: .folderSlug) ?? ""
        self.relativeFilePath = try container.decode(String.self, forKey: .relativeFilePath)
        self.relativePartPath = try container.decode(String.self, forKey: .relativePartPath)
        self.sidecarSubtitleRelativePaths = try container.decodeIfPresent([String].self, forKey: .sidecarSubtitleRelativePaths) ?? []
        self.pendingSubtitles = try container.decodeIfPresent([PendingSidecarSubtitle].self, forKey: .pendingSubtitles) ?? []
        self.expectedBytes = try container.decodeIfPresent(Int64.self, forKey: .expectedBytes) ?? 0
        self.downloadedBytes = try container.decodeIfPresent(Int64.self, forKey: .downloadedBytes) ?? 0
        self.durationSeconds = try container.decodeIfPresent(Double.self, forKey: .durationSeconds)
        self.status = try container.decodeIfPresent(OfflineDownloadStatus.self, forKey: .status) ?? .paused
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
    }

    var progressFraction: Double {
        if status.isCompleted { return 1.0 }
        guard expectedBytes > 0 else { return 0.0 }
        return max(0.0, min(1.0, Double(downloadedBytes) / Double(expectedBytes)))
    }

    var isLooseFile: Bool {
        return folderSlug.isEmpty
    }

    var localFileURL: URL {
        return OfflineStorageRoot.downloadsDirectoryURL.appendingPathComponent(relativeFilePath)
    }

    var partFileURL: URL {
        return OfflineStorageRoot.downloadsDirectoryURL.appendingPathComponent(relativePartPath)
    }

    var localSubtitleURLs: [URL] {
        return sidecarSubtitleRelativePaths.map {
            OfflineStorageRoot.downloadsDirectoryURL.appendingPathComponent($0)
        }
    }

    var displaySizeBytes: Int64 {
        if status.isCompleted {
            if downloadedBytes > 0 { return downloadedBytes }
            if expectedBytes > 0 { return expectedBytes }
        }
        return expectedBytes > 0 ? expectedBytes : downloadedBytes
    }
}

/// 1-level local folder grouping displayed in the `Unduhan` tab.
struct OfflineFolderGroup: Identifiable, Equatable {
    let folderSlug: String
    let displayName: String
    let items: [OfflineDownloadItem]
    let totalBytes: Int64

    var id: String { folderSlug }
    var videoCount: Int { items.count }
}

/// Manages the private on-device download root (`Library/Application Support/Downloads/`)
/// excluded from iCloud Backup and hidden from the iOS Files app.
enum OfflineStorageRoot {
    static let downloadsDirectoryURL: URL = {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Downloads", isDirectory: true)
        ensureDirectoryExcludedFromBackup(dir)
        return dir
    }()

    static func ensureDirectoryExcludedFromBackup(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    static func markFileExcludedFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    static func sanitizeFolderSlug(_ rawName: String?) -> (displayName: String, slug: String) {
        guard let raw = rawName else { return ("", "") }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.caseInsensitiveCompare("My Drive") != .orderedSame,
              trimmed.caseInsensitiveCompare("Drive Saya") != .orderedSame else {
            return ("", "")
        }

        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
        var cleaned = trimmed.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if cleaned.utf8.count > 160 {
            cleaned = truncateUTF8(cleaned, maxBytes: 160).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        }
        if cleaned.isEmpty {
            return ("", "")
        }
        return (trimmed, cleaned)
    }

    static func sanitizeFileName(_ rawName: String, fallbackExt: String = "mkv") -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
        var cleaned = trimmed.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if cleaned.isEmpty {
            return "video.\(fallbackExt)"
        }
        if cleaned.utf8.count > 190 {
            let rawExt = (cleaned as NSString).pathExtension
            let hasValidExt = !rawExt.isEmpty && rawExt.utf8.count <= 16
            if hasValidExt {
                let base = (cleaned as NSString).deletingPathExtension
                let maxBaseBytes = max(16, 190 - rawExt.utf8.count - 1)
                let clippedBase = truncateUTF8(base, maxBytes: maxBaseBytes)
                    .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                let finalBase = clippedBase.isEmpty ? "video" : clippedBase
                cleaned = "\(finalBase).\(rawExt)"
            } else {
                let clipped = truncateUTF8(cleaned, maxBytes: 190)
                    .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                cleaned = clipped.isEmpty ? "video.\(fallbackExt)" : clipped
            }
        }
        return cleaned
    }

    /// Truncates a string at `Character` (grapheme cluster) boundaries so UTF-8 byte length
    /// never exceeds `maxBytes` (protects APFS `NAME_MAX = 255` for CJK and multi-byte emoji).
    private static func truncateUTF8(_ input: String, maxBytes: Int) -> String {
        guard maxBytes > 0, input.utf8.count > maxBytes else { return input }
        var result = ""
        var usedBytes = 0
        for ch in input {
            let charBytes = ch.utf8.count
            if usedBytes + charBytes > maxBytes {
                break
            }
            result.append(ch)
            usedBytes += charBytes
        }
        return result
    }
}
