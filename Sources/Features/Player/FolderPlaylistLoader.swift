import Foundation

/// Loads the complete folder listing (all pages) for Prev/Next episode navigation & external subtitle discovery (PRD §8 & §10).
@MainActor
final class FolderPlaylistLoader {
    let accountId: String
    let folderId: String
    let sortOption: DriveSortOption

    private(set) var allItems: [DriveItem]
    private(set) var videoItems: [DriveItem] = []
    private(set) var subtitleItems: [DriveItem] = []

    private var nextPageToken: String?
    private var fetchRemainingTask: Task<Void, Never>?
    var onPlaylistUpdated: (() -> Void)?

    init(
        accountId: String,
        folderId: String,
        sortOption: DriveSortOption,
        initialItems: [DriveItem],
        initialNextPageToken: String?
    ) {
        self.accountId = accountId
        self.folderId = folderId
        self.sortOption = sortOption
        self.allItems = initialItems
        self.nextPageToken = initialNextPageToken
        rebuildFilteredLists()
    }

    deinit {
        fetchRemainingTask?.cancel()
    }

    func cancel() {
        fetchRemainingTask?.cancel()
        fetchRemainingTask = nil
    }

    /// Loads folder pages in background (either initial page when launched from Home, or remaining pages from Browser).
    func loadRemainingPagesIfNeeded() {
        guard fetchRemainingTask == nil else { return }
        let needsInitialFetch = allItems.isEmpty && !folderId.isEmpty
        guard needsInitialFetch || nextPageToken != nil else { return }

        let accId = accountId
        let fldId = folderId
        let sort = sortOption
        var currentToken = nextPageToken
        var isFirst = needsInitialFetch

        fetchRemainingTask = Task { [weak self] in
            var seenTokens: Set<String> = []
            var pagesFetched = 0
            let maxPages = 50

            while (isFirst || (currentToken != nil && !currentToken!.isEmpty)),
                  !Task.isCancelled,
                  pagesFetched < maxPages {
                if !isFirst, let tok = currentToken {
                    if seenTokens.contains(tok) {
                        DiagnosticLogger.shared.log(.warning, category: "Playlist", "Repeated nextPageToken detected -> stopping pagination")
                        break
                    }
                    seenTokens.insert(tok)
                }

                do {
                    let page = try await DriveAPIClient.shared.listFolder(
                        accountId: accId,
                        folderId: fldId,
                        sort: sort,
                        pageSize: 500,
                        pageToken: isFirst ? nil : currentToken
                    )
                    isFirst = false
                    pagesFetched += 1
                    guard !Task.isCancelled, let self = self else { return }
                    var existingIds = Set(self.allItems.map { $0.id })
                    for item in page.items where !existingIds.contains(item.id) {
                        existingIds.insert(item.id)
                        self.allItems.append(item)
                    }
                    if let nextTok = page.nextPageToken, seenTokens.contains(nextTok) {
                        DiagnosticLogger.shared.log(.warning, category: "Playlist", "Repeated nextPageToken returned -> ending pagination")
                        currentToken = nil
                    } else {
                        currentToken = page.nextPageToken
                    }
                    self.nextPageToken = currentToken
                    self.rebuildFilteredLists()
                    self.onPlaylistUpdated?()
                } catch {
                    DiagnosticLogger.shared.log(
                        .warning,
                        category: "Playlist",
                        "Failed fetching folder pages: \(error.localizedDescription)"
                    )
                    break
                }
            }
            self?.fetchRemainingTask = nil
        }
    }

    func indexOfVideo(_ video: DriveItem) -> Int? {
        return videoItems.firstIndex(where: { $0.effectiveId == video.effectiveId })
    }

    func previousVideo(before current: DriveItem) -> DriveItem? {
        guard let idx = indexOfVideo(current), idx > 0 else { return nil }
        return videoItems[idx - 1]
    }

    func nextVideo(after current: DriveItem) -> DriveItem? {
        guard let idx = indexOfVideo(current), idx + 1 < videoItems.count else { return nil }
        return videoItems[idx + 1]
    }

    func matchingExternalSubtitles(for video: DriveItem) -> [DriveItem] {
        return ExternalSubtitleManager.shared.matchingSubtitles(for: video, in: subtitleItems)
    }

    private func rebuildFilteredLists() {
        var vids = allItems.filter { $0.isVideo }
        if sortOption == .sizeDesc {
            vids.sort { a, b in
                let sa = a.size ?? -1
                let sb = b.size ?? -1
                if sa != sb { return sa > sb }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        videoItems = vids
        subtitleItems = allItems.filter { $0.isSubtitle }
    }
}
