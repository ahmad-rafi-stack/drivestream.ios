import Combine
import Foundation
import UIKit

/// Stores Continue Watching scene thumbnails at `Library/Caches/ContinueThumbs/{fileId}.jpg` (PRD §12).
/// Maintains a lightweight in-memory mirror + `@Published var revision` so HomeView refreshes immediately
/// whenever a new last-watched frame is captured by MPVEngine.
final class ContinueThumbCache: ObservableObject {
    static let shared = ContinueThumbCache()

    @Published private(set) var revision: Int = 0

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.rafi.drivestream.continuethumbs", qos: .utility)
    private let memoryCache = NSCache<NSString, UIImage>()
    private let thumbsDirURL: URL

    private init() {
        memoryCache.countLimit = 40
        memoryCache.totalCostLimit = 8 * 1024 * 1024 // 8 MB cap for small 320px thumbs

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
        let key = fileId as NSString
        if let mem = memoryCache.object(forKey: key) {
            return mem
        }
        let url = thumbnailURL(for: fileId)
        guard fileManager.fileExists(atPath: url.path),
              let img = UIImage(contentsOfFile: url.path) else {
            return nil
        }
        storeInMemory(img, forKey: key)
        return img
    }

    func saveThumbnail(_ image: UIImage, for fileId: String, quality: CGFloat = 0.72) {
        let key = fileId as NSString
        storeInMemory(image, forKey: key)

        let url = thumbnailURL(for: fileId)
        queue.async { [weak self] in
            if let jpeg = image.jpegData(compressionQuality: quality) {
                try? jpeg.write(to: url, options: .atomic)
            }
            DispatchQueue.main.async {
                self?.revision &+= 1
            }
        }
    }

    /// Fallback only when no captured scene frame exists yet on disk.
    func cacheFallbackThumbnailIfMissing(for item: DriveItem, accountId: String) {
        let url = thumbnailURL(for: item.effectiveId)
        if fileManager.fileExists(atPath: url.path) { return }
        guard item.thumbnailLink != nil else { return }

        Task(priority: .utility) {
            if let img = await DriveImagePipeline.shared.loadThumbnail(for: item, accountId: accountId) {
                // Only write fallback if a real scene frame wasn't captured in the meantime
                if !self.fileManager.fileExists(atPath: url.path) {
                    self.saveThumbnail(img, for: item.effectiveId, quality: 0.72)
                }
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
        memoryCache.removeAllObjects()
        queue.sync {
            if let files = try? fileManager.contentsOfDirectory(at: thumbsDirURL, includingPropertiesForKeys: nil) {
                for url in files {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
        DispatchQueue.main.async {
            self.revision &+= 1
        }
    }

    private func storeInMemory(_ image: UIImage, forKey key: NSString) {
        let cost: Int
        if let cg = image.cgImage {
            cost = max(1, cg.bytesPerRow * cg.height)
        } else {
            cost = 256 * 1024
        }
        memoryCache.setObject(image, forKey: key, cost: cost)
    }
}
