import Foundation

enum DriveSortOption: String, CaseIterable, Identifiable {
    case nameNatural = "nameNatural"
    case modifiedDesc = "modifiedDesc"
    case sizeDesc = "sizeDesc"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nameNatural:
            return "Nama / Episode"
        case .modifiedDesc:
            return "Terbaru"
        case .sizeDesc:
            return "Ukuran"
        }
    }

    var apiOrderBy: String {
        switch self {
        case .nameNatural:
            return "folder,name_natural"
        case .modifiedDesc:
            return "folder,modifiedTime desc"
        case .sizeDesc:
            return "folder,quotaBytesUsed desc"
        }
    }
}

struct DriveItem: Identifiable, Equatable {
    struct ShortcutDetails: Codable, Equatable {
        let targetId: String?
        let targetMimeType: String?
    }

    struct VideoMediaMetadata: Equatable {
        let width: Int?
        let height: Int?
        let durationMillis: Int64?
    }

    let id: String
    let name: String
    let mimeType: String
    let size: Int64?
    let modifiedTime: String?
    let modifiedDate: Date?
    let thumbnailLink: String?
    let parents: [String]
    let shortcutDetails: ShortcutDetails?
    let videoMediaMetadata: VideoMediaMetadata?

    static let folderMimeType = "application/vnd.google-apps.folder"
    static let shortcutMimeType = "application/vnd.google-apps.shortcut"

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg"
    ]
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "bmp", "tif", "tiff"
    ]
    private static let subtitleExtensions: Set<String> = [
        "ass", "ssa", "srt", "vtt", "sub", "sup"
    ]

    var isShortcut: Bool {
        return mimeType == Self.shortcutMimeType
    }

    var effectiveId: String {
        if let target = shortcutDetails?.targetId, !target.isEmpty {
            return target
        }
        return id
    }

    var effectiveMimeType: String {
        if let targetMime = shortcutDetails?.targetMimeType, !targetMime.isEmpty {
            return targetMime
        }
        return mimeType
    }

    var fileExtension: String {
        return (name as NSString).pathExtension.lowercased()
    }

    var isFolder: Bool {
        return effectiveMimeType == Self.folderMimeType
    }

    var isVideo: Bool {
        if isFolder { return false }
        if effectiveMimeType.hasPrefix("video/") { return true }
        return Self.videoExtensions.contains(fileExtension)
    }

    var isImage: Bool {
        if isFolder { return false }
        if effectiveMimeType.hasPrefix("image/") { return true }
        return Self.imageExtensions.contains(fileExtension)
    }

    var isSubtitle: Bool {
        if isFolder { return false }
        return Self.subtitleExtensions.contains(fileExtension)
    }

    /// Cache key required by PRD §11: `fileId + modifiedTime`.
    var cacheKey: String {
        return "\(effectiveId)_\(modifiedTime ?? "0")"
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var formattedSize: String {
        guard let size = size, size > 0 else { return "" }
        return Self.byteFormatter.string(fromByteCount: size)
    }

    var formattedDuration: String? {
        guard let millis = videoMediaMetadata?.durationMillis, millis > 0 else { return nil }
        let totalSec = Int(millis / 1000)
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    var fallbackSymbolName: String {
        if isFolder {
            return isShortcut ? "folder.badge.plus" : "folder.fill"
        }
        if isVideo {
            return "film.fill"
        }
        if isImage {
            return "photo.fill"
        }
        if isSubtitle {
            return "captions.bubble.fill"
        }
        return "doc.fill"
    }
}

struct DriveListPage: Equatable {
    let items: [DriveItem]
    let nextPageToken: String?
}

enum DriveAPIError: LocalizedError {
    case invalidURL
    case unauthorized
    case needsReauth
    case forbidden(String)
    case notFound
    case rateLimited
    case serverError(Int)
    case decodingFailed(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "URL permintaan Google Drive tidak valid."
        case .unauthorized:
            return "Sesi token ditolak oleh Google Drive (401)."
        case .needsReauth:
            return "Akun ini perlu login ulang di tab Pengaturan."
        case .forbidden(let detail):
            return "Akses ditolak Google Drive (403: \(detail))."
        case .notFound:
            return "Folder atau file tidak ditemukan (404)."
        case .rateLimited:
            return "Batas permintaan Google Drive tercapai (429). Coba lagi sebentar."
        case .serverError(let code):
            return "Server Google Drive bermasalah (HTTP \(code))."
        case .decodingFailed(let detail):
            return "Gagal membaca respons Google Drive: \(detail)"
        case .network(let detail):
            return "Kesalahan jaringan: \(detail)"
        }
    }
}
