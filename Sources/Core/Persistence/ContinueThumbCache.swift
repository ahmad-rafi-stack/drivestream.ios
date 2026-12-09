import Combine
import CryptoKit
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

        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.memoryCache.removeAllObjects()
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.memoryCache.removeAllObjects()
        }
    }

    private static func accountPrefix(for accountId: String) -> String {
        let digest = SHA256.hash(data: Data(accountId.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func memoryKey(accountId: String, fileId: String) -> NSString {
        return "\(accountId)::\(fileId)" as NSString
    }

    func thumbnailURL(accountId: String, fileId: String) -> URL {
        let safeId = fileId.replacingOccurrences(of: "/", with: "_")
        let prefix = Self.accountPrefix(for: accountId)
        return thumbsDirURL.appendingPathComponent("\(prefix)_\(safeId).jpg")
    }

    /// Pure in-memory lookup (0ms, zero disk I/O) safe to call inside SwiftUI `body` / `init`.
    func cachedThumbnail(accountId: String, fileId: String) -> UIImage? {
        guard !accountId.isEmpty else { return nil }
        let key = Self.memoryKey(accountId: accountId, fileId: fileId)
        return memoryCache.object(forKey: key)
    }

    func loadThumbnail(accountId: String, fileId: String) -> UIImage? {
        guard !accountId.isEmpty else { return nil }
        let key = Self.memoryKey(accountId: accountId, fileId: fileId)
        if let mem = memoryCache.object(forKey: key) {
            return mem
        }
        let url = thumbnailURL(accountId: accountId, fileId: fileId)
        guard fileManager.fileExists(atPath: url.path),
              let img = UIImage(contentsOfFile: url.path) else {
            return nil
        }
        storeInMemory(img, forKey: key)
        return img
    }

    /// Loads thumbnail from memory cache immediately, or decodes from disk off the main thread on miss.
    func loadThumbnailAsync(accountId: String, fileId: String) async -> UIImage? {
        guard !accountId.isEmpty else { return nil }
        let key = Self.memoryKey(accountId: accountId, fileId: fileId)
        if let mem = memoryCache.object(forKey: key) {
            return mem
        }
        let url = thumbnailURL(accountId: accountId, fileId: fileId)
        return await withCheckedContinuation { continuation in
            queue.async { [weak self, fileManager] in
                guard let self = self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard fileManager.fileExists(atPath: url.path),
                      let img = UIImage(contentsOfFile: url.path) else {
                    continuation.resume(returning: nil)
                    return
                }
                self.storeInMemory(img, forKey: key)
                continuation.resume(returning: img)
            }
        }
    }

    func saveThumbnail(_ image: UIImage, accountId: String, fileId: String, quality: CGFloat = 0.72) {
        guard !accountId.isEmpty else { return }
        let key = Self.memoryKey(accountId: accountId, fileId: fileId)
        storeInMemory(image, forKey: key)

        let url = thumbnailURL(accountId: accountId, fileId: fileId)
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
        guard !accountId.isEmpty else { return }
        let url = thumbnailURL(accountId: accountId, fileId: item.effectiveId)
        if fileManager.fileExists(atPath: url.path) { return }
        guard item.thumbnailLink != nil else { return }

        Task(priority: .utility) {
            if let img = await DriveImagePipeline.shared.loadThumbnail(for: item, accountId: accountId) {
                // Only write fallback if a real scene frame wasn't captured in the meantime
                if !self.fileManager.fileExists(atPath: url.path) {
                    self.saveThumbnail(img, accountId: accountId, fileId: item.effectiveId, quality: 0.72)
                }
            }
        }
    }

    func removeThumbnails(for items: [(accountId: String, fileId: String)]) {
        guard !items.isEmpty else { return }
        var urlsToDelete: [URL] = []
        urlsToDelete.reserveCapacity(items.count)
        for item in items where !item.accountId.isEmpty {
            let key = Self.memoryKey(accountId: item.accountId, fileId: item.fileId)
            memoryCache.removeObject(forKey: key)
            urlsToDelete.append(thumbnailURL(accountId: item.accountId, fileId: item.fileId))
        }
        guard !urlsToDelete.isEmpty else { return }

        queue.async { [weak self, fileManager] in
            for url in urlsToDelete where fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
            // Delay revision bump slightly so SwiftUI List delete animations finish smoothly before Browser refreshes.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self?.revision &+= 1
            }
        }
    }

    func removeAll(forAccountId accountId: String, legacyFileIds: [String] = []) {
        memoryCache.removeAllObjects()
        let prefix = "\(Self.accountPrefix(for: accountId))_"
        let legacyNames = Set(legacyFileIds.map { "\($0.replacingOccurrences(of: "/", with: "_")).jpg" })
        queue.async { [weak self] in
            guard let self = self else { return }
            if let files = try? self.fileManager.contentsOfDirectory(at: self.thumbsDirURL, includingPropertiesForKeys: nil) {
                for url in files {
                    let name = url.lastPathComponent
                    if name.hasPrefix(prefix) || legacyNames.contains(name) {
                        try? self.fileManager.removeItem(at: url)
                    }
                }
            }
            DispatchQueue.main.async {
                self.revision &+= 1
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
