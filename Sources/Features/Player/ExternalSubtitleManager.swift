import CryptoKit
import Foundation

/// Auto-detects and caches external subtitle files (.ass, .ssa, .srt, .vtt) in `Library/Caches/Subs/` (PRD §8).
final class ExternalSubtitleManager {
    static let shared = ExternalSubtitleManager()

    private static let supportedExtensions: Set<String> = ["ass", "ssa", "srt", "vtt"]
    private let fileManager = FileManager.default
    private let subsDirURL: URL

    private init() {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        subsDirURL = caches.appendingPathComponent("Subs", isDirectory: true)
        try? fileManager.createDirectory(at: subsDirURL, withIntermediateDirectories: true)
    }

    /// Returns external subtitle items from `folderSubtitles` whose base filename matches `videoItem`
    /// (e.g. `Ep01.mkv` matches `Ep01.ass`, `Ep01.id.srt`, `Ep01.en.vtt`).
    func matchingSubtitles(for videoItem: DriveItem, in folderSubtitles: [DriveItem]) -> [DriveItem] {
        let videoBase = Self.normalizedBaseName(videoItem.name)
        guard !videoBase.isEmpty else { return [] }

        return folderSubtitles.filter { sub in
            guard Self.supportedExtensions.contains(sub.fileExtension) else { return false }
            let subBase = Self.normalizedBaseName(sub.name)
            if subBase == videoBase { return true }
            if subBase.hasPrefix(videoBase + ".") { return true }
            if subBase.hasPrefix(videoBase + "_") { return true }
            if subBase.hasPrefix(videoBase + "-") { return true }
            if subBase.hasPrefix(videoBase + " ") { return true }
            return false
        }.sorted { a, b in
            // Prefer Indonesian / ASS tracks first when multiple external subs match
            let scoreA = Self.preferenceScore(for: a)
            let scoreB = Self.preferenceScore(for: b)
            if scoreA != scoreB { return scoreA > scoreB }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Downloads (or reuses cached) external subtitle file into `Library/Caches/Subs/` scoped per account.
    func downloadSubtitleIfNeeded(accountId: String, item: DriveItem) async throws -> URL {
        let safeExt = item.fileExtension.isEmpty ? "srt" : item.fileExtension
        let accPrefix = Self.accountPrefix(for: accountId)
        let safeFileName = "\(accPrefix)_\(item.effectiveId)_\(item.modifiedTime?.replacingOccurrences(of: ":", with: "-") ?? "0").\(safeExt)"
        let localURL = subsDirURL.appendingPathComponent(safeFileName)

        if fileManager.fileExists(atPath: localURL.path) {
            return localURL
        }

        try await DriveAPIClient.shared.downloadFileToTempURL(
            accountId: accountId,
            fileId: item.effectiveId,
            destinationURL: localURL
        )
        DiagnosticLogger.shared.log(
            .info,
            category: "Subtitles",
            "Downloaded external subtitle '\(item.name)' -> \(localURL.lastPathComponent)"
        )
        return localURL
    }

    func diskCacheSizeBytesAsync() async -> Int64 {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [fileManager, subsDirURL] in
                guard let files = try? fileManager.contentsOfDirectory(
                    at: subsDirURL,
                    includingPropertiesForKeys: [.fileSizeKey]
                ) else {
                    continuation.resume(returning: 0)
                    return
                }
                var total: Int64 = 0
                for url in files {
                    if let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
                       let size = vals.fileSize {
                        total += Int64(size)
                    }
                }
                continuation.resume(returning: total)
            }
        }
    }

    func clearCache() {
        if let files = try? fileManager.contentsOfDirectory(at: subsDirURL, includingPropertiesForKeys: nil) {
            for url in files {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    func clearCache(forAccountId accountId: String) {
        let prefix = "\(Self.accountPrefix(for: accountId))_"
        if let files = try? fileManager.contentsOfDirectory(at: subsDirURL, includingPropertiesForKeys: nil) {
            for url in files where url.lastPathComponent.hasPrefix(prefix) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private static func accountPrefix(for accountId: String) -> String {
        let digest = SHA256.hash(data: Data(accountId.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func normalizedBaseName(_ fileName: String) -> String {
        return (fileName as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func preferenceScore(for item: DriveItem) -> Int {
        let lower = item.name.lowercased()
        var score = 0
        if lower.contains(".id.") || lower.contains(".ind.") || lower.contains("[id]") || lower.contains("indo") {
            score += 20
        } else if lower.contains(".en.") || lower.contains(".eng.") {
            score += 10
        }
        if item.fileExtension == "ass" || item.fileExtension == "ssa" {
            score += 5
        }
        return score
    }
}
