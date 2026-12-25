import Foundation
import UIKit

/// Live transfer progress for the single currently downloading item.
/// Published on a dedicated `ObservableObject` so 4.5x/s progress ticks never trigger
/// full-tree SwiftUI re-renders across unrelated tabs or folder rows.
struct ActiveDownloadProgress: Equatable {
    let itemId: String
    let downloadedBytes: Int64
    let expectedBytes: Int64

    var progressFraction: Double {
        guard expectedBytes > 0 else { return 0.0 }
        return max(0.0, min(1.0, Double(downloadedBytes) / Double(expectedBytes)))
    }
}

@MainActor
final class ActiveDownloadProgressStore: ObservableObject {
    @Published private(set) var current: ActiveDownloadProgress?

    func update(itemId: String, downloadedBytes: Int64, expectedBytes: Int64) {
        let next = ActiveDownloadProgress(
            itemId: itemId,
            downloadedBytes: max(0, downloadedBytes),
            expectedBytes: max(0, expectedBytes)
        )
        if current != next {
            current = next
        }
    }

    func clear(ifMatching itemId: String? = nil) {
        if let target = itemId {
            if current?.itemId == target {
                current = nil
            }
        } else if current != nil {
            current = nil
        }
    }
}

/// Private, low-memory offline video download manager for Google Drive files.
/// - Streams chunks directly to disk `.part` files via `FileHandle` on a serial I/O queue (peak RAM < 1 MB).
/// - Supports HTTP `Range` resume after pause, network loss, 401 OAuth token refresh, or app relaunch.
/// - Handles Google Drive HTTP 403 `cannotDownloadAbusiveFile` via `acknowledgeAbuse=true` (PRD §4.1).
/// - Organizes downloads into smart 1-level folders matching the immediate Google Drive parent folder.
@MainActor
final class OfflineDownloadManager: ObservableObject {
    static let shared = OfflineDownloadManager()

    private static let filesEndpoint = "https://www.googleapis.com/drive/v3/files"
    private static let freeSpaceSafetyMarginBytes: Int64 = 250 * 1024 * 1024 // 250 MiB safety floor
    private static let maxErrorBodyBytes = 16 * 1024
    private static let maxNetworkRetries = 3
    private static let maxRangeResetAttempts = 2

    @Published private(set) var items: [OfflineDownloadItem] = []

    /// Volatile byte-progress publisher isolated from `@Published var items` (A10 60fps protection).
    let activeProgress = ActiveDownloadProgressStore()

    /// Active + queued download count (used for tab badge).
    var activeDownloadCount: Int {
        items.filter { $0.status.isActiveOrQueued }.count
    }

    /// Items that are currently downloading, queued, paused, or failed.
    var activeAndPendingItems: [OfflineDownloadItem] {
        items.filter { !$0.status.isCompleted }.sorted { a, b in
            let rankA = Self.sortRank(for: a.status)
            let rankB = Self.sortRank(for: b.status)
            if rankA != rankB { return rankA < rankB }
            return a.createdAt > b.createdAt
        }
    }

    /// Completed 1-level folder groups sorted naturally by display name.
    var completedFolders: [OfflineFolderGroup] {
        let completed = items.filter { $0.status.isCompleted && !$0.isLooseFile }
        let grouped = Dictionary(grouping: completed, by: { $0.folderSlug })
        return grouped.compactMap { slug, groupItems in
            let sorted = groupItems.sorted {
                $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
            }
            let displayName = sorted.first?.folderDisplayName.isEmpty == false
                ? (sorted.first?.folderDisplayName ?? slug)
                : slug
            let totalBytes = sorted.reduce(Int64(0)) { $0 + $1.displaySizeBytes }
            return OfflineFolderGroup(
                folderSlug: slug,
                displayName: displayName,
                items: sorted,
                totalBytes: totalBytes
            )
        }.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    /// Completed files downloaded from Google Drive root (`My Drive`) without a parent subfolder.
    var completedLooseFiles: [OfflineDownloadItem] {
        items
            .filter { $0.status.isCompleted && $0.isLooseFile }
            .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
    }

    /// Total bytes occupied on disk by completed offline videos.
    var totalCompletedBytes: Int64 {
        items
            .filter { $0.status.isCompleted }
            .reduce(Int64(0)) { $0 + $1.displaySizeBytes }
    }

    var totalCompletedVideoCount: Int {
        items.filter { $0.status.isCompleted }.count
    }

    private let fileManager = FileManager.default
    private let persistenceQueue = DispatchQueue(label: "com.rafi.drivestream.downloads.persist", qos: .utility)
    private let ioQueue = DispatchQueue(label: "com.rafi.drivestream.downloads.io", qos: .utility)
    private let indexURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private var indexHadCorruptLoad = false
    private var parentFolderNameCache: [String: String] = [:]
    private var pendingFolderResolutionIds: Set<String> = []
    private var isRenaming = false
    private var renamingFolderSlugsLower: Set<String> = []
    private var renamingItemIds: Set<String> = []
    private var activeTransferTask: Task<Void, Never>?
    private var activeTransferItemId: String?
    private var activeTransferSessionBridge: ActiveHTTPTransfer?
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    private init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let persistenceDir = appSupport.appendingPathComponent("Persistence", isDirectory: true)
        try? fileManager.createDirectory(at: persistenceDir, withIntermediateDirectories: true)
        indexURL = persistenceDir.appendingPathComponent("offline_downloads.json")

        _ = OfflineStorageRoot.downloadsDirectoryURL

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        items = loadIndexFromDisk()
        reconcileDiskFilesOnLaunch()
    }

    // MARK: - Lookup Helpers

    /// Fast in-memory check (zero disk `stat()` syscalls) safe for SwiftUI `body` filtering.
    func hasCompletedItem(id: String) -> Bool {
        return items.contains(where: { $0.id == id && $0.status.isCompleted })
    }

    func completedItem(id: String) -> OfflineDownloadItem? {
        guard let item = items.first(where: { $0.id == id && $0.status.isCompleted }) else {
            return nil
        }
        guard fileManager.fileExists(atPath: item.localFileURL.path) else {
            return nil
        }
        return item
    }

    func completedItem(forAccountId accountId: String, fileId: String) -> OfflineDownloadItem? {
        guard let item = items.first(where: {
            $0.sourceAccountId == accountId &&
            $0.sourceFileId == fileId &&
            $0.status.isCompleted
        }) else {
            return nil
        }
        guard fileManager.fileExists(atPath: item.localFileURL.path) else {
            return nil
        }
        return item
    }

    func existingItem(forAccountId accountId: String, fileId: String) -> OfflineDownloadItem? {
        return items.first(where: { $0.sourceAccountId == accountId && $0.sourceFileId == fileId })
    }

    func playlistForItem(_ item: OfflineDownloadItem) -> [OfflineDownloadItem] {
        return items
            .filter { $0.status.isCompleted && $0.folderSlug == item.folderSlug }
            .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
    }

    func folderGroup(forSlug slug: String) -> OfflineFolderGroup? {
        return completedFolders.first(where: { $0.folderSlug == slug })
    }

    /// Returns the most recent watch record across the local offline item and its original Google Drive file.
    func resolvedWatchRecord(for item: OfflineDownloadItem) -> WatchRecord? {
        let localRecord = ActiveSessionStore.shared.loadWatchRecord(accountId: "local", fileId: item.id)
        let driveRecord = ActiveSessionStore.shared.loadWatchRecord(
            accountId: item.sourceAccountId,
            fileId: item.sourceFileId
        )
        switch (localRecord, driveRecord) {
        case let (local?, drive?):
            return local.lastPlayedAt >= drive.lastPlayedAt ? local : drive
        case let (local?, nil):
            return local
        case let (nil, drive?):
            return drive
        case (nil, nil):
            return nil
        }
    }

    /// Scans sidecar subtitle files inside the item's local directory (both indexed and same-base-name files).
    func localSubtitleURLs(for item: OfflineDownloadItem) -> [URL] {
        var seenPaths: Set<String> = []
        var result: [URL] = []
        let supportedExts: Set<String> = ["ass", "ssa", "srt", "vtt"]

        for url in item.localSubtitleURLs {
            if fileManager.fileExists(atPath: url.path) && !seenPaths.contains(url.path) {
                seenPaths.insert(url.path)
                result.append(url)
            }
        }

        let dirURL = item.localFileURL.deletingLastPathComponent()
        let videoBase = ExternalSubtitleManager.normalizedBaseName(item.fileName)
        if !videoBase.isEmpty,
           let entries = try? fileManager.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil) {
            for url in entries {
                let ext = url.pathExtension.lowercased()
                guard supportedExts.contains(ext) else { continue }
                let subBase = ExternalSubtitleManager.normalizedBaseName(url.lastPathComponent)
                let matches = (subBase == videoBase) ||
                    subBase.hasPrefix(videoBase + ".") ||
                    subBase.hasPrefix(videoBase + "_") ||
                    subBase.hasPrefix(videoBase + "-") ||
                    subBase.hasPrefix(videoBase + " ")
                if matches && !seenPaths.contains(url.path) {
                    seenPaths.insert(url.path)
                    result.append(url)
                }
            }
        }

