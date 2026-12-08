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

    @Published var sortOption: DriveSortOption = .nameNatural
    @Published var displayMode: BrowserDisplayMode = .list
    @Published var searchText: String = ""
    @Published var searchScope: SearchScopeMode = .currentFolder
    @Published private(set) var activeSearchQuery: String?

    private var nextPageToken: String?
    private var loadTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var lastLoadedAccountId: String?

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
        reloadCurrentView()
    }

    func toggleDisplayMode() {
        displayMode = (displayMode == .list) ? .grid : .list
    }

    // MARK: - Folder Navigation

    func openFolder(id: String, name: String) {
        clearSearchWithoutReload()
        folderStack.append(FolderCrumb(id: id, name: name))
        reloadCurrentView()
    }

    func jumpToCrumb(_ crumb: FolderCrumb) {
        guard let idx = folderStack.firstIndex(of: crumb) else { return }
        clearSearchWithoutReload()
        folderStack = Array(folderStack.prefix(idx + 1))
        reloadCurrentView()
    }

    func navigateUp() {
        guard folderStack.count > 1 else { return }
        clearSearchWithoutReload()
        folderStack.removeLast()
        reloadCurrentView()
    }

    // MARK: - Search

    func submitSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            clearSearch()
            return
        }
        activeSearchQuery = trimmed
        reloadCurrentView()
    }

    func clearSearch() {
        searchText = ""
        activeSearchQuery = nil
        reloadCurrentView()
    }

    func changeSearchScope(_ scope: SearchScopeMode) {
        guard searchScope != scope else { return }
        searchScope = scope
        if activeSearchQuery != nil {
            reloadCurrentView()
        }
    }

    // MARK: - Loading & Pagination

    func refresh() async {
        await performInitialLoad()
    }

    func reloadCurrentView() {
        loadTask?.cancel()
        loadTask = Task {
            await performInitialLoad()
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
            presentVideoPlayer(item: item, account: activeAccount)
            return
        }

        errorMessage = "Tipe file '\(item.name)' belum didukung untuk diputar di DriveStream."
    }

    // MARK: - Private Loading Implementation

    private func handleAccountChanged(_ newAccountId: String?) {
        lastLoadedAccountId = newAccountId
        loadTask?.cancel()
        folderStack = [FolderCrumb(id: "root", name: "My Drive")]
        clearSearchWithoutReload()
        items = []
        nextPageToken = nil
        hasMorePages = false
        errorMessage = nil

        guard newAccountId != nil else { return }
        reloadCurrentView()
    }

    private func clearSearchWithoutReload() {
        searchText = ""
        activeSearchQuery = nil
    }

    private func performInitialLoad() async {
        guard let account = AccountStore.shared.activeAccount else {
            items = []
            hasMorePages = false
            nextPageToken = nil
            return
        }

        if account.needsReauth {
            errorMessage = "Akun \(account.email) perlu login ulang di tab Akun."
            items = []
            hasMorePages = false
            return
        }

        isLoading = true
        errorMessage = nil
        nextPageToken = nil

        do {
            let page = try await fetchPage(accountId: account.accountId, pageToken: nil)
            guard !Task.isCancelled else { return }
            items = applyClientFallbackSortIfNeeded(page.items)
            nextPageToken = page.nextPageToken
            hasMorePages = (page.nextPageToken != nil)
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

        isLoadingMore = true
        do {
            let page = try await fetchPage(accountId: account.accountId, pageToken: token)
            guard !Task.isCancelled else { return }

            var existingIds = Set(items.map { $0.id })
            var merged = items
            for newItem in page.items where !existingIds.contains(newItem.id) {
                existingIds.insert(newItem.id)
                merged.append(newItem)
            }
            items = applyClientFallbackSortIfNeeded(merged)
            nextPageToken = page.nextPageToken
            hasMorePages = (page.nextPageToken != nil)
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
        let renderer = RendererOption(rawValue: SpikeConfigStore.shared.selectedRendererRaw) ?? .gpuNext
        let savedRecord = ActiveSessionStore.shared.loadWatchRecord(accountId: account.accountId, fileId: item.effectiveId)
        let startAt = (savedRecord?.isWatched == true) ? 0 : (savedRecord?.position ?? 0)

        let ref = MediaRef(
            source: .drive(accountId: account.accountId, fileId: item.effectiveId),
            fileName: item.name,
            parentFolderId: currentFolder.id
        )
        let provider = AccountDriveTokenProvider(accountId: account.accountId)
        let playerVC = SpikePlayerViewController(
            item: ref,
            renderer: renderer,
            startAt: startAt,
            securityScopedURL: nil,
            driveTokenProvider: provider,
            spikeTokenProvider: nil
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
