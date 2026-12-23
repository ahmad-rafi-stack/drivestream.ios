import Foundation
import UIKit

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

    @Published private(set) var items: [OfflineDownloadItem] = []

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
    private var activeTransferTask: Task<Void, Never>?
    private var activeTransferItemId: String?
    private var activeTransferSessionBridge: ActiveHTTPTransfer?
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var lastProgressUIUpdateAt: CFTimeInterval = 0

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

    func availableDeviceSpaceBytes() -> Int64? {
        let url = OfflineStorageRoot.downloadsDirectoryURL
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage,
           capacity > 0 {
            return capacity
        }
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity,
           capacity > 0 {
            return Int64(capacity)
        }
        return nil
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
            // Item existed as paused/failed or missing file -> resume/retry cleanly
            resumeDownload(id: existing.id)
            return .resumed
        }

        let expectedBytes = max(0, item.size ?? 0)
        if expectedBytes > 0, let freeBytes = availableDeviceSpaceBytes() {
            let needed = expectedBytes + Self.freeSpaceSafetyMarginBytes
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
    func renameFolder(fromSlug oldSlug: String, toNewDisplayName rawNewName: String) -> Result<String, RenameError> {
        guard !oldSlug.isEmpty else {
            return .failure(.notFound)
        }
        let sanitized = OfflineStorageRoot.sanitizeFolderSlug(rawNewName)
        guard !sanitized.slug.isEmpty else {
            return .failure(.invalidName("Nama folder tidak valid atau kosong."))
        }

        let matchingIndices = items.indices.filter { items[$0].folderSlug == oldSlug }
        guard !matchingIndices.isEmpty else {
            return .failure(.notFound)
        }

        let hasActiveInOld = matchingIndices.contains { items[$0].status.isDownloading }
        let hasActiveInTarget = items.contains { $0.folderSlug == sanitized.slug && $0.status.isDownloading }
        if hasActiveInOld || hasActiveInTarget {
            return .failure(.downloadInProgress("Jeda unduhan aktif di folder ini terlebih dahulu sebelum mengubah nama."))
        }

        let newSlug = sanitized.slug
        let newDisplay = sanitized.displayName

        // Display-name-only update (slug unchanged)
        if newSlug == oldSlug {
            for idx in matchingIndices {
                items[idx].folderDisplayName = newDisplay
            }
            persistIndexAsync()
            return .success(newDisplay)
        }

        // Case-insensitive same folder on APFS (e.g. "naruto" -> "Naruto")
        let isCaseOnlyFolderRename = (newSlug.lowercased() == oldSlug.lowercased())
        let rootURL = OfflineStorageRoot.downloadsDirectoryURL
        let oldDirURL = rootURL.appendingPathComponent(oldSlug, isDirectory: true)
        let newDirURL = rootURL.appendingPathComponent(newSlug, isDirectory: true)

        if isCaseOnlyFolderRename {
            let moveError: String? = ioQueue.sync { [fileManager] in
                guard fileManager.fileExists(atPath: oldDirURL.path) else { return nil }
                let tempDirURL = rootURL.appendingPathComponent(".rename_\(UUID().uuidString)", isDirectory: true)
                do {
                    try fileManager.moveItem(at: oldDirURL, to: tempDirURL)
                    try fileManager.moveItem(at: tempDirURL, to: newDirURL)
                    OfflineStorageRoot.ensureDirectoryExcludedFromBackup(newDirURL)
                    return nil
                } catch {
                    return "Gagal mengubah nama folder: \(error.localizedDescription)"
                }
            }
            if let err = moveError {
                return .failure(.fileSystemError(err))
            }

            for idx in matchingIndices {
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
            DiagnosticLogger.shared.log(.info, category: "Downloads", "Renamed folder '\(oldSlug)' -> '\(newDisplay)'")
            return .success(newDisplay)
        }

        // Different slug (move/merge files cleanly into newDirURL)
        var reservedLowerPaths = Set(
            items
                .filter { $0.folderSlug != oldSlug }
                .map { $0.relativeFilePath.lowercased() }
        )

        struct PlannedMove {
            let itemIndex: Int
            let oldVideoURL: URL
            let newVideoURL: URL
            let newRelVideoPath: String
            let oldPartURL: URL
            let newPartURL: URL
            let newRelPartPath: String
            let subMoves: [(oldURL: URL, newURL: URL, newRelPath: String)]
        }

        var plans: [PlannedMove] = []
        for idx in matchingIndices {
            let item = items[idx]
            let videoBaseName = (item.relativeFilePath as NSString).lastPathComponent
            let uniqueVideoRel = Self.nextUniqueRelativePath(
                folderSlug: newSlug,
                fileName: videoBaseName,
                reservedLowerPaths: &reservedLowerPaths,
                fileManager: fileManager
            )
            let partBaseName = (item.relativePartPath as NSString).lastPathComponent
            let newRelPart = "\(newSlug)/\(partBaseName)"

            var subMoves: [(oldURL: URL, newURL: URL, newRelPath: String)] = []
            for oldSubRel in item.sidecarSubtitleRelativePaths {
                let subBaseName = (oldSubRel as NSString).lastPathComponent
                let newSubRel = Self.nextUniqueRelativePath(
                    folderSlug: newSlug,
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
                itemIndex: idx,
                oldVideoURL: item.localFileURL,
                newVideoURL: rootURL.appendingPathComponent(uniqueVideoRel),
                newRelVideoPath: uniqueVideoRel,
                oldPartURL: item.partFileURL,
                newPartURL: rootURL.appendingPathComponent(newRelPart),
                newRelPartPath: newRelPart,
                subMoves: subMoves
            ))
        }

        let moveError: String? = ioQueue.sync { [fileManager] in
            OfflineStorageRoot.ensureDirectoryExcludedFromBackup(newDirURL)
            do {
                for plan in plans {
                    if fileManager.fileExists(atPath: plan.oldVideoURL.path) {
                        try fileManager.moveItem(at: plan.oldVideoURL, to: plan.newVideoURL)
                        OfflineStorageRoot.markFileExcludedFromBackup(plan.newVideoURL)
                    }
                    if fileManager.fileExists(atPath: plan.oldPartURL.path) {
                        if fileManager.fileExists(atPath: plan.newPartURL.path) {
                            try? fileManager.removeItem(at: plan.newPartURL)
                        }
                        try fileManager.moveItem(at: plan.oldPartURL, to: plan.newPartURL)
                        OfflineStorageRoot.markFileExcludedFromBackup(plan.newPartURL)
                    }
                    for sub in plan.subMoves where fileManager.fileExists(atPath: sub.oldURL.path) {
                        try fileManager.moveItem(at: sub.oldURL, to: sub.newURL)
                        OfflineStorageRoot.markFileExcludedFromBackup(sub.newURL)
                    }
                }
                if let remaining = try? fileManager.contentsOfDirectory(atPath: oldDirURL.path), remaining.isEmpty {
                    try? fileManager.removeItem(at: oldDirURL)
                }
                return nil
            } catch {
                return "Gagal memindahkan berkas folder: \(error.localizedDescription)"
            }
        }
        if let err = moveError {
            return .failure(.fileSystemError(err))
        }

        for plan in plans {
            let idx = plan.itemIndex
            items[idx].folderDisplayName = newDisplay
            items[idx].folderSlug = newSlug
            items[idx].relativeFilePath = plan.newRelVideoPath
            items[idx].relativePartPath = plan.newRelPartPath
            items[idx].sidecarSubtitleRelativePaths = plan.subMoves.map { $0.newRelPath }
        }
        // Keep display name consistent if merged into an existing folder with same slug
        for idx in items.indices where items[idx].folderSlug == newSlug {
            items[idx].folderDisplayName = newDisplay
        }
        persistIndexAsync()
        DiagnosticLogger.shared.log(.info, category: "Downloads", "Renamed folder '\(oldSlug)' -> '\(newDisplay)' (\(plans.count) item(s))")
        return .success(newDisplay)
    }

    @discardableResult
    func renameItem(id: String, toNewName rawNewName: String) -> Result<String, RenameError> {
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
        if !originalExt.isEmpty && !trimmed.lowercased().hasSuffix(".\(originalExt)") {
            withPreservedExt = "\(trimmed).\(originalExt)"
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
        let moveError: String? = ioQueue.sync { [fileManager] in
            guard fileManager.fileExists(atPath: oldURL.path) else { return nil }
            do {
                if isCaseOnlyFileRename {
                    let tempURL = oldURL.deletingLastPathComponent().appendingPathComponent(".rename_\(UUID().uuidString)")
                    try fileManager.moveItem(at: oldURL, to: tempURL)
                    try fileManager.moveItem(at: tempURL, to: newURL)
                } else {
                    try fileManager.moveItem(at: oldURL, to: newURL)
                }
                OfflineStorageRoot.markFileExcludedFromBackup(newURL)
                return nil
            } catch {
                return "Gagal mengubah nama file: \(error.localizedDescription)"
            }
        }
        if let err = moveError {
            return .failure(.fileSystemError(err))
        }

        let finalFileName = (newRelPath as NSString).lastPathComponent
        items[idx].fileName = finalFileName
        items[idx].relativeFilePath = newRelPath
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
              items[idx].status == .queued else {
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
        // FIFO order: oldest queued item first (excluding items still resolving parent folder name)
        guard let nextItem = items
            .filter({ $0.status == .queued && !pendingFolderResolutionIds.contains($0.id) })
            .sorted(by: { $0.createdAt < $1.createdAt })
            .first else {
            endBackgroundTaskIfNeeded()
            return
        }

        guard let idx = items.firstIndex(where: { $0.id == nextItem.id }) else { return }
        items[idx].status = .downloading
        activeTransferItemId = nextItem.id
        persistIndexAsync()
        beginBackgroundTaskIfNeeded()

        let targetId = nextItem.id
        activeTransferTask = Task { [weak self] in
            await self?.runDownloadFlow(for: targetId)
        }
    }

    private func cancelActiveTransfer(keepPartFile: Bool) {
        let partURL: URL? = activeTransferItemId.flatMap { id in
            items.first(where: { $0.id == id })?.partFileURL
        }
        activeTransferSessionBridge?.cancel()
        activeTransferSessionBridge = nil
        activeTransferTask?.cancel()
        activeTransferTask = nil
        activeTransferItemId = nil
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
                if !finalized {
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
                    if !finalized {
                        failDownload(id: downloadId, message: "Gagal menyimpan file ke penyimpanan lokal.")
                    }
                    return
                }
                // Truncate mismatched .part and restart cleanly from byte 0
                try? fileManager.removeItem(at: partURL)
                updateItem(id: downloadId) { $0.downloadedBytes = 0 }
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
        let now = CACurrentMediaTime()
        guard now - lastProgressUIUpdateAt >= 0.22 else { return }
        lastProgressUIUpdateAt = now

        guard let idx = items.firstIndex(where: { $0.id == downloadId }),
              items[idx].status == .downloading else { return }
        items[idx].downloadedBytes = bytesWritten
        if let total = totalExpected, total > 0, items[idx].expectedBytes != total {
            items[idx].expectedBytes = total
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
                guard !Task.isCancelled else { break }
                let safeSubName = OfflineStorageRoot.sanitizeFileName(sub.fileName, fallbackExt: "srt")
                let subDestURL = folderDir.appendingPathComponent(safeSubName)
                do {
                    try await DriveAPIClient.shared.downloadFileToTempURL(
                        accountId: snapshot.sourceAccountId,
                        fileId: sub.fileId,
                        destinationURL: subDestURL
                    )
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

        let actualSize = max(finalBytes, Self.fileSize(at: finalURL, fileManager: fileManager))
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
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let activeId = self.activeTransferItemId {
                    DiagnosticLogger.shared.log(
                        .info,
                        category: "Downloads",
                        "Background time expiring -> pausing active download safely to preserve .part file"
                    )
                    self.pauseDownload(id: activeId)
                }
                self.endBackgroundTaskIfNeeded()
            }
        }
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
                    self.continuation = cont
                    if self.isCancelledByCaller {
                        self.finishOnce(with: .cancelled)
                        return
                    }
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
                let parsedTotal = Self.parseTotalFromContentRange(http.value(forHTTPHeaderField: "Content-Range"))
                if let total = parsedTotal {
                    expectedTotalBytes = total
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
                guard let handle = fileHandle else { return }
                do {
                    try handle.write(contentsOf: data)
                    bytesWritten += Int64(data.count)
                    onProgress(bytesWritten, expectedTotalBytes)
                } catch {
                    writeError = "Penyimpanan penuh atau gagal menulis: \(error.localizedDescription)"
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

        private static func parseTotalFromContentRange(_ header: String?) -> Int64? {
            guard let header = header, let slash = header.lastIndex(of: "/") else { return nil }
            let totalStr = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            return Int64(totalStr)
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
