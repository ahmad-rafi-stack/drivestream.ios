import Combine
import Foundation
import UIKit

struct FolderCrumb: Identifiable, Equatable {
    let id: String
    let name: String
}

enum BrowserDisplayMode: String, CaseIterable {
    case list
    case grid
}

enum SearchScopeMode: String, CaseIterable, Identifiable {
    case currentFolder = "Folder Ini"
    case entireDrive = "Semua Drive"

    var id: String { rawValue }
}

@MainActor
final class DriveBrowserViewModel: ObservableObject {
    @Published private(set) var folderStack: [FolderCrumb] = [FolderCrumb(id: "root", name: "My Drive")]
    @Published private(set) var items: [DriveItem] = []
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isLoadingMore: Bool = false
    @Published private(set) var hasMorePages: Bool = false
    @Published var errorMessage: String?
    @Published var statusBannerMessage: String?

    @Published var sortOption: DriveSortOption = .nameNatural
    @Published var displayMode: BrowserDisplayMode = .list
    @Published var searchText: String = ""
    @Published var searchScope: SearchScopeMode = .currentFolder
    @Published private(set) var activeSearchQuery: String?

    private var nextPageToken: String?
    private var seenPageTokens: Set<String> = []
    private var loadTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var lastLoadedAccountId: String?

    // Unfiltered folder items (includes subtitles so FolderPlaylistLoader can auto-detect external subs!)
    private var rawLoadedItems: [DriveItem] = []

    // In-memory folder cache for instant back/breadcrumb navigation (cleared on pull-to-refresh or account switch)
    private var folderCache: [String: DriveListPage] = [:]
    // Snapshot of current folder items before entering search for instant 0ms restore when search is cleared
    private var preSearchSnapshot: DriveListPage?
    private var suppressSearchPipeline: Bool = false
    private var statusBannerHideWorkItem: DispatchWorkItem?

    var currentFolder: FolderCrumb {
        return folderStack.last ?? FolderCrumb(id: "root", name: "My Drive")
    }

    var isSearching: Bool {
        return activeSearchQuery != nil
    }

    init() {
        AccountStore.shared.$activeAccountId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newAccountId in
                guard let self = self else { return }
                if self.lastLoadedAccountId != newAccountId {
                    self.handleAccountChanged(newAccountId)
                }
            }
            .store(in: &cancellables)

        // Lightweight real-time search with 380 ms debounce + automatic cancellation of previous request
        $searchText
            .dropFirst()
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .removeDuplicates()
            .debounce(for: .milliseconds(380), scheduler: DispatchQueue.main)
            .sink { [weak self] trimmedQuery in
                self?.handleDebouncedSearchText(trimmedQuery)
            }
            .store(in: &cancellables)

