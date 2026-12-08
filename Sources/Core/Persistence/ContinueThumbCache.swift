import Foundation
import UIKit

/// Stores lightweight Continue Watching thumbnails at `Library/Caches/ContinueThumbs/{fileId}.jpg` (PRD §12).
final class ContinueThumbCache {
    static let shared = ContinueThumbCache()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.rafi.drivestream.continuethumbs", qos: .utility)
    private let thumbsDirURL: URL

    private init() {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        thumbsDirURL = caches.appendingPathComponent("ContinueThumbs", isDirectory: true)
        try? fileManager.createDirectory(at: thumbsDirURL, withIntermediateDirectories: true)
    }

    func thumbnailURL(for fileId: String) -> URL {
        let safeId = fileId.replacingOccurrences(of: "/", with: "_")
        return thumbsDirURL.appendingPathComponent("\(safeId).jpg")
    }

    func loadThumbnail(for fileId: String) -> UIImage? {
        let url = thumbnailURL(for: fileId)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    func saveThumbnail(_ image: UIImage, for fileId: String) {
        let url = thumbnailURL(for: fileId)
        queue.async {
            if let jpeg = image.jpegData(compressionQuality: 0.78) {
                try? jpeg.write(to: url, options: .atomic)
            }
        }
    }

    func cacheThumbnailIfNeeded(for item: DriveItem, accountId: String) {
        let url = thumbnailURL(for: item.effectiveId)
        if fileManager.fileExists(atPath: url.path) { return }
        guard item.thumbnailLink != nil else { return }

        Task(priority: .utility) {
            if let img = await DriveImagePipeline.shared.loadThumbnail(for: item, accountId: accountId) {
                self.saveThumbnail(img, for: item.effectiveId)
            }
        }
    }

    func diskSizeBytesAsync() async -> Int64 {
        return await withCheckedContinuation { continuation in
            queue.async { [fileManager, thumbsDirURL] in
                guard let files = try? fileManager.contentsOfDirectory(
                    at: thumbsDirURL,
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

    func clearAll() {
        queue.sync {
            if let files = try? fileManager.contentsOfDirectory(at: thumbsDirURL, includingPropertiesForKeys: nil) {
                for url in files {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
    }
}
