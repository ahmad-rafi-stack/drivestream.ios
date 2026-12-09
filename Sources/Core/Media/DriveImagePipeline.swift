import CryptoKit
import Foundation
import ImageIO
import UIKit

/// Async concurrency limiter so at most `limit` full-size ImageIO decodes run in parallel (PRD §11: max 2).
private actor AsyncDecodeSemaphore {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.available = max(1, limit)
    }

    func acquire() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            available += 1
        }
    }
}

/// Memory- and disk-bounded image pipeline tuned for 3 GB RAM devices (PRD §11).
/// - Cache key: `fileId + modifiedTime`
/// - Memory cache (`NSCache`): strict 50 MB limit, auto-cleared on background & memory warning
/// - Disk cache: 150 MB limit in `Library/Caches/DriveImages/`
/// - Full photos: streamed to temp file on disk, downsampled via ImageIO to max 2048 px with EXIF transform, max 2 parallel decodes
final class DriveImagePipeline {
    static let shared = DriveImagePipeline()

    static let memoryLimitBytes: Int = 50 * 1024 * 1024   // 50 MB
    static let diskLimitBytes: Int64 = 150 * 1024 * 1024  // 150 MB
    static let fullImageMaxPixelSize: Int = 2048
    static let previewMaxPixelSize: Int = 1600
    static let thumbnailMaxPixelSize: Int = 360

    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskQueue = DispatchQueue(label: "com.rafi.drivestream.imagecache.disk", qos: .utility)
    private let decodeSemaphore = AsyncDecodeSemaphore(limit: 2)
    private let fileManager = FileManager.default
    private let cacheDirURL: URL
    private let thumbSession: URLSession

    private init() {
        memoryCache.totalCostLimit = Self.memoryLimitBytes
        memoryCache.countLimit = 120

        let cachesDir = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        cacheDirURL = cachesDir.appendingPathComponent("DriveImages", isDirectory: true)
        try? fileManager.createDirectory(at: cacheDirURL, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        thumbSession = URLSession(configuration: config)

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.clearMemoryCache(reason: "didEnterBackground")
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.clearMemoryCache(reason: "didReceiveMemoryWarning")
        }
    }

    // MARK: - Cache Management

    func clearMemoryCache(reason: String = "manual") {
        memoryCache.removeAllObjects()
        DiagnosticLogger.shared.log(.info, category: "ImageCache", "Cleared memory image cache (\(reason))")
    }

    func clearAllCaches() {
        memoryCache.removeAllObjects()
        diskQueue.sync {
            if let files = try? fileManager.contentsOfDirectory(at: cacheDirURL, includingPropertiesForKeys: nil) {
                for file in files {
                    try? fileManager.removeItem(at: file)
                }
            }
        }
        DiagnosticLogger.shared.log(.info, category: "ImageCache", "Cleared all memory & disk image caches")
    }

    func clearCaches(forAccountId accountId: String) {
        memoryCache.removeAllObjects()
        let prefix = "\(Self.accountPrefix(for: accountId))_"
        diskQueue.async { [fileManager, cacheDirURL] in
            if let files = try? fileManager.contentsOfDirectory(at: cacheDirURL, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(prefix) {
                    try? fileManager.removeItem(at: file)
                }
            }
        }
        DiagnosticLogger.shared.log(.info, category: "ImageCache", "Cleared image caches for account \(accountId)")
    }

    func diskCacheSizeBytes() -> Int64 {
        return diskQueue.sync {
            computeDiskCacheSizeLocked()
        }
    }

    func diskCacheSizeBytesAsync() async -> Int64 {
        return await withCheckedContinuation { continuation in
            diskQueue.async { [weak self] in
                let size = self?.computeDiskCacheSizeLocked() ?? 0
                continuation.resume(returning: size)
            }
        }
    }