        // Re-filter visible items immediately whenever hidden folders change in Settings or Browser
        HiddenFoldersStore.shared.$hiddenFolders
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reapplyVisibleFilter()
            }
            .store(in: &cancellables)
    }

    func hideFolder(_ item: DriveItem) {
        guard item.isFolder, let accId = AccountStore.shared.activeAccount?.accountId else { return }
        HiddenFoldersStore.shared.hideFolder(accountId: accId, folderId: item.effectiveId, name: item.name)
    }

    func onAppear() {
        let currentAccId = AccountStore.shared.activeAccount?.accountId
        if lastLoadedAccountId != currentAccId || (items.isEmpty && !isLoading && currentAccId != nil) {
            handleAccountChanged(currentAccId)
        }
    }

    func switchAccount(_ account: DriveAccount) {
        AccountStore.shared.setActiveAccount(accountId: account.accountId)
    }

    func selectSort(_ option: DriveSortOption) {
        guard sortOption != option else { return }
        sortOption = option
        if !isSearching, let cached = cachedPageForCurrentFolder() {
            applyLoadedPage(cached)
            return
        }
        reloadCurrentView(clearExistingItems: false)
    }

    func toggleDisplayMode() {
        displayMode = (displayMode == .list) ? .grid : .list
    }

    // MARK: - Folder Navigation

    func openFolder(id: String, name: String) {
        clearSearchWithoutReload()
        folderStack.append(FolderCrumb(id: id, name: name))
        loadCurrentFolderWithCacheFallback()
    }

    func jumpToCrumb(_ crumb: FolderCrumb) {
        guard let idx = folderStack.firstIndex(of: crumb) else { return }
        if idx == folderStack.count - 1 && !isSearching {
            return
        }
        clearSearchWithoutReload()
        folderStack = Array(folderStack.prefix(idx + 1))
        loadCurrentFolderWithCacheFallback()
    }

    func navigateUp() {
        guard folderStack.count > 1 else { return }
        clearSearchWithoutReload()
        folderStack.removeLast()
        loadCurrentFolderWithCacheFallback()
    }

    // MARK: - Real-Time Search

    /// Invoked immediately on keyboard Return (bypasses remaining debounce wait).
    func submitSearchImmediately() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        handleDebouncedSearchText(trimmed)
    }

    func clearSearch() {
        suppressSearchPipeline = true
        searchText = ""
        suppressSearchPipeline = false
        exitSearchAndRestoreFolder()
    }

    func changeSearchScope(_ scope: SearchScopeMode) {
        guard searchScope != scope else { return }
        searchScope = scope
        if activeSearchQuery != nil {
            reloadCurrentView(clearExistingItems: false)
        }
    }

    // MARK: - Loading & Pagination

    func refresh() async {
        if !isSearching, let key = cacheKeyForCurrentFolder() {
            folderCache.removeValue(forKey: key)
        }
        await performInitialLoad(clearExistingItems: false)
    }

    func reloadCurrentView(clearExistingItems: Bool = false) {
        loadTask?.cancel()
        if clearExistingItems {
            rawLoadedItems = []
            items = []
            nextPageToken = nil
            hasMorePages = false
        }
        isLoading = true
        errorMessage = nil

        loadTask = Task {
            await performInitialLoad(clearExistingItems: false)
        }
    }

    func loadMoreIfNeeded(currentItem: DriveItem) {
        guard hasMorePages, !isLoadingMore, !isLoading else { return }
        guard let idx = items.firstIndex(where: { $0.id == currentItem.id }) else { return }
        let thresholdIndex = max(0, items.count - 12)
        guard idx >= thresholdIndex else { return }

        loadTask = Task {
            await performNextPageLoad()
        }
    }

    // MARK: - Item Tap Handling (Folder / Photo / Video)

    func handleItemTap(_ item: DriveItem) {
        guard let activeAccount = AccountStore.shared.activeAccount else {
            errorMessage = "Belum ada akun Google Drive aktif."
            return
        }

        if item.isFolder {
            openFolder(id: item.effectiveId, name: item.name)
            return
        }

        if item.isImage {
            let photoItems = items.filter { $0.isImage }
            let startIdx = photoItems.firstIndex(where: { $0.id == item.id }) ?? 0
            presentPhotoViewer(items: photoItems, startIndex: startIdx, accountId: activeAccount.accountId)
            return
        }

        if item.isVideo {
            if let localItem = OfflineDownloadManager.shared.completedItem(
                forAccountId: activeAccount.accountId,
                fileId: item.effectiveId
            ) {
                presentLocalVideoPlayer(localItem: localItem, toastMessage: "Memutar versi lokal")
            } else {
                presentVideoPlayer(item: item, account: activeAccount)
            }
            return
        }

        errorMessage = "Tipe file '\(item.name)' belum didukung untuk diputar di DriveStream."
    }

    func playVideoFromDrive(_ item: DriveItem) {
        guard item.isVideo, let activeAccount = AccountStore.shared.activeAccount else { return }
        presentVideoPlayer(item: item, account: activeAccount)
    }

    func downloadVideo(_ item: DriveItem) {
        guard item.isVideo, let activeAccount = AccountStore.shared.activeAccount else { return }

        let isGlobalSearch = isSearching && searchScope == .entireDrive
        let explicitFolderName: String?
        if isGlobalSearch {
            explicitFolderName = nil
        } else if currentFolder.id == "root" {
            explicitFolderName = ""
        } else {
            explicitFolderName = smartFolderDisplayName()
        }

        let matchingSubs: [DriveItem]
        if isGlobalSearch {
            matchingSubs = []
        } else {
            let folderSource = isSearching ? (preSearchSnapshot?.items ?? rawLoadedItems) : rawLoadedItems
            let subItems = folderSource.filter { $0.isSubtitle }
            matchingSubs = ExternalSubtitleManager.shared.matchingSubtitles(for: item, in: subItems)
        }

        let result = OfflineDownloadManager.shared.enqueueDownload(
            item: item,
            accountId: activeAccount.accountId,
            explicitFolderName: explicitFolderName,
            matchingSubtitles: matchingSubs
        )

        switch result {
        case .enqueued(let folderName):
            showStatusBanner("Mengunduh ke folder \(folderName)...")
        case .alreadyDownloaded:
            showStatusBanner("Video sudah tersimpan di tab Unduhan.")
        case .alreadyInProgress:
            showStatusBanner("Video ini sedang dalam antrean unduhan.")
        case .resumed:
            showStatusBanner("Melanjutkan unduhan...")
        case .insufficientStorage(let requiredBytes, let availableBytes):
            errorMessage = "Ruang penyimpanan iPhone tidak cukup. Butuh \(AppPreferences.formatByteCount(requiredBytes)), tersisa \(AppPreferences.formatByteCount(availableBytes))."
        }
    }

    private func showStatusBanner(_ message: String) {
        statusBannerHideWorkItem?.cancel()
        statusBannerMessage = message
        let work = DispatchWorkItem { [weak self] in
            self?.statusBannerMessage = nil
        }
        statusBannerHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    /// Resolves a smart 1-level folder name from `folderStack`.
    /// Combines `<Parent> - <Current>` when the immediate folder name is generic (e.g. `Darker than Black › Season 1` -> `Darker than Black - Season 1`).
    private func smartFolderDisplayName() -> String {
        let current = currentFolder.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard folderStack.count >= 3 else { return current }
        let parent = folderStack[folderStack.count - 2]
        guard parent.id != "root" else { return current }
        let parentName = parent.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parentName.isEmpty, Self.isGenericSubfolderName(current) else {
            return current
        }
        if current.localizedCaseInsensitiveContains(parentName) {
            return current
        }
        return "\(parentName) - \(current)"
    }

    private static func isGenericSubfolderName(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }

        let exactGenerics: Set<String> = [
            "ova", "oad", "ona", "special", "specials", "movie", "movies",
            "batch", "episode", "episodes", "bd", "bluray", "blu-ray",
            "tv", "1080p", "720p", "480p", "sub indo", "subtitle", "dub",
            "extras", "bonus", "ncop", "nced", "season", "part", "cour"
        ]
        if exactGenerics.contains(lower) {
            return true
        }

        let patterns = [
            #"^season\s*\d+[a-z]?$"#,
            #"^s\d{1,2}$"#,
            #"^part\s*\d+$"#,
            #"^cour\s*\d+$"#,
            #"^arc\s*\d+$"#,
            #"^disc\s*\d+$"#,
            #"^vol\.?\s*\d+$"#,
            #"^ova\s*\d*$"#,
            #"^bd\s*\d{3,4}p?$"#
        ]
        for pattern in patterns {
            if lower.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Private Search & Cache Helpers

    private func handleDebouncedSearchText(_ trimmedQuery: String) {
        guard !suppressSearchPipeline else { return }

        if trimmedQuery.isEmpty {
            if activeSearchQuery != nil {
                exitSearchAndRestoreFolder()
            }
            return
        }

        if activeSearchQuery == nil {
            preSearchSnapshot = DriveListPage(items: rawLoadedItems, nextPageToken: nextPageToken)
        }

        guard activeSearchQuery != trimmedQuery else { return }
        activeSearchQuery = trimmedQuery
        reloadCurrentView(clearExistingItems: false)
    }

    private func exitSearchAndRestoreFolder() {
        loadTask?.cancel()
        activeSearchQuery = nil
        isLoading = false
        isLoadingMore = false
        errorMessage = nil

        if let snapshot = preSearchSnapshot {
            preSearchSnapshot = nil
            applyLoadedPage(snapshot)
        } else if let cached = cachedPageForCurrentFolder() {
            applyLoadedPage(cached)
        } else {
            reloadCurrentView(clearExistingItems: true)
        }
    }

    private func loadCurrentFolderWithCacheFallback() {
        if let cached = cachedPageForCurrentFolder() {
            loadTask?.cancel()
            isLoading = false
            isLoadingMore = false
            errorMessage = nil
            applyLoadedPage(cached)
            return
        }
        reloadCurrentView(clearExistingItems: true)
    }

    private func cacheKeyForCurrentFolder() -> String? {
        guard let accId = AccountStore.shared.activeAccount?.accountId else { return nil }
        return "\(accId)::\(currentFolder.id)::\(sortOption.rawValue)"
    }

    private func cachedPageForCurrentFolder() -> DriveListPage? {
        guard let key = cacheKeyForCurrentFolder() else { return nil }
        return folderCache[key]
    }

    private func applyLoadedPage(_ page: DriveListPage) {
        rawLoadedItems = applyClientFallbackSortIfNeeded(page.items)
        items = filterVisibleMediaItems(rawLoadedItems)
        nextPageToken = page.nextPageToken
        hasMorePages = (page.nextPageToken != nil)
    }

    private func reapplyVisibleFilter() {
        items = filterVisibleMediaItems(rawLoadedItems)
    }

    /// Displays ONLY Folders (excluding hidden folders), Videos, and Photos in Browser UI.
    /// Subtitle files remain in `rawLoadedItems` for `FolderPlaylistLoader` auto-detection.
    private func filterVisibleMediaItems(_ list: [DriveItem]) -> [DriveItem] {
        let accId = AccountStore.shared.activeAccount?.accountId ?? ""
        return list.filter { item in
            if item.isFolder {
                return !HiddenFoldersStore.shared.isHidden(accountId: accId, folderId: item.effectiveId)
            }
            return item.isVideo || item.isImage
        }
    }

    // MARK: - Private Loading Implementation

    private func handleAccountChanged(_ newAccountId: String?) {
        lastLoadedAccountId = newAccountId
        loadTask?.cancel()
        folderCache.removeAll()
        preSearchSnapshot = nil
        folderStack = [FolderCrumb(id: "root", name: "My Drive")]
        clearSearchWithoutReload()
        items = []
        nextPageToken = nil
        seenPageTokens.removeAll()
        hasMorePages = false
        errorMessage = nil
        isLoading = false

        guard newAccountId != nil else { return }
        reloadCurrentView(clearExistingItems: true)
    }

    private func clearSearchWithoutReload() {
        suppressSearchPipeline = true
        searchText = ""
        activeSearchQuery = nil
        preSearchSnapshot = nil
        suppressSearchPipeline = false
    }

    private func performInitialLoad(clearExistingItems: Bool) async {
        guard let account = AccountStore.shared.activeAccount else {
            items = []
            hasMorePages = false
            nextPageToken = nil
            isLoading = false
            return
        }

        if account.needsReauth {
            errorMessage = "Akun \(account.email) perlu login ulang di tab Pengaturan."
            items = []
            hasMorePages = false
            isLoading = false
            return
        }

        if clearExistingItems {
            items = []
        }
        isLoading = true
        errorMessage = nil
        nextPageToken = nil
        seenPageTokens.removeAll()

        let cacheKeyAtStart = isSearching ? nil : cacheKeyForCurrentFolder()

        do {
            let page = try await fetchPage(accountId: account.accountId, pageToken: nil)
            guard !Task.isCancelled else { return }
            let sortedPage = DriveListPage(
                items: applyClientFallbackSortIfNeeded(page.items),
                nextPageToken: page.nextPageToken
            )
            if let key = cacheKeyAtStart {
                folderCache[key] = sortedPage
            }
            applyLoadedPage(sortedPage)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func performNextPageLoad() async {
        guard let account = AccountStore.shared.activeAccount,
              let token = nextPageToken,
              !token.isEmpty else {
            hasMorePages = false
            return
        }
        guard !seenPageTokens.contains(token) else {
            DiagnosticLogger.shared.log(.warning, category: "Browser", "Repeated nextPageToken detected -> stopping pagination")
            nextPageToken = nil
            hasMorePages = false
            return
        }
        seenPageTokens.insert(token)

        isLoadingMore = true
        let cacheKeyAtStart = isSearching ? nil : cacheKeyForCurrentFolder()

        do {
            let page = try await fetchPage(accountId: account.accountId, pageToken: token)
            guard !Task.isCancelled else { return }

            var existingIds = Set(rawLoadedItems.map { $0.id })
            var merged = rawLoadedItems
            for newItem in page.items where !existingIds.contains(newItem.id) {
                existingIds.insert(newItem.id)
                merged.append(newItem)
            }
            let safeNextToken: String?
            if let returned = page.nextPageToken, !returned.isEmpty, !seenPageTokens.contains(returned) {
                safeNextToken = returned
            } else {
                safeNextToken = nil
            }
            let mergedPage = DriveListPage(
                items: applyClientFallbackSortIfNeeded(merged),
                nextPageToken: safeNextToken
            )
            if let key = cacheKeyAtStart {
                folderCache[key] = mergedPage
            }
            applyLoadedPage(mergedPage)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        isLoadingMore = false
    }

    private func fetchPage(accountId: String, pageToken: String?) async throws -> DriveListPage {
        if let query = activeSearchQuery, !query.isEmpty {
            let scopeFolder = (searchScope == .currentFolder) ? currentFolder.id : nil
            return try await DriveAPIClient.shared.search(
                accountId: accountId,
                keyword: query,
                scopeFolderId: scopeFolder,
                sort: sortOption,
                pageSize: 200,
                pageToken: pageToken
            )
        } else {
            return try await DriveAPIClient.shared.listFolder(
                accountId: accountId,
                folderId: currentFolder.id,
                sort: sortOption,
                pageSize: 200,
                pageToken: pageToken
            )
        }
    }

    /// PRD §10: When sorting by size (`quotaBytesUsed`), shared files can have inconsistent quota ordering;
    /// apply deterministic client-side `size` fallback while keeping folders first.
    private func applyClientFallbackSortIfNeeded(_ list: [DriveItem]) -> [DriveItem] {
        guard sortOption == .sizeDesc else { return list }
        let folders = list.filter { $0.isFolder }
        let files = list.filter { !$0.isFolder }.sorted { a, b in
            let sa = a.size ?? -1
            let sb = b.size ?? -1
            if sa != sb {
                return sa > sb
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return folders + files
    }

    // MARK: - Presentation

    private func presentPhotoViewer(items: [DriveItem], startIndex: Int, accountId: String) {
        guard let presenter = Self.topViewController() else { return }
        let pager = PhotoPagerViewController(items: items, startIndex: startIndex, accountId: accountId)
        presenter.present(pager, animated: true)
    }

    private func presentVideoPlayer(item: DriveItem, account: DriveAccount) {
        guard let presenter = Self.topViewController() else { return }
        let savedRecord = ActiveSessionStore.shared.loadWatchRecord(accountId: account.accountId, fileId: item.effectiveId)
        let startAt = (savedRecord?.isWatched == true) ? 0 : (savedRecord?.position ?? 0)
        let initialDuration: Double
        if let savedDur = savedRecord?.duration, savedDur.isFinite, savedDur > 0 {
            initialDuration = savedDur
        } else if let millis = item.videoMediaMetadata?.durationMillis, millis > 0 {
            initialDuration = Double(millis) / 1000.0
        } else {
            initialDuration = 0
        }

        let sourceItems = isSearching ? (preSearchSnapshot?.items ?? rawLoadedItems) : rawLoadedItems
        let playlistLoader = FolderPlaylistLoader(
            accountId: account.accountId,
            folderId: currentFolder.id,
            sortOption: sortOption,
            initialItems: sourceItems,
            initialNextPageToken: isSearching ? preSearchSnapshot?.nextPageToken : nextPageToken
        )

        let playerVC = VideoPlayerViewController(
            video: item,
            accountId: account.accountId,
            renderer: .gpuNext,
            startAt: startAt,
            initialDuration: initialDuration,
            playlistLoader: playlistLoader
        )
        presenter.present(playerVC, animated: true)
    }

    private func presentLocalVideoPlayer(localItem: OfflineDownloadItem, toastMessage: String?) {
        guard let presenter = Self.topViewController() else { return }
        let savedRecord = OfflineDownloadManager.shared.resolvedWatchRecord(for: localItem)
        let startAt = (savedRecord?.isWatched == true) ? 0 : (savedRecord?.position ?? 0)
        let initialDuration = (savedRecord?.duration ?? 0) > 0
            ? (savedRecord?.duration ?? 0)
            : (localItem.durationSeconds ?? 0)
        let playlist = OfflineDownloadManager.shared.playlistForItem(localItem)

        let playerVC = VideoPlayerViewController(
            localItem: localItem,
            localPlaylist: playlist,
            renderer: .gpuNext,
            startAt: startAt,
            initialDuration: initialDuration,
            initialToastMessage: toastMessage
        )
        presenter.present(playerVC, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first

        var current = keyWindow?.rootViewController
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }
}