        return result.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    nonisolated static func queryAvailableDeviceSpaceBytes() -> Int64? {
        let url = OfflineStorageRoot.downloadsDirectoryURL
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage,
           capacity >= 0 {
            return capacity
        }
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity,
           capacity >= 0 {
            return Int64(capacity)
        }
        return nil
    }

    func availableDeviceSpaceBytes() -> Int64? {
        return Self.queryAvailableDeviceSpaceBytes()
    }

    private var pendingRemainingBytes: Int64 {
        let live = activeProgress.current
        return items.reduce(Int64(0)) { acc, item in
            guard item.status.isActiveOrQueued else { return acc }
            let downloaded: Int64
            let expected: Int64
            if let live = live, live.itemId == item.id {
                downloaded = max(item.downloadedBytes, live.downloadedBytes)
                expected = live.expectedBytes > 0 ? live.expectedBytes : item.expectedBytes
            } else {
                downloaded = item.downloadedBytes
                expected = item.expectedBytes
            }
            let remaining = max(0, expected - downloaded)
            return acc + remaining
        }
    }

    // MARK: - Enqueue & Controls

    enum EnqueueResult: Equatable {
        case enqueued(folderName: String)
        case alreadyDownloaded
        case alreadyInProgress
        case resumed
        case insufficientStorage(requiredBytes: Int64, availableBytes: Int64)
    }

    /// Enqueues a Google Drive video for private offline download with smart 1-level folder organization.
    @discardableResult
    func enqueueDownload(
        item: DriveItem,
        accountId: String,
        explicitFolderName: String?,
        matchingSubtitles: [DriveItem] = []
    ) -> EnqueueResult {
        if let existing = existingItem(forAccountId: accountId, fileId: item.effectiveId) {
            if existing.status.isCompleted && fileManager.fileExists(atPath: existing.localFileURL.path) {
                return .alreadyDownloaded
            }
            if existing.status.isActiveOrQueued {
                return .alreadyInProgress
            }
            if existing.status.isCompleted {
                // Local file vanished from disk while index still marked .completed -> reset cleanly before re-queuing
                updateItem(id: existing.id) {
                    $0.status = .paused
                    $0.downloadedBytes = 0
                    $0.completedAt = nil
                }
            }
            // Item existed as paused/failed or missing file -> resume/retry cleanly
            resumeDownload(id: existing.id)
            return .resumed
        }

        let expectedBytes = max(0, item.size ?? 0)
        if expectedBytes > 0, let freeBytes = availableDeviceSpaceBytes() {
            let needed = expectedBytes + pendingRemainingBytes + Self.freeSpaceSafetyMarginBytes
            if freeBytes < needed {
                return .insufficientStorage(requiredBytes: needed, availableBytes: freeBytes)
            }
        }

        let sanitizedFolder = OfflineStorageRoot.sanitizeFolderSlug(explicitFolderName)
        let id = UUID().uuidString
        let safeFileName = OfflineStorageRoot.sanitizeFileName(
            item.name,
            fallbackExt: item.fileExtension.isEmpty ? "mkv" : item.fileExtension
        )
        let relativeFilePath = makeUniqueRelativePath(folderSlug: sanitizedFolder.slug, fileName: safeFileName)
        let partFileName = ".part_\(id).\(item.fileExtension.isEmpty ? "tmp" : item.fileExtension)"
        let relativePartPath = sanitizedFolder.slug.isEmpty
            ? partFileName
            : "\(sanitizedFolder.slug)/\(partFileName)"

        let durationSeconds: Double? = item.videoMediaMetadata?.durationMillis.flatMap { millis in
            millis > 0 ? (Double(millis) / 1000.0) : nil
        }

        let pendingSubs = matchingSubtitles.map { sub in
            PendingSidecarSubtitle(
                fileId: sub.effectiveId,
                fileName: sub.name,
                modifiedTime: sub.modifiedTime
            )
        }

        let newItem = OfflineDownloadItem(
            id: id,
            sourceAccountId: accountId,
            sourceFileId: item.effectiveId,
            fileName: item.name,
            fileExtension: item.fileExtension,
            folderDisplayName: sanitizedFolder.displayName,
            folderSlug: sanitizedFolder.slug,
            relativeFilePath: relativeFilePath,
            relativePartPath: relativePartPath,
            sidecarSubtitleRelativePaths: [],
            pendingSubtitles: pendingSubs,
            expectedBytes: expectedBytes,
            downloadedBytes: 0,
            durationSeconds: durationSeconds,
            status: .queued,
            createdAt: Date(),
            completedAt: nil
        )

        items.insert(newItem, at: 0)
        persistIndexAsync()

        // Seed instant preview thumbnail for the local item if already cached for the Drive item
        seedLocalThumbnailIfCached(for: newItem, driveItem: item)

        // If downloaded from "Semua Drive" search (explicitFolderName == nil) and item has a parent,
        // resolve the 1-level parent folder name asynchronously before starting transfer.
        let needsParentLookup = (explicitFolderName == nil) && !(item.parents.first ?? "").isEmpty
        if needsParentLookup, let parentId = item.parents.first {
            pendingFolderResolutionIds.insert(id)
            Task { [weak self] in
                await self?.resolveAndAssignSmartFolder(
                    downloadId: id,
                    accountId: accountId,
                    parentFolderId: parentId
                )
                self?.pendingFolderResolutionIds.remove(id)
                self?.startNextQueuedIfIdle()
            }
        } else {
            startNextQueuedIfIdle()
        }

        let displayTarget = sanitizedFolder.displayName.isEmpty ? "Unduhan" : sanitizedFolder.displayName
        DiagnosticLogger.shared.log(
            .info,
            category: "Downloads",
            "Enqueued '\(item.name)' -> folder='\(displayTarget)' expected=\(AppPreferences.formatByteCount(expectedBytes)) subs=\(pendingSubs.count)"
        )
        return .enqueued(folderName: displayTarget)
    }

    func pauseDownload(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        switch items[idx].status {
        case .downloading:
            syncActiveProgressIntoItemIfNeeded(id: id)
            items[idx].status = .paused
            cancelActiveTransfer(keepPartFile: true)
            persistIndexAsync()
            startNextQueuedIfIdle()
        case .queued:
            items[idx].status = .paused
            persistIndexAsync()
        default:
            break
        }
    }

    func resumeDownload(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        switch items[idx].status {
        case .paused, .failed:
            items[idx].status = .queued
            persistIndexAsync()
            startNextQueuedIfIdle()
        default:
            break
        }
    }

    func cancelAndRemoveDownload(id: String) {
        deleteItems(ids: [id])
    }

    func deleteItem(_ item: OfflineDownloadItem) {
        deleteItems(ids: [item.id])
    }

    func deleteItems(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        var removedItems: [OfflineDownloadItem] = []

        if let activeId = activeTransferItemId, ids.contains(activeId) {
            cancelActiveTransfer(keepPartFile: false)
        }

        items.removeAll { item in
            if ids.contains(item.id) {
                removedItems.append(item)
                return true
            }
            return false
        }
        guard !removedItems.isEmpty else { return }

        persistIndexAsync()

        // Clean up local watch records & thumbnails in batch
        let watchRecordIds = Set(removedItems.map { "local::\($0.id)" })
        _ = ActiveSessionStore.shared.deleteWatchRecords(ids: watchRecordIds)
        ContinueThumbCache.shared.removeThumbnails(
            for: removedItems.map { (accountId: "local", fileId: $0.id) }
        )

        // Remove disk files and prune now-empty folders off main thread
        let fileURLs = removedItems.flatMap { item -> [URL] in
            [item.localFileURL, item.partFileURL] + item.localSubtitleURLs
        }
        let folderSlugs = Set(removedItems.compactMap { $0.folderSlug.isEmpty ? nil : $0.folderSlug })

        ioQueue.async { [fileManager] in
            for url in fileURLs where fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
            for slug in folderSlugs {
                let dir = OfflineStorageRoot.downloadsDirectoryURL.appendingPathComponent(slug, isDirectory: true)
                if let contents = try? fileManager.contentsOfDirectory(atPath: dir.path), contents.isEmpty {
                    try? fileManager.removeItem(at: dir)
                }
            }
        }

        DiagnosticLogger.shared.log(
            .info,
            category: "Downloads",
            "Deleted \(removedItems.count) offline download item(s)"
        )
        startNextQueuedIfIdle()
    }

    func deleteFolder(slug: String) {
        let matchingIds = Set(items.filter { $0.folderSlug == slug }.map { $0.id })
        deleteItems(ids: matchingIds)
    }

    // MARK: - Rename Folder & File (Preserves Watch History, Thumbnails & Sidecar Subtitles)

    enum RenameError: LocalizedError, Equatable {
        case invalidName(String)
        case downloadInProgress(String)
        case notFound
        case fileSystemError(String)

        var errorDescription: String? {
            switch self {
            case .invalidName(let msg): return msg
            case .downloadInProgress(let msg): return msg
            case .notFound: return "Item tidak ditemukan."
            case .fileSystemError(let msg): return msg
            }
        }
    }