    private func computeDiskCacheSizeLocked() -> Int64 {
        guard let files = try? fileManager.contentsOfDirectory(
            at: cacheDirURL,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for url in files {
            if let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
               let size = vals.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    // MARK: - Thumbnail Loading (Grid / List)

    func cachedThumbnail(for item: DriveItem, accountId: String) -> UIImage? {
        let key = Self.scopedKey(prefix: "thumb", accountId: accountId, item: item)
        return memoryCache.object(forKey: key as NSString)
    }

    func loadThumbnail(for item: DriveItem, accountId: String) async -> UIImage? {
        guard let initialLink = item.thumbnailLink, !initialLink.isEmpty else {
            return nil
        }

        let key = Self.scopedKey(prefix: "thumb", accountId: accountId, item: item)
        if let mem = memoryCache.object(forKey: key as NSString) {
            return mem
        }

        let diskURL = diskFileURL(accountId: accountId, forKey: key)
        if fileManager.fileExists(atPath: diskURL.path),
           let diskImg = Self.downsampleImage(at: diskURL, maxPixelSize: Self.thumbnailMaxPixelSize) {
            storeInMemory(diskImg, forKey: key)
            touchFile(diskURL)
            return diskImg
        }

        do {
            try Task.checkCancellation()
            var imageData = try await fetchThumbnailBytes(urlString: initialLink, accountId: accountId)
            if imageData == nil {
                // Thumbnail link may have expired (403/404): refresh metadata once
                if let refreshedLink = try await DriveAPIClient.shared.refreshThumbnailLink(
                    accountId: accountId,
                    fileId: item.effectiveId
                ), !refreshedLink.isEmpty {
                    imageData = try await fetchThumbnailBytes(urlString: refreshedLink, accountId: accountId)
                }
            }

            guard let data = imageData, !data.isEmpty else { return nil }
            try Task.checkCancellation()

            let tempURL = fileManager.temporaryDirectory.appendingPathComponent("thumb_\(UUID().uuidString).tmp")
            defer { try? fileManager.removeItem(at: tempURL) }
            try data.write(to: tempURL, options: .atomic)

            guard let downsampled = Self.downsampleImage(at: tempURL, maxPixelSize: Self.thumbnailMaxPixelSize) else {
                return nil
            }
            storeInMemory(downsampled, forKey: key)
            saveImageDataToDisk(data, at: diskURL)
            return downsampled
        } catch {
            return nil
        }
    }

    // MARK: - Fast Preview Loading (=s1600, ~100-200 KB for instant Photo Viewer swiping)

    func cachedPreviewImage(for item: DriveItem, accountId: String) -> UIImage? {
        let key = Self.scopedKey(prefix: "prev1600", accountId: accountId, item: item)
        return memoryCache.object(forKey: key as NSString)
    }

    func loadPreviewImage(for item: DriveItem, accountId: String) async throws -> UIImage {
        if let full = cachedFullImage(for: item, accountId: accountId) {
            return full
        }

        let key = Self.scopedKey(prefix: "prev1600", accountId: accountId, item: item)
        if let mem = memoryCache.object(forKey: key as NSString) {
            return mem
        }

        let diskURL = diskFileURL(accountId: accountId, forKey: key)
        if fileManager.fileExists(atPath: diskURL.path) {
            await decodeSemaphore.acquire()
            let diskImg: UIImage?
            do {
                try Task.checkCancellation()
                diskImg = Self.downsampleImage(at: diskURL, maxPixelSize: Self.previewMaxPixelSize)
                await decodeSemaphore.release()
            } catch {
                await decodeSemaphore.release()
                throw error
            }
            if let diskImg = diskImg {
                storeInMemory(diskImg, forKey: key)
                touchFile(diskURL)
                return diskImg
            }
        }

        if let initialLink = item.thumbnailLink, !initialLink.isEmpty {
            try Task.checkCancellation()
            let highResURL = Self.previewURLString(from: initialLink, maxSize: Self.previewMaxPixelSize)
            var data = try? await fetchThumbnailBytes(urlString: highResURL, accountId: accountId)
            if data == nil {
                if let refreshedLink = try? await DriveAPIClient.shared.refreshThumbnailLink(
                    accountId: accountId,
                    fileId: item.effectiveId
                ), !refreshedLink.isEmpty {
                    let refreshedHighRes = Self.previewURLString(from: refreshedLink, maxSize: Self.previewMaxPixelSize)
                    data = try? await fetchThumbnailBytes(urlString: refreshedHighRes, accountId: accountId)
                }
            }

            if let imageData = data, !imageData.isEmpty {
                try Task.checkCancellation()
                let tempURL = fileManager.temporaryDirectory.appendingPathComponent("prev_\(UUID().uuidString).tmp")
                defer { try? fileManager.removeItem(at: tempURL) }
                try imageData.write(to: tempURL, options: .atomic)
                await decodeSemaphore.acquire()
                let decoded: UIImage?
                do {
                    try Task.checkCancellation()
                    decoded = Self.downsampleImage(at: tempURL, maxPixelSize: Self.previewMaxPixelSize)
                    await decodeSemaphore.release()
                } catch {
                    await decodeSemaphore.release()
                    throw error
                }
                if let decoded = decoded {
                    try Task.checkCancellation()
                    storeInMemory(decoded, forKey: key)
                    saveImageDataToDisk(imageData, at: diskURL)
                    return decoded
                }
            }
        }

        // Fallback to alt=media full image when thumbnailLink is unavailable
        return try await loadFullImage(for: item, accountId: accountId)
    }

    static func previewURLString(from thumbnailLink: String, maxSize: Int = 1600) -> String {
        if let regex = try? NSRegularExpression(pattern: "=[sw]\\d+[^&]*$", options: []) {
            let range = NSRange(thumbnailLink.startIndex..<thumbnailLink.endIndex, in: thumbnailLink)
            if regex.firstMatch(in: thumbnailLink, options: [], range: range) != nil {
                return regex.stringByReplacingMatches(
                    in: thumbnailLink,
                    options: [],
                    range: range,
                    withTemplate: "=s\(maxSize)"
                )
            }
        }
        return thumbnailLink
    }

    // MARK: - Full Photo Loading (Photo Viewer — 2048 px ImageIO Downsampling)

    func cachedFullImage(for item: DriveItem, accountId: String) -> UIImage? {
        let key = Self.scopedKey(prefix: "full", accountId: accountId, item: item)
        return memoryCache.object(forKey: key as NSString)
    }

    func loadFullImage(for item: DriveItem, accountId: String) async throws -> UIImage {
        let key = Self.scopedKey(prefix: "full", accountId: accountId, item: item)
        if let mem = memoryCache.object(forKey: key as NSString) {
            return mem
        }

        let diskURL = diskFileURL(accountId: accountId, forKey: key)
        if fileManager.fileExists(atPath: diskURL.path) {
            await decodeSemaphore.acquire()
            defer { Task { await decodeSemaphore.release() } }
            try Task.checkCancellation()
            if let decoded = Self.downsampleImage(at: diskURL, maxPixelSize: Self.fullImageMaxPixelSize) {
                storeInMemory(decoded, forKey: key)
                touchFile(diskURL)
                return decoded
            }
        }

        // Download to temp file on disk (never hold raw image bytes in RAM)
        let tempURL = fileManager.temporaryDirectory.appendingPathComponent("photo_\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: tempURL) }

        try await DriveAPIClient.shared.downloadFileToTempURL(
            accountId: accountId,
            fileId: item.effectiveId,
            destinationURL: tempURL
        )

        try Task.checkCancellation()

        // Limit parallel ImageIO decodes to max 2 (PRD §11)
        await decodeSemaphore.acquire()
        let decodedImage: UIImage?
        do {
            try Task.checkCancellation()
            decodedImage = Self.downsampleImage(at: tempURL, maxPixelSize: Self.fullImageMaxPixelSize)
            await decodeSemaphore.release()
        } catch {
            await decodeSemaphore.release()
            throw error
        }

        guard let finalImage = decodedImage else {
            throw DriveAPIError.decodingFailed("Gagal mendecode gambar.")
        }

        try Task.checkCancellation()
        storeInMemory(finalImage, forKey: key)
        let previewKey = Self.scopedKey(prefix: "prev1600", accountId: accountId, item: item)
        memoryCache.removeObject(forKey: previewKey as NSString)

        // Persist downsampled JPEG to disk cache (keeps disk cache compact & fast on revisit)
        if !Task.isCancelled, let jpegData = finalImage.jpegData(compressionQuality: 0.88) {
            saveImageDataToDisk(jpegData, at: diskURL)
        }

        return finalImage
    }

    // MARK: - ImageIO Downsampling (PRD §11)

    static func downsampleImage(at fileURL: URL, maxPixelSize: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        // Index 0 also renders first frame of GIFs cleanly for MVP (PRD §11).
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    // MARK: - Private Helpers

    private func fetchThumbnailBytes(urlString: String, accountId: String) async throws -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        // Attach Authorization header for Drive thumbnailLink (PRD §10)
        if let token = try? await TokenManager.shared.validAccessToken(for: accountId) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await thumbSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 200 {
            return data
        }
        if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 404 {
            return nil
        }
        return nil
    }

    private func storeInMemory(_ image: UIImage, forKey key: String) {
        let cost: Int
        if let cg = image.cgImage {
            cost = max(1, cg.bytesPerRow * cg.height)
        } else {
            cost = max(1, Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        }
        memoryCache.setObject(image, forKey: key as NSString, cost: cost)
    }

    private static func scopedKey(prefix: String, accountId: String, item: DriveItem) -> String {
        return "\(prefix)_\(accountId)_\(item.cacheKey)"
    }

    private static func accountPrefix(for accountId: String) -> String {
        let digest = SHA256.hash(data: Data(accountId.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func diskFileURL(accountId: String, forKey key: String) -> URL {
        let accPrefix = Self.accountPrefix(for: accountId)
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return cacheDirURL.appendingPathComponent("\(accPrefix)_\(hex)")
    }

    private func touchFile(_ url: URL) {
        diskQueue.async { [fileManager] in
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
    }

    private func saveImageDataToDisk(_ data: Data, at url: URL) {
        diskQueue.async { [weak self] in
            guard let self = self else { return }
            try? data.write(to: url, options: .atomic)
            self.enforceDiskCacheLimitLocked()
        }
    }

    private func enforceDiskCacheLimitLocked() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(at: cacheDirURL, includingPropertiesForKeys: keys) else {
            return
        }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalSize: Int64 = 0

        for url in urls {
            if let vals = try? url.resourceValues(forKeys: Set(keys)),
               let size = vals.fileSize {
                let s = Int64(size)
                totalSize += s
                entries.append((url, s, vals.contentModificationDate ?? .distantPast))
            }
        }

        guard totalSize > Self.diskLimitBytes else { return }

        // Evict oldest files first until below 85% of disk limit
        let targetSize = Int64(Double(Self.diskLimitBytes) * 0.85)
        entries.sort { $0.date < $1.date }
        for entry in entries {
            guard totalSize > targetSize else { break }
            try? fileManager.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }
}