    @discardableResult
    func renameFolder(fromSlug oldSlug: String, toNewDisplayName rawNewName: String) async -> Result<String, RenameError> {
        guard !isRenaming else {
            return .failure(.downloadInProgress("Proses ubah nama lain sedang berlangsung. Coba sebentar lagi."))
        }
        guard !oldSlug.isEmpty else {
            return .failure(.notFound)
        }
        let sanitized = OfflineStorageRoot.sanitizeFolderSlug(rawNewName)
        guard !sanitized.slug.isEmpty else {
            return .failure(.invalidName("Nama folder tidak valid atau kosong."))
        }

        let matchingItems = items.filter { $0.folderSlug == oldSlug }
        guard !matchingItems.isEmpty else {
            return .failure(.notFound)
        }
        let matchingIds = Set(matchingItems.map { $0.id })

        let oldSlugLower = oldSlug.lowercased()
        let newSlugLower = sanitized.slug.lowercased()

        let hasActiveInOld = matchingItems.contains { $0.status.isDownloading }
        let hasActiveInTarget = items.contains {
            !$0.folderSlug.isEmpty &&
            $0.folderSlug.lowercased() == newSlugLower &&
            $0.status.isDownloading
        }
        if hasActiveInOld || hasActiveInTarget {
            return .failure(.downloadInProgress("Jeda unduhan aktif di folder ini terlebih dahulu sebelum mengubah nama."))
        }

        let newSlug = sanitized.slug
        let newDisplay = sanitized.displayName

        // Display-name-only update (slug unchanged)
        if newSlug == oldSlug {
            for idx in items.indices where matchingIds.contains(items[idx].id) {
                items[idx].folderDisplayName = newDisplay
            }
            persistIndexAsync()
            return .success(newDisplay)
        }

        // Case-insensitive same folder on APFS (e.g. "naruto" -> "Naruto")
        let isCaseOnlyFolderRename = (newSlugLower == oldSlugLower)
        let rootURL = OfflineStorageRoot.downloadsDirectoryURL
        let oldDirURL = rootURL.appendingPathComponent(oldSlug, isDirectory: true)
        let newDirURL = rootURL.appendingPathComponent(newSlug, isDirectory: true)

        if isCaseOnlyFolderRename {
            isRenaming = true
            renamingFolderSlugsLower = [oldSlugLower]
            renamingItemIds = matchingIds
            defer {
                isRenaming = false
                renamingFolderSlugsLower.removeAll()
                renamingItemIds.removeAll()
                startNextQueuedIfIdle()
            }

            let moveError: String? = await withCheckedContinuation { continuation in
                ioQueue.async { [fileManager] in
                    guard fileManager.fileExists(atPath: oldDirURL.path) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let tempDirURL = rootURL.appendingPathComponent(".rename_\(UUID().uuidString)", isDirectory: true)
                    var movedToTemp = false
                    do {
                        try fileManager.moveItem(at: oldDirURL, to: tempDirURL)
                        movedToTemp = true
                        try fileManager.moveItem(at: tempDirURL, to: newDirURL)
                        OfflineStorageRoot.ensureDirectoryExcludedFromBackup(newDirURL)
                        continuation.resume(returning: nil)
                    } catch {
                        if movedToTemp &&
                            fileManager.fileExists(atPath: tempDirURL.path) &&
                            !fileManager.fileExists(atPath: oldDirURL.path) {
                            try? fileManager.moveItem(at: tempDirURL, to: oldDirURL)
                        }
                        continuation.resume(returning: "Gagal mengubah nama folder: \(error.localizedDescription)")
                    }
                }
            }
            if let err = moveError {
                return .failure(.fileSystemError(err))
            }

            for idx in items.indices where matchingIds.contains(items[idx].id) {
                items[idx].folderDisplayName = newDisplay
                items[idx].folderSlug = newSlug
                let fileNameOnly = (items[idx].relativeFilePath as NSString).lastPathComponent
                items[idx].relativeFilePath = "\(newSlug)/\(fileNameOnly)"
                let partNameOnly = (items[idx].relativePartPath as NSString).lastPathComponent
                items[idx].relativePartPath = "\(newSlug)/\(partNameOnly)"
                items[idx].sidecarSubtitleRelativePaths = items[idx].sidecarSubtitleRelativePaths.map { rel in
                    let subName = (rel as NSString).lastPathComponent
                    return "\(newSlug)/\(subName)"
                }
            }
            persistIndexAsync()
            FolderTrackPreferencesStore.shared.renameFolderKey(
                accountId: "local",
                fromFolderId: oldSlug,
                toFolderId: newSlug
            )
            DiagnosticLogger.shared.log(.info, category: "Downloads", "Renamed folder '\(oldSlug)' -> '\(newDisplay)'")
            return .success(newDisplay)
        }

        // Different slug (move/merge files cleanly into canonical APFS target directory)
        let existingTargetItems = items.filter {
            !matchingIds.contains($0.id) &&
            !$0.folderSlug.isEmpty &&
            $0.folderSlug.lowercased() == newSlugLower
        }
        let existingTargetIds = Set(existingTargetItems.map { $0.id })
        let canonicalSlug = existingTargetItems.first?.folderSlug ?? newSlug
        let canonicalDisplay: String
        if let existingFirst = existingTargetItems.first, !existingFirst.folderDisplayName.isEmpty {
            canonicalDisplay = existingFirst.folderDisplayName
        } else {
            canonicalDisplay = newDisplay
        }
        let targetDirURL = rootURL.appendingPathComponent(canonicalSlug, isDirectory: true)

        var reservedLowerPaths = Set<String>()
        for item in items where !matchingIds.contains(item.id) {
            reservedLowerPaths.insert(item.relativeFilePath.lowercased())
            for subRel in item.sidecarSubtitleRelativePaths {
                reservedLowerPaths.insert(subRel.lowercased())
            }
        }

        struct PlannedMove {
            let itemId: String
            let oldVideoURL: URL
            let newVideoURL: URL
            let newRelVideoPath: String
            let oldPartURL: URL
            let newPartURL: URL
            let newRelPartPath: String
            let subMoves: [(oldURL: URL, newURL: URL, newRelPath: String)]
        }

        var plans: [PlannedMove] = []
        for item in matchingItems {
            let videoBaseName = (item.relativeFilePath as NSString).lastPathComponent
            let uniqueVideoRel = Self.nextUniqueRelativePath(
                folderSlug: canonicalSlug,
                fileName: videoBaseName,
                reservedLowerPaths: &reservedLowerPaths,
                fileManager: fileManager
            )
            let partBaseName = (item.relativePartPath as NSString).lastPathComponent
            let newRelPart = "\(canonicalSlug)/\(partBaseName)"

            var subMoves: [(oldURL: URL, newURL: URL, newRelPath: String)] = []
            for oldSubRel in item.sidecarSubtitleRelativePaths {
                let subBaseName = (oldSubRel as NSString).lastPathComponent
                let newSubRel = Self.nextUniqueRelativePath(
                    folderSlug: canonicalSlug,
                    fileName: subBaseName,
                    reservedLowerPaths: &reservedLowerPaths,
                    fileManager: fileManager
                )
                subMoves.append((
                    oldURL: rootURL.appendingPathComponent(oldSubRel),
                    newURL: rootURL.appendingPathComponent(newSubRel),
                    newRelPath: newSubRel
                ))
            }

            plans.append(PlannedMove(
                itemId: item.id,
                oldVideoURL: item.localFileURL,
                newVideoURL: rootURL.appendingPathComponent(uniqueVideoRel),
                newRelVideoPath: uniqueVideoRel,
                oldPartURL: item.partFileURL,
                newPartURL: rootURL.appendingPathComponent(newRelPart),
                newRelPartPath: newRelPart,
                subMoves: subMoves
            ))
        }

        isRenaming = true
        renamingFolderSlugsLower = [oldSlugLower, canonicalSlug.lowercased()]
        renamingItemIds = matchingIds.union(existingTargetIds)
        defer {
            isRenaming = false
            renamingFolderSlugsLower.removeAll()
            renamingItemIds.removeAll()
            startNextQueuedIfIdle()
        }

        let moveError: String? = await withCheckedContinuation { continuation in
            ioQueue.async { [fileManager] in
                let targetExistedBefore = fileManager.fileExists(atPath: targetDirURL.path)
                OfflineStorageRoot.ensureDirectoryExcludedFromBackup(targetDirURL)
                var completedMoves: [(from: URL, to: URL)] = []
                do {
                    for plan in plans {
                        if fileManager.fileExists(atPath: plan.oldVideoURL.path) {
                            try fileManager.moveItem(at: plan.oldVideoURL, to: plan.newVideoURL)
                            completedMoves.append((from: plan.oldVideoURL, to: plan.newVideoURL))
                            OfflineStorageRoot.markFileExcludedFromBackup(plan.newVideoURL)
                        }
                        if fileManager.fileExists(atPath: plan.oldPartURL.path) {
                            if fileManager.fileExists(atPath: plan.newPartURL.path) {
                                try? fileManager.removeItem(at: plan.newPartURL)
                            }
                            try fileManager.moveItem(at: plan.oldPartURL, to: plan.newPartURL)
                            completedMoves.append((from: plan.oldPartURL, to: plan.newPartURL))
                            OfflineStorageRoot.markFileExcludedFromBackup(plan.newPartURL)
                        }
                        for sub in plan.subMoves where fileManager.fileExists(atPath: sub.oldURL.path) {
                            try fileManager.moveItem(at: sub.oldURL, to: sub.newURL)
                            completedMoves.append((from: sub.oldURL, to: sub.newURL))
                            OfflineStorageRoot.markFileExcludedFromBackup(sub.newURL)
                        }
                    }
                    if let remaining = try? fileManager.contentsOfDirectory(atPath: oldDirURL.path), remaining.isEmpty {
                        try? fileManager.removeItem(at: oldDirURL)
                    }
                    continuation.resume(returning: nil)
                } catch {
                    for move in completedMoves.reversed() {
                        if fileManager.fileExists(atPath: move.to.path) && !fileManager.fileExists(atPath: move.from.path) {
                            try? fileManager.moveItem(at: move.to, to: move.from)
                        }
                    }
                    if !targetExistedBefore,
                       let remaining = try? fileManager.contentsOfDirectory(atPath: targetDirURL.path),
                       remaining.isEmpty {
                        try? fileManager.removeItem(at: targetDirURL)
                    }
                    continuation.resume(returning: "Gagal memindahkan berkas folder: \(error.localizedDescription)")
                }
            }
        }
        if let err = moveError {
            return .failure(.fileSystemError(err))
        }

        for plan in plans {
            guard let idx = items.firstIndex(where: { $0.id == plan.itemId }) else { continue }
            items[idx].folderDisplayName = canonicalDisplay
            items[idx].folderSlug = canonicalSlug
            items[idx].relativeFilePath = plan.newRelVideoPath
            items[idx].relativePartPath = plan.newRelPartPath
            items[idx].sidecarSubtitleRelativePaths = plan.subMoves.map { $0.newRelPath }
        }
        // Keep slug & display name unified across all case-matching items in the merged folder
        let canonicalLower = canonicalSlug.lowercased()
        for idx in items.indices where !items[idx].folderSlug.isEmpty && items[idx].folderSlug.lowercased() == canonicalLower {
            items[idx].folderDisplayName = canonicalDisplay
            if items[idx].folderSlug != canonicalSlug {
                items[idx].folderSlug = canonicalSlug
                let fileNameOnly = (items[idx].relativeFilePath as NSString).lastPathComponent
                items[idx].relativeFilePath = "\(canonicalSlug)/\(fileNameOnly)"
                let partNameOnly = (items[idx].relativePartPath as NSString).lastPathComponent
                items[idx].relativePartPath = "\(canonicalSlug)/\(partNameOnly)"
                items[idx].sidecarSubtitleRelativePaths = items[idx].sidecarSubtitleRelativePaths.map { rel in
                    let subName = (rel as NSString).lastPathComponent
                    return "\(canonicalSlug)/\(subName)"
                }
            }
        }
        persistIndexAsync()
        FolderTrackPreferencesStore.shared.renameFolderKey(
            accountId: "local",
            fromFolderId: oldSlug,
            toFolderId: canonicalSlug
        )
        DiagnosticLogger.shared.log(.info, category: "Downloads", "Renamed folder '\(oldSlug)' -> '\(canonicalDisplay)' (\(plans.count) item(s))")
        return .success(canonicalDisplay)
    }

    @discardableResult
    func renameItem(id: String, toNewName rawNewName: String) async -> Result<String, RenameError> {
        guard !isRenaming else {
            return .failure(.downloadInProgress("Proses ubah nama lain sedang berlangsung. Coba sebentar lagi."))
        }
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            return .failure(.notFound)
        }
        if items[idx].status.isDownloading {
            return .failure(.downloadInProgress("Jeda unduhan aktif terlebih dahulu sebelum mengubah nama file."))
        }

        let trimmed = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidName("Nama file tidak boleh kosong."))
        }

        let item = items[idx]
        let originalExt = item.fileExtension.isEmpty
            ? (item.fileName as NSString).pathExtension.lowercased()
            : item.fileExtension.lowercased()

        let withPreservedExt: String
        if !originalExt.isEmpty {
            let extSuffix = ".\(originalExt)"
            let rawBase: String
            if trimmed.lowercased().hasSuffix(extSuffix) {
                rawBase = String(trimmed.dropLast(extSuffix.count))
            } else {
                rawBase = trimmed
            }
            let cleanBase = rawBase.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            guard !cleanBase.isEmpty else {
                return .failure(.invalidName("Nama file tidak valid."))
            }
            withPreservedExt = "\(cleanBase).\(originalExt)"
        } else {
            withPreservedExt = trimmed
        }

        let sanitizedFileName = OfflineStorageRoot.sanitizeFileName(
            withPreservedExt,
            fallbackExt: originalExt.isEmpty ? "mkv" : originalExt
        )
        if sanitizedFileName == item.fileName {
            return .success(item.fileName)
        }

        let oldURL = item.localFileURL
        let newRelPath: String
        let isCaseOnlyFileRename: Bool
        let candidateRel = item.folderSlug.isEmpty ? sanitizedFileName : "\(item.folderSlug)/\(sanitizedFileName)"
        if candidateRel.lowercased() == item.relativeFilePath.lowercased() {
            newRelPath = candidateRel
            isCaseOnlyFileRename = true
        } else {
            newRelPath = makeUniqueRelativePath(folderSlug: item.folderSlug, fileName: sanitizedFileName, excludingId: item.id)
            isCaseOnlyFileRename = false
        }

        let newURL = OfflineStorageRoot.downloadsDirectoryURL.appendingPathComponent(newRelPath)

        isRenaming = true
        renamingItemIds = [item.id]
        if !item.folderSlug.isEmpty {
            renamingFolderSlugsLower = [item.folderSlug.lowercased()]
        }
        defer {
            isRenaming = false
            renamingItemIds.removeAll()
            renamingFolderSlugsLower.removeAll()
            startNextQueuedIfIdle()
        }

        let moveError: String? = await withCheckedContinuation { continuation in
            ioQueue.async { [fileManager] in
                guard fileManager.fileExists(atPath: oldURL.path) else {
                    continuation.resume(returning: nil)
                    return
                }
                var movedTempURL: URL?
                do {
                    if isCaseOnlyFileRename {
                        let tempURL = oldURL.deletingLastPathComponent().appendingPathComponent(".rename_\(UUID().uuidString)")
                        try fileManager.moveItem(at: oldURL, to: tempURL)
                        movedTempURL = tempURL
                        try fileManager.moveItem(at: tempURL, to: newURL)
                    } else {
                        try fileManager.moveItem(at: oldURL, to: newURL)
                    }
                    OfflineStorageRoot.markFileExcludedFromBackup(newURL)
                    continuation.resume(returning: nil)
                } catch {
                    if let tempURL = movedTempURL,
                       fileManager.fileExists(atPath: tempURL.path),
                       !fileManager.fileExists(atPath: oldURL.path) {
                        try? fileManager.moveItem(at: tempURL, to: oldURL)
                    }
                    continuation.resume(returning: "Gagal mengubah nama file: \(error.localizedDescription)")
                }
            }
        }
        if let err = moveError {
            return .failure(.fileSystemError(err))
        }

        guard let currentIdx = items.firstIndex(where: { $0.id == id }) else {
            return .failure(.notFound)
        }
        let finalFileName = (newRelPath as NSString).lastPathComponent
        items[currentIdx].fileName = finalFileName
        items[currentIdx].relativeFilePath = newRelPath
        persistIndexAsync()

        ActiveSessionStore.shared.updateWatchRecordFileName(
            accountId: "local",
            fileId: item.id,
            newFileName: finalFileName
        )

        DiagnosticLogger.shared.log(.info, category: "Downloads", "Renamed offline file '\(item.fileName)' -> '\(finalFileName)'")
        return .success(finalFileName)
    }

    /// Cancels any active/queued downloads belonging to a removed Google account while preserving already completed offline files.
    func cancelActiveDownloads(forAccountId accountId: String) {
        let toRemove = Set(items.filter {
            $0.sourceAccountId == accountId && !$0.status.isCompleted
        }.map { $0.id })
        guard !toRemove.isEmpty else { return }
        DiagnosticLogger.shared.log(
            .info,
            category: "Downloads",
            "Cancelling \(toRemove.count) incomplete download(s) for removed account \(accountId)"
        )
        deleteItems(ids: toRemove)
    }

    // MARK: - Smart 1-Level Parent Folder Resolution

    private func resolveAndAssignSmartFolder(
        downloadId: String,
        accountId: String,
        parentFolderId: String
    ) async {
        guard parentFolderId != "root" else { return }

        let resolvedName: String?
        if let cached = parentFolderNameCache[parentFolderId] {
            resolvedName = cached
        } else {
            do {
                let meta = try await DriveAPIClient.shared.fetchFileMetadata(
                    accountId: accountId,
                    fileId: parentFolderId
                )
                let name = meta.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    parentFolderNameCache[parentFolderId] = name
                }
                resolvedName = name
            } catch {
                DiagnosticLogger.shared.log(
                    .warning,
                    category: "Downloads",
                    "Could not resolve parent folder name (\(parentFolderId)): \(error.localizedDescription)"
                )
                resolvedName = nil
            }
        }

        guard let name = resolvedName,
              let idx = items.firstIndex(where: { $0.id == downloadId }),
              (items[idx].status == .queued || (items[idx].status == .paused && items[idx].downloadedBytes == 0)) else {
            return
        }

        let sanitized = OfflineStorageRoot.sanitizeFolderSlug(name)
        guard !sanitized.slug.isEmpty else { return }

        let safeFileName = OfflineStorageRoot.sanitizeFileName(
            items[idx].fileName,
            fallbackExt: items[idx].fileExtension.isEmpty ? "mkv" : items[idx].fileExtension
        )
        items[idx].folderDisplayName = sanitized.displayName
        items[idx].folderSlug = sanitized.slug
        items[idx].relativeFilePath = makeUniqueRelativePath(folderSlug: sanitized.slug, fileName: safeFileName, excludingId: downloadId)
        let partName = ".part_\(downloadId).\(items[idx].fileExtension.isEmpty ? "tmp" : items[idx].fileExtension)"
        items[idx].relativePartPath = "\(sanitized.slug)/\(partName)"
        persistIndexAsync()
    }

    // MARK: - Serial Queue Execution

    private func startNextQueuedIfIdle() {
        guard activeTransferItemId == nil, activeTransferTask == nil else { return }
        // FIFO order: oldest queued item first (excluding items still resolving parent folder or inside a folder being renamed)
        guard let nextItem = items
            .filter({
                $0.status == .queued &&
                !pendingFolderResolutionIds.contains($0.id) &&
                !renamingItemIds.contains($0.id) &&
                ($0.folderSlug.isEmpty || !renamingFolderSlugsLower.contains($0.folderSlug.lowercased()))
            })
            .sorted(by: { $0.createdAt < $1.createdAt })
            .first else {
            endBackgroundTaskIfNeeded()
            return
        }

        guard let idx = items.firstIndex(where: { $0.id == nextItem.id }) else { return }
        items[idx].status = .downloading
        activeTransferItemId = nextItem.id
        activeProgress.update(
            itemId: nextItem.id,
            downloadedBytes: items[idx].downloadedBytes,
            expectedBytes: items[idx].expectedBytes
        )
        persistIndexAsync()
        beginBackgroundTaskIfNeeded()

        let targetId = nextItem.id
        activeTransferTask = Task { [weak self] in
            await self?.runDownloadFlow(for: targetId)
        }
    }

    private func cancelActiveTransfer(keepPartFile: Bool) {
        let cancelledId = activeTransferItemId
        let partURL: URL? = cancelledId.flatMap { id in
            items.first(where: { $0.id == id })?.partFileURL
        }
        activeTransferSessionBridge?.cancel()
        activeTransferSessionBridge = nil
        activeTransferTask?.cancel()
        activeTransferTask = nil
        activeTransferItemId = nil
        activeProgress.clear(ifMatching: cancelledId)
        endBackgroundTaskIfNeeded()

        if !keepPartFile, let url = partURL {
            ioQueue.async { [fileManager] in
                if fileManager.fileExists(atPath: url.path) {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
    }

    private func runDownloadFlow(for downloadId: String) async {
        defer {
            if activeTransferItemId == downloadId {
                activeTransferSessionBridge = nil
                activeTransferTask = nil
                activeTransferItemId = nil
                activeProgress.clear(ifMatching: downloadId)
                startNextQueuedIfIdle()
            }
        }

        guard let snapshot = items.first(where: { $0.id == downloadId }) else { return }

        // Ensure target directory exists and is excluded from iCloud Backup
        let targetDir = snapshot.localFileURL.deletingLastPathComponent()
        OfflineStorageRoot.ensureDirectoryExcludedFromBackup(targetDir)

        var acknowledgeAbuse = false
        var authRetriedForAttempt = false
        let backoffNanoseconds: [UInt64] = [1_000_000_000, 2_000_000_000, 4_000_000_000]
        var networkAttempt = 0
        var rangeResetAttempts = 0

        while !Task.isCancelled {
            guard let current = items.first(where: { $0.id == downloadId }),
                  current.status == .downloading else {
                return
            }

            let partURL = current.partFileURL
            let existingOffset = Self.fileSize(at: partURL, fileManager: fileManager)
            if existingOffset != current.downloadedBytes {
                updateItem(id: downloadId) { $0.downloadedBytes = existingOffset }
            }
            activeProgress.update(
                itemId: downloadId,
                downloadedBytes: existingOffset,
                expectedBytes: current.expectedBytes
            )

            // Re-check free disk space for remaining bytes
            let remaining = max(0, current.expectedBytes - existingOffset)
            if remaining > 0, let freeBytes = availableDeviceSpaceBytes() {
                if freeBytes < remaining + Self.freeSpaceSafetyMarginBytes {
                    failDownload(id: downloadId, message: "Ruang penyimpanan iPhone tidak cukup.")
                    return
                }
            }

            let token: String
            do {
                token = try await TokenManager.shared.validAccessToken(for: current.sourceAccountId)
            } catch is CancellationError {
                return
            } catch let oauthErr as OAuthError {
                if case .invalidGrant = oauthErr {
                    failDownload(id: downloadId, message: "Akun perlu login ulang di Pengaturan.")
                } else {
                    failDownload(id: downloadId, message: oauthErr.localizedDescription)
                }
                return
            } catch {
                failDownload(id: downloadId, message: error.localizedDescription)
                return
            }

            guard !Task.isCancelled else { return }

            let transfer = ActiveHTTPTransfer(
                fileId: current.sourceFileId,
                accessToken: token,
                resumeOffset: existingOffset,
                acknowledgeAbuse: acknowledgeAbuse,
                partURL: partURL,
                ioQueue: ioQueue,
                onProgress: { [weak self] bytesWritten, totalExpected in
                    Task { @MainActor [weak self] in
                        self?.handleTransferProgress(
                            downloadId: downloadId,
                            bytesWritten: bytesWritten,
                            totalExpected: totalExpected
                        )
                    }
                }
            )
            activeTransferSessionBridge = transfer

            let outcome = await transfer.execute()
            if activeTransferSessionBridge === transfer {
                activeTransferSessionBridge = nil
            }

            if Task.isCancelled { return }
            guard let latest = items.first(where: { $0.id == downloadId }),
                  latest.status == .downloading else {
                return
            }

            switch outcome {
            case .completed(let finalBytes):
                let finalized = await finalizeCompletedVideo(
                    downloadId: downloadId,
                    partURL: partURL,
                    finalURL: latest.localFileURL,
                    finalBytes: finalBytes
                )
                if !finalized && items.contains(where: { $0.id == downloadId }) {
                    failDownload(id: downloadId, message: "Gagal menyimpan file ke penyimpanan lokal.")
                }
                return

            case .unauthorized:
                if !authRetriedForAttempt {
                    authRetriedForAttempt = true
                    do {
                        _ = try await TokenManager.shared.refreshAfterUnauthorized(
                            accountId: latest.sourceAccountId,
                            failedToken: token
                        )
                        continue
                    } catch {
                        failDownload(id: downloadId, message: "Sesi Google kedaluwarsa. Login ulang di Pengaturan.")
                        return
                    }
                }
                failDownload(id: downloadId, message: "Akses ditolak (HTTP 401). Coba login ulang.")
                return

            case .abusiveFileConfirmationRequired:
                if !acknowledgeAbuse {
                    acknowledgeAbuse = true
                    DiagnosticLogger.shared.log(
                        .info,
                        category: "Downloads",
                        "Drive returned cannotDownloadAbusiveFile -> retrying with acknowledgeAbuse=true"
                    )
                    continue
                }
                failDownload(id: downloadId, message: "File ditolak oleh Google Drive (HTTP 403).")
                return

            case .rangeNotSatisfiable:
                let currentSize = Self.fileSize(at: partURL, fileManager: fileManager)
                if latest.expectedBytes > 0 && currentSize == latest.expectedBytes {
                    let finalized = await finalizeCompletedVideo(
                        downloadId: downloadId,
                        partURL: partURL,
                        finalURL: latest.localFileURL,
                        finalBytes: currentSize
                    )
                    if !finalized && items.contains(where: { $0.id == downloadId }) {
                        failDownload(id: downloadId, message: "Gagal menyimpan file ke penyimpanan lokal.")
                    }
                    return
                }
                rangeResetAttempts += 1
                if rangeResetAttempts > Self.maxRangeResetAttempts {
                    failDownload(id: downloadId, message: "Ukuran file di server tidak cocok untuk dilanjutkan (HTTP 416).")
                    return
                }
                // Truncate mismatched .part and restart cleanly from byte 0
                try? fileManager.removeItem(at: partURL)
                updateItem(id: downloadId) { $0.downloadedBytes = 0 }
                activeProgress.update(itemId: downloadId, downloadedBytes: 0, expectedBytes: latest.expectedBytes)
                continue

            case .retryableError(let message):
                if networkAttempt < Self.maxNetworkRetries {
                    let delay = backoffNanoseconds[min(networkAttempt, backoffNanoseconds.count - 1)]
                    networkAttempt += 1
                    DiagnosticLogger.shared.log(
                        .warning,
                        category: "Downloads",
                        "Retryable error (\(message)) -> attempt \(networkAttempt)/\(Self.maxNetworkRetries)"
                    )
                    try? await Task.sleep(nanoseconds: delay)
                    continue
                }
                failDownload(id: downloadId, message: message)
                return

            case .fatalError(let message):
                failDownload(id: downloadId, message: message)
                return

            case .cancelled:
                return
            }
        }
    }

    private func handleTransferProgress(downloadId: String, bytesWritten: Int64, totalExpected: Int64?) {
        guard activeTransferItemId == downloadId,
              let item = items.first(where: { $0.id == downloadId }),
              item.status == .downloading else { return }
        let resolvedTotal = totalExpected.flatMap { $0 > 0 ? $0 : nil } ?? item.expectedBytes
        activeProgress.update(
            itemId: downloadId,
            downloadedBytes: bytesWritten,
            expectedBytes: resolvedTotal
        )
    }

    private func syncActiveProgressIntoItemIfNeeded(id: String) {
        guard let prog = activeProgress.current, prog.itemId == id,
              let idx = items.firstIndex(where: { $0.id == id }) else { return }
        if prog.downloadedBytes > items[idx].downloadedBytes {
            items[idx].downloadedBytes = prog.downloadedBytes
        }
        if prog.expectedBytes > 0 && items[idx].expectedBytes != prog.expectedBytes {
            items[idx].expectedBytes = prog.expectedBytes
        }
    }

    private func finalizeCompletedVideo(
        downloadId: String,
        partURL: URL,
        finalURL: URL,
        finalBytes: Int64
    ) async -> Bool {
        let moved: Bool = await withCheckedContinuation { continuation in
            ioQueue.async { [fileManager] in
                do {
                    if fileManager.fileExists(atPath: finalURL.path) {
                        try fileManager.removeItem(at: finalURL)
                    }
                    try fileManager.moveItem(at: partURL, to: finalURL)
                    OfflineStorageRoot.markFileExcludedFromBackup(finalURL)
                    continuation.resume(returning: true)
                } catch {
                    DiagnosticLogger.shared.log(
                        .error,
                        category: "Downloads",
                        "Failed moving .part to final URL: \(error.localizedDescription)"
                    )
                    continuation.resume(returning: false)
                }
            }
        }
        guard moved else { return false }

        guard let snapshot = items.first(where: { $0.id == downloadId }) else { return false }

        // Best-effort download matching external subtitles into the same local folder
        var savedSubPaths = snapshot.sidecarSubtitleRelativePaths
        if !snapshot.pendingSubtitles.isEmpty {
            let folderDir = finalURL.deletingLastPathComponent()
            for sub in snapshot.pendingSubtitles {
                guard !Task.isCancelled, items.contains(where: { $0.id == downloadId }) else { break }
                let safeSubName = OfflineStorageRoot.sanitizeFileName(sub.fileName, fallbackExt: "srt")
                let subDestURL = folderDir.appendingPathComponent(safeSubName)
                do {
                    try await DriveAPIClient.shared.downloadFileToTempURL(
                        accountId: snapshot.sourceAccountId,
                        fileId: sub.fileId,
                        destinationURL: subDestURL
                    )
                    guard !Task.isCancelled, items.contains(where: { $0.id == downloadId }) else {
                        ioQueue.async { [fileManager] in
                            if fileManager.fileExists(atPath: subDestURL.path) {
                                try? fileManager.removeItem(at: subDestURL)
                            }
                            if let contents = try? fileManager.contentsOfDirectory(atPath: folderDir.path),
                               contents.isEmpty,
                               folderDir.standardizedFileURL.path != OfflineStorageRoot.downloadsDirectoryURL.standardizedFileURL.path {
                                try? fileManager.removeItem(at: folderDir)
                            }
                        }
                        break
                    }
                    OfflineStorageRoot.markFileExcludedFromBackup(subDestURL)
                    let relPath = snapshot.folderSlug.isEmpty
                        ? safeSubName
                        : "\(snapshot.folderSlug)/\(safeSubName)"
                    if !savedSubPaths.contains(relPath) {
                        savedSubPaths.append(relPath)
                    }
                } catch {
                    DiagnosticLogger.shared.log(
                        .warning,
                        category: "Downloads",
                        "Sidecar subtitle download skipped '\(sub.fileName)': \(error.localizedDescription)"
                    )
                }
            }
        }

        guard items.contains(where: { $0.id == downloadId }) else { return false }

        let actualSize = max(finalBytes, Self.fileSize(at: finalURL, fileManager: fileManager))
        activeProgress.clear(ifMatching: downloadId)
        updateItem(id: downloadId) { item in
            item.downloadedBytes = actualSize
            if item.expectedBytes <= 0 || actualSize > 0 {
                item.expectedBytes = actualSize
            }
            item.sidecarSubtitleRelativePaths = savedSubPaths
            item.pendingSubtitles = []
            item.status = .completed
            item.completedAt = Date()
        }
        persistIndexAsync()

        DiagnosticLogger.shared.log(
            .info,
            category: "Downloads",
            "Completed offline download '\(snapshot.fileName)' (\(AppPreferences.formatByteCount(actualSize))) folder='\(snapshot.folderDisplayName)' subs=\(savedSubPaths.count)"
        )
        return true
    }

    private func failDownload(id: String, message: String) {
        syncActiveProgressIntoItemIfNeeded(id: id)
        activeProgress.clear(ifMatching: id)
        updateItem(id: id) { item in
            item.status = .failed(message)
        }
        persistIndexAsync()
        DiagnosticLogger.shared.log(.warning, category: "Downloads", "Download failed (\(id)): \(message)")
    }

    private func updateItem(id: String, mutate: (inout OfflineDownloadItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
    }

    private func seedLocalThumbnailIfCached(for localItem: OfflineDownloadItem, driveItem: DriveItem) {
        if let existingScene = ContinueThumbCache.shared.loadThumbnail(
            accountId: localItem.sourceAccountId,
            fileId: localItem.sourceFileId
        ) {
            ContinueThumbCache.shared.saveThumbnail(existingScene, accountId: "local", fileId: localItem.id)
            return
        }
        if let cachedGrid = DriveImagePipeline.shared.cachedThumbnail(
            for: driveItem,
            accountId: localItem.sourceAccountId
        ) {
            ContinueThumbCache.shared.saveThumbnail(cachedGrid, accountId: "local", fileId: localItem.id)
        }
    }

    // MARK: - Background Task Protection

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskId == .invalid else { return }
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "DriveStreamOfflineDownload") { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    self.pauseActiveForBackgroundExpiration()
                    self.endBackgroundTaskIfNeeded()
                }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        guard let self = self else { return }
                        self.pauseActiveForBackgroundExpiration()
                        self.endBackgroundTaskIfNeeded()
                    }
                }
            }
        }
    }

    private func pauseActiveForBackgroundExpiration() {
        let activeId = activeTransferItemId
        if let activeId = activeId,
           let idx = items.firstIndex(where: { $0.id == activeId }),
           items[idx].status == .downloading {
            DiagnosticLogger.shared.log(
                .info,
                category: "Downloads",
                "Background time expiring -> pausing active download safely to preserve .part file"
            )
            syncActiveProgressIntoItemIfNeeded(id: activeId)
            items[idx].status = .paused
        }
        activeTransferSessionBridge?.cancel()
        activeTransferSessionBridge = nil
        activeTransferTask?.cancel()
        activeTransferTask = nil
        activeTransferItemId = nil
        activeProgress.clear(ifMatching: activeId)
        persistIndexSync()
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskId != .invalid else { return }
        let id = backgroundTaskId
        backgroundTaskId = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Path Collision & Startup Reconciliation

    private static func nextUniqueRelativePath(
        folderSlug: String,
        fileName: String,
        reservedLowerPaths: inout Set<String>,
        fileManager: FileManager
    ) -> String {
        let ext = (fileName as NSString).pathExtension
        let base = (fileName as NSString).deletingPathExtension

        var candidateName = fileName
        var counter = 2
        while true {
            let rel = folderSlug.isEmpty ? candidateName : "\(folderSlug)/\(candidateName)"
            let lowerRel = rel.lowercased()
            let fullURL = OfflineStorageRoot.downloadsDirectoryURL.appendingPathComponent(rel)
            if !reservedLowerPaths.contains(lowerRel) && !fileManager.fileExists(atPath: fullURL.path) {
                reservedLowerPaths.insert(lowerRel)
                return rel
            }
            candidateName = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            counter += 1
        }
    }

    private func makeUniqueRelativePath(folderSlug: String, fileName: String, excludingId: String? = nil) -> String {
        let existingPaths = Set(items.compactMap { item -> String? in
            if let exclude = excludingId, item.id == exclude { return nil }
            return item.relativeFilePath.lowercased()
        })

        let ext = (fileName as NSString).pathExtension
        let base = (fileName as NSString).deletingPathExtension

        var candidateName = fileName
        var counter = 2
        while true {
            let rel = folderSlug.isEmpty ? candidateName : "\(folderSlug)/\(candidateName)"
            let fullURL = OfflineStorageRoot.downloadsDirectoryURL.appendingPathComponent(rel)
            if !existingPaths.contains(rel.lowercased()) && !fileManager.fileExists(atPath: fullURL.path) {
                return rel
            }
            candidateName = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            counter += 1
        }
    }

    private func reconcileDiskFilesOnLaunch() {
        var mutated = false
        for idx in items.indices {
            switch items[idx].status {
            case .downloading, .queued:
                // App was terminated while transferring; preserve .part bytes and let user resume cleanly.
                let partialBytes = Self.fileSize(at: items[idx].partFileURL, fileManager: fileManager)
                items[idx].downloadedBytes = partialBytes
                items[idx].status = .paused
                mutated = true
            case .completed:
                if !fileManager.fileExists(atPath: items[idx].localFileURL.path) {
                    items[idx].status = .failed("File lokal hilang dari perangkat.")
                    mutated = true
                }
            case .paused, .failed:
                let partialBytes = Self.fileSize(at: items[idx].partFileURL, fileManager: fileManager)
                if partialBytes != items[idx].downloadedBytes {
                    items[idx].downloadedBytes = partialBytes
                    mutated = true
                }
            }
        }
        if mutated {
            persistIndexAsync()
        }

        // Sweep orphaned .part_* / .rename_* temp artifacts left by crashes, jetsam, or interrupted deletes.
        if !indexHadCorruptLoad {
            let referencedPaths = Set(items.flatMap { item -> [String] in
                [item.partFileURL.standardizedFileURL.path, item.localFileURL.standardizedFileURL.path]
                    + item.localSubtitleURLs.map { $0.standardizedFileURL.path }
            })
            let referencedFolderSlugsLower = Set(
                items.compactMap { $0.folderSlug.isEmpty ? nil : $0.folderSlug.lowercased() }
            )
            let rootURL = OfflineStorageRoot.downloadsDirectoryURL
            ioQueue.async { [fileManager] in
                Self.sweepOrphanTempArtifacts(
                    in: rootURL,
                    referencedPaths: referencedPaths,
                    referencedFolderSlugsLower: referencedFolderSlugsLower,
                    fileManager: fileManager
                )
            }
        }
    }

    nonisolated private static func sweepOrphanTempArtifacts(
        in rootURL: URL,
        referencedPaths: Set<String>,
        referencedFolderSlugsLower: Set<String>,
        fileManager: FileManager
    ) {
        guard let topEntries = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            return
        }

        var removedCount = 0
        for entry in topEntries {
            let name = entry.lastPathComponent
            let stdPath = entry.standardizedFileURL.path
            if name.hasPrefix(".part_") || name.hasPrefix(".rename_") {
                if !referencedPaths.contains(stdPath) {
                    if (try? fileManager.removeItem(at: entry)) != nil {
                        removedCount += 1
                    }
                }
                continue
            }

            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard isDir else { continue }

            if let subEntries = try? fileManager.contentsOfDirectory(
                at: entry,
                includingPropertiesForKeys: nil,
                options: []
            ) {
                for sub in subEntries {
                    let subName = sub.lastPathComponent
                    if subName.hasPrefix(".part_") || subName.hasPrefix(".rename_") {
                        if !referencedPaths.contains(sub.standardizedFileURL.path) {
                            if (try? fileManager.removeItem(at: sub)) != nil {
                                removedCount += 1
                            }
                        }
                    }
                }
            }

            if !referencedFolderSlugsLower.contains(name.lowercased()),
               let remaining = try? fileManager.contentsOfDirectory(atPath: entry.path),
               remaining.isEmpty {
                try? fileManager.removeItem(at: entry)
            }
        }

        if removedCount > 0 {
            DiagnosticLogger.shared.log(
                .info,
                category: "Downloads",
                "Swept \(removedCount) orphaned temp artifact(s) on launch"
            )
        }
    }

    // MARK: - Persistence (JSONPersistenceGuard + LossyDecodable)

    private func loadIndexFromDisk() -> [OfflineDownloadItem] {
        guard fileManager.fileExists(atPath: indexURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: indexURL)
            let wrapped = try decoder.decode([LossyDecodable<OfflineDownloadItem>].self, from: data)
            var valid: [OfflineDownloadItem] = []
            var skipped = 0
            for entry in wrapped {
                if let item = entry.value {
                    valid.append(item)
                } else {
                    skipped += 1
                }
            }
            if skipped > 0 {
                JSONPersistenceGuard.backupCorruptFile(
                    at: indexURL,
                    category: "Downloads",
                    reason: "Skipped \(skipped) corrupt offline download entry(ies); preserved \(valid.count) valid"
                )
                if valid.isEmpty {
                    indexHadCorruptLoad = true
                }
            }
            return valid
        } catch {
            indexHadCorruptLoad = true
            JSONPersistenceGuard.backupCorruptFile(
                at: indexURL,
                category: "Downloads",
                reason: error.localizedDescription
            )
            return []
        }
    }

    private func persistIndexAsync() {
        if indexHadCorruptLoad && items.isEmpty {
            return
        }
        indexHadCorruptLoad = false
        let snapshot = items
        persistenceQueue.async { [encoder, indexURL] in
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: indexURL, options: .atomic)
            }
        }
    }

    private func persistIndexSync() {
        if indexHadCorruptLoad && items.isEmpty {
            return
        }
        indexHadCorruptLoad = false
        let snapshot = items
        persistenceQueue.sync { [encoder, indexURL] in
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: indexURL, options: .atomic)
            }
        }
    }

    private static func fileSize(at url: URL, fileManager: FileManager) -> Int64 {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else {
            return 0
        }
        return num.int64Value
    }

    private static func sortRank(for status: OfflineDownloadStatus) -> Int {
        switch status {
        case .downloading: return 0
        case .queued: return 1
        case .paused: return 2
        case .failed: return 3
        case .completed: return 4
        }
    }

    // MARK: - Streaming Disk-Backed HTTP Transfer (Zero RAM Bloat)

    private enum TransferOutcome {
        case completed(Int64)
        case unauthorized
        case abusiveFileConfirmationRequired
        case rangeNotSatisfiable
        case retryableError(String)
        case fatalError(String)
        case cancelled
    }

    private final class ActiveHTTPTransfer: NSObject, URLSessionDataDelegate {
        private static let filesEndpoint = "https://www.googleapis.com/drive/v3/files"
        private static let maxErrorBodyBytes = 16 * 1024
        private static let progressThrottleInterval: CFTimeInterval = 0.22

        private let fileId: String
        private let accessToken: String
        private let resumeOffset: Int64
        private let acknowledgeAbuse: Bool
        private let partURL: URL
        private let ioQueue: DispatchQueue
        private let onProgress: (Int64, Int64?) -> Void

        private var session: URLSession?
        private var dataTask: URLSessionDataTask?
        private var fileHandle: FileHandle?
        private var continuation: CheckedContinuation<TransferOutcome, Never>?
        private var hasFinished = false
        private var isCancelledByCaller = false

        private var responseStatusCode: Int = 0
        private var bytesWritten: Int64 = 0
        private var expectedTotalBytes: Int64?
        private var errorBodyBuffer = Data()
        private var writeError: String?
        private var lastProgressSentAt: CFTimeInterval = 0

        init(
            fileId: String,
            accessToken: String,
            resumeOffset: Int64,
            acknowledgeAbuse: Bool,
            partURL: URL,
            ioQueue: DispatchQueue,
            onProgress: @escaping (Int64, Int64?) -> Void
        ) {
            self.fileId = fileId
            self.accessToken = accessToken
            self.resumeOffset = max(0, resumeOffset)
            self.acknowledgeAbuse = acknowledgeAbuse
            self.partURL = partURL
            self.ioQueue = ioQueue
            self.onProgress = onProgress
            self.bytesWritten = max(0, resumeOffset)
        }

        func execute() async -> TransferOutcome {
            return await withCheckedContinuation { cont in
                ioQueue.async { [weak self] in
                    guard let self = self else {
                        cont.resume(returning: .cancelled)
                        return
                    }
                    if self.isCancelledByCaller || self.hasFinished {
                        self.hasFinished = true
                        cont.resume(returning: .cancelled)
                        return
                    }
                    self.continuation = cont
                    self.startRequestOnIOQueue()
                }
            }
        }

        func cancel() {
            ioQueue.async { [weak self] in
                guard let self = self else { return }
                self.isCancelledByCaller = true
                self.dataTask?.cancel()
                self.closeFileHandleOnIOQueue()
                self.finishOnce(with: .cancelled)
            }
        }

        private func startRequestOnIOQueue() {
            var components = URLComponents(string: "\(Self.filesEndpoint)/\(fileId)")
            var queryItems = [
                URLQueryItem(name: "alt", value: "media"),
                URLQueryItem(name: "supportsAllDrives", value: "true")
            ]
            if acknowledgeAbuse {
                queryItems.append(URLQueryItem(name: "acknowledgeAbuse", value: "true"))
            }
            components?.queryItems = queryItems

            guard let url = components?.url else {
                finishOnce(with: .fatalError("URL Google Drive tidak valid."))
                return
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            if resumeOffset > 0 {
                request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
            }

            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 6 * 60 * 60
            config.waitsForConnectivity = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil

            let opQueue = OperationQueue()
            opQueue.maxConcurrentOperationCount = 1
            opQueue.underlyingQueue = ioQueue

            let newSession = URLSession(configuration: config, delegate: self, delegateQueue: opQueue)
            self.session = newSession
            let task = newSession.dataTask(with: request)
            self.dataTask = task
            task.resume()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            var mutableReq = request
            if let originalRange = task.originalRequest?.value(forHTTPHeaderField: "Range") {
                mutableReq.setValue(originalRange, forHTTPHeaderField: "Range")
            }

            let targetHost = request.url?.host?.lowercased() ?? ""
            let isGoogleAPIs = (targetHost == "googleapis.com" || targetHost.hasSuffix(".googleapis.com"))
            if isGoogleAPIs {
                if let originalAuth = task.originalRequest?.value(forHTTPHeaderField: "Authorization") {
                    mutableReq.setValue(originalAuth, forHTTPHeaderField: "Authorization")
                }
            } else {
                mutableReq.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            completionHandler(mutableReq)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard !hasFinished, !isCancelledByCaller else {
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finishOnce(with: .retryableError("Respons HTTP tidak valid."))
                return
            }

            responseStatusCode = http.statusCode

            if http.statusCode == 206 {
                if let parsed = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")) {
                    if resumeOffset > 0 && parsed.start != resumeOffset {
                        completionHandler(.cancel)
                        finishOnce(with: .rangeNotSatisfiable)
                        return
                    }
                    if let total = parsed.total, total > 0 {
                        expectedTotalBytes = total
                    } else if http.expectedContentLength > 0 {
                        expectedTotalBytes = resumeOffset + http.expectedContentLength
                    }
                } else if resumeOffset > 0 {
                    completionHandler(.cancel)
                    finishOnce(with: .rangeNotSatisfiable)
                    return
                } else if http.expectedContentLength > 0 {
                    expectedTotalBytes = resumeOffset + http.expectedContentLength
                }
                if openFileHandleForAppendOnIOQueue(truncate: false) {
                    completionHandler(.allow)
                } else {
                    completionHandler(.cancel)
                    finishOnce(with: .fatalError("Gagal membuka berkas lokal untuk menulis unduhan."))
                }
                return
            }

            if http.statusCode == 200 {
                bytesWritten = 0
                if http.expectedContentLength > 0 {
                    expectedTotalBytes = http.expectedContentLength
                }
                if openFileHandleForAppendOnIOQueue(truncate: true) {
                    completionHandler(.allow)
                } else {
                    completionHandler(.cancel)
                    finishOnce(with: .fatalError("Gagal membuat berkas lokal untuk unduhan."))
                }
                return
            }

            if http.statusCode == 401 {
                completionHandler(.cancel)
                finishOnce(with: .unauthorized)
                return
            }

            if http.statusCode == 416 {
                completionHandler(.cancel)
                finishOnce(with: .rangeNotSatisfiable)
                return
            }

            // Allow small JSON error response body (e.g. 403 cannotDownloadAbusiveFile) to be inspected in didCompleteWithError
            errorBodyBuffer.removeAll(keepingCapacity: false)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !hasFinished, !isCancelledByCaller else { return }

            if responseStatusCode == 200 || responseStatusCode == 206 {
                guard writeError == nil, let handle = fileHandle else { return }
                do {
                    try handle.write(contentsOf: data)
                    bytesWritten += Int64(data.count)
                    let now = CACurrentMediaTime()
                    if now - lastProgressSentAt >= Self.progressThrottleInterval {
                        lastProgressSentAt = now
                        onProgress(bytesWritten, expectedTotalBytes)
                    }
                } catch {
                    writeError = "Penyimpanan penuh atau gagal menulis: \(error.localizedDescription)"
                    closeFileHandleOnIOQueue()
                    dataTask.cancel()
                }
            } else if errorBodyBuffer.count < Self.maxErrorBodyBytes {
                let remaining = Self.maxErrorBodyBytes - errorBodyBuffer.count
                errorBodyBuffer.append(data.prefix(remaining))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            closeFileHandleOnIOQueue()

            if isCancelledByCaller {
                finishOnce(with: .cancelled)
                return
            }

            if let writeError = writeError {
                finishOnce(with: .fatalError(writeError))
                return
            }

            if let err = error as NSError? {
                if err.domain == NSURLErrorDomain && err.code == NSURLErrorCancelled {
                    finishOnce(with: .cancelled)
                    return
                }
                finishOnce(with: .retryableError("Jaringan terputus: \(err.localizedDescription)"))
                return
            }

            if responseStatusCode == 200 || responseStatusCode == 206 {
                if let expected = expectedTotalBytes, expected > 0, bytesWritten < expected {
                    finishOnce(with: .retryableError("Unduhan terputus sebelum selesai."))
                    return
                }
                finishOnce(with: .completed(bytesWritten))
                return
            }

            if responseStatusCode == 403 {
                let reason = Self.parseDriveErrorReason(from: errorBodyBuffer)
                if reason == "cannotDownloadAbusiveFile" {
                    finishOnce(with: .abusiveFileConfirmationRequired)
                    return
                }
                if reason == "rateLimitExceeded" || reason == "userRateLimitExceeded" {
                    finishOnce(with: .retryableError("Batas akses Google Drive sementara tercapai."))
                    return
                }
                finishOnce(with: .fatalError("Akses ditolak Google Drive (\(reason ?? "HTTP 403"))."))
                return
            }

            if responseStatusCode == 404 {
                finishOnce(with: .fatalError("File tidak ditemukan di Google Drive (404)."))
                return
            }

            if responseStatusCode == 429 || (500...599).contains(responseStatusCode) {
                finishOnce(with: .retryableError("Server Google Drive sibuk (HTTP \(responseStatusCode))."))
                return
            }

            finishOnce(with: .fatalError("Unduhan gagal (HTTP \(responseStatusCode))."))
        }

        private func openFileHandleForAppendOnIOQueue(truncate: Bool) -> Bool {
            let fm = FileManager.default
            let dir = partURL.deletingLastPathComponent()
            OfflineStorageRoot.ensureDirectoryExcludedFromBackup(dir)

            if truncate || !fm.fileExists(atPath: partURL.path) {
                fm.createFile(atPath: partURL.path, contents: nil, attributes: nil)
                OfflineStorageRoot.markFileExcludedFromBackup(partURL)
            }

            do {
                let handle = try FileHandle(forWritingTo: partURL)
                if truncate {
                    try handle.truncate(atOffset: 0)
                    bytesWritten = 0
                } else {
                    let endPos = try handle.seekToEnd()
                    bytesWritten = Int64(endPos)
                }
                self.fileHandle = handle
                return true
            } catch {
                return false
            }
        }

        private func closeFileHandleOnIOQueue() {
            if let handle = fileHandle {
                try? handle.close()
                fileHandle = nil
            }
        }

        private func finishOnce(with outcome: TransferOutcome) {
            guard !hasFinished else { return }
            hasFinished = true
            closeFileHandleOnIOQueue()
            if isCancelledByCaller {
                session?.invalidateAndCancel()
            } else {
                session?.finishTasksAndInvalidate()
            }
            session = nil
            dataTask = nil
            let cont = continuation
            continuation = nil
            cont?.resume(returning: outcome)
        }

        private static func parseContentRange(_ header: String?) -> (start: Int64, end: Int64, total: Int64?)? {
            guard let header = header else { return nil }
            let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
            let rangeSpec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
            let slashParts = rangeSpec.split(separator: "/", maxSplits: 1)
            guard slashParts.count == 2 else { return nil }
            let dashParts = slashParts[0].split(separator: "-", maxSplits: 1)
            guard dashParts.count == 2,
                  let start = Int64(dashParts[0].trimmingCharacters(in: .whitespaces)),
                  let end = Int64(dashParts[1].trimmingCharacters(in: .whitespaces)),
                  start >= 0, end >= start else {
                return nil
            }
            let totalToken = slashParts[1].trimmingCharacters(in: .whitespaces)
            let total: Int64? = (totalToken == "*") ? nil : Int64(totalToken)
            return (start: start, end: end, total: total)
        }

        private static func parseDriveErrorReason(from data: Data) -> String? {
            guard !data.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let errObj = json["error"] as? [String: Any] else {
                return nil
            }
            if let errors = errObj["errors"] as? [[String: Any]],
               let first = errors.first,
               let reason = first["reason"] as? String {
                return reason
            }
            return errObj["message"] as? String
        }
    }
}
