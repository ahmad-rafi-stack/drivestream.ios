import Foundation
import UIKit

@MainActor
final class HomeViewModel: ObservableObject {
    @Published var errorMessage: String?
    @Published var isSelecting: Bool = false
    @Published var selectedRecordIds: Set<String> = []

    private var hasHandledAutoReopenOnLaunch = false

    func handleAppearIfNeeded() {
        ActiveSessionStore.shared.reloadActiveSession()

        guard !hasHandledAutoReopenOnLaunch else { return }
        hasHandledAutoReopenOnLaunch = true

        if AppPreferences.shared.autoReopenPlayerAfterJetsam,
           let session = ActiveSessionStore.shared.activeSession,
           (session.sourceKind == .googleDrive || session.sourceKind == .localFile) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.resumeJetsamSession(session)
            }
        }
    }

    func resumeJetsamSession(_ session: ActivePlayerSession) {
        if session.sourceKind == .localFile {
            guard let localItem = OfflineDownloadManager.shared.completedItem(id: session.fileId) else {
                ActiveSessionStore.shared.clearActiveSession(sync: false)
                errorMessage = "File unduhan lokal untuk sesi ini sudah dihapus."
                return
            }
            presentLocalPlayer(
                item: localItem,
                startAt: session.position,
                initialDuration: session.duration,
                restoreOrientationMode: session.orientationMode,
                restoreScreenLocked: session.isScreenLocked
            )
            return
        }
        guard session.sourceKind == .googleDrive else {
            ActiveSessionStore.shared.clearActiveSession(sync: false)
            return
        }
        guard let account = AccountStore.shared.account(for: session.accountId) else {
            ActiveSessionStore.shared.clearActiveSession(sync: false)
            errorMessage = "Akun Google Drive untuk sesi ini sudah dihapus."
            return
        }
        guard !account.needsReauth else {
            errorMessage = "Akun \(account.email) perlu login ulang di tab Pengaturan."
            return
        }

        let item = DriveItem(
            id: session.fileId,
            name: session.fileName,
            mimeType: "video/x-matroska",
            size: nil,
            modifiedTime: nil,
            modifiedDate: nil,
            thumbnailLink: nil,
            parents: session.parentFolderId.map { [$0] } ?? [],
            shortcutDetails: nil,
            videoMediaMetadata: nil
        )

        let playlistLoader: FolderPlaylistLoader? = session.parentFolderId.map { folderId in
            FolderPlaylistLoader(
                accountId: account.accountId,
                folderId: folderId,
                sortOption: .nameNatural,
                initialItems: [],
                initialNextPageToken: nil
            )
        }

        presentPlayer(
            item: item,
            accountId: account.accountId,
            startAt: session.position,
            initialDuration: session.duration,
            playlistLoader: playlistLoader,
            restoreOrientationMode: session.orientationMode,
            restoreScreenLocked: session.isScreenLocked
        )
    }

    func dismissJetsamBanner() {
        ActiveSessionStore.shared.clearActiveSession(sync: false)
    }

    func openWatchRecord(_ record: WatchRecord) {
        if record.accountId == "local" {
            guard let localItem = OfflineDownloadManager.shared.completedItem(id: record.fileId) else {
                _ = ActiveSessionStore.shared.deleteWatchRecords(ids: [record.id])
                errorMessage = "File unduhan lokal untuk riwayat ini sudah dihapus."
                return
            }
            let startAt = record.isWatched ? 0 : record.position
            presentLocalPlayer(
                item: localItem,
                startAt: startAt,
                initialDuration: record.duration,
                restoreOrientationMode: nil,
                restoreScreenLocked: false
            )
            return
        }
        guard let account = AccountStore.shared.account(for: record.accountId) else {
            errorMessage = "Akun Google Drive untuk riwayat ini tidak ditemukan."
            return
        }
        guard !account.needsReauth else {
            errorMessage = "Akun \(account.email) perlu login ulang di tab Pengaturan."
            return
        }

        let item = DriveItem(
            id: record.fileId,
            name: record.fileName,
            mimeType: "video/x-matroska",
            size: nil,
            modifiedTime: nil,
            modifiedDate: nil,
            thumbnailLink: nil,
            parents: record.parentFolderId.map { [$0] } ?? [],
            shortcutDetails: nil,
            videoMediaMetadata: nil
        )

        let playlistLoader: FolderPlaylistLoader? = record.parentFolderId.map { folderId in
            FolderPlaylistLoader(
                accountId: account.accountId,
                folderId: folderId,
                sortOption: .nameNatural,
                initialItems: [],
                initialNextPageToken: nil
            )
        }

        let startAt = record.isWatched ? 0 : record.position
        presentPlayer(
            item: item,
            accountId: account.accountId,
            startAt: startAt,
            initialDuration: record.duration,
            playlistLoader: playlistLoader,
            restoreOrientationMode: nil,
            restoreScreenLocked: false
        )
    }

    func enterSelectionMode() {
        selectedRecordIds.removeAll()
        isSelecting = true
    }

    func exitSelectionMode() {
        isSelecting = false
        selectedRecordIds.removeAll()
    }

    func toggleSelection(for recordId: String) {
        if selectedRecordIds.contains(recordId) {
            selectedRecordIds.remove(recordId)
        } else {
            selectedRecordIds.insert(recordId)
        }
    }

    func toggleSelectAll(in records: [WatchRecord]) {
        let allIds = Set(records.map { $0.id })
        if !allIds.isEmpty && selectedRecordIds.isSuperset(of: allIds) {
            selectedRecordIds.removeAll()
        } else {
            selectedRecordIds = allIds
        }
    }

    func deleteRecord(_ record: WatchRecord) {
        selectedRecordIds.remove(record.id)
        let removed = ActiveSessionStore.shared.deleteWatchRecords(ids: [record.id])
        ContinueThumbCache.shared.removeThumbnails(for: removed)
    }

    func deleteSelectedRecords() {
        let idsToDelete = selectedRecordIds
        guard !idsToDelete.isEmpty else { return }
        selectedRecordIds.removeAll()
        isSelecting = false
        let removed = ActiveSessionStore.shared.deleteWatchRecords(ids: idsToDelete)
        ContinueThumbCache.shared.removeThumbnails(for: removed)
    }

    private func presentPlayer(
        item: DriveItem,
        accountId: String,
        startAt: Double,
        initialDuration: Double = 0,
        playlistLoader: FolderPlaylistLoader?,
        restoreOrientationMode: String?,
        restoreScreenLocked: Bool
    ) {
        guard let presenter = Self.topViewController() else { return }
        let playerVC = VideoPlayerViewController(
            video: item,
            accountId: accountId,
            renderer: .gpuNext,
            startAt: startAt,
            initialDuration: initialDuration,
            playlistLoader: playlistLoader,
            restoreOrientationMode: restoreOrientationMode,
            restoreScreenLocked: restoreScreenLocked
        )
        presenter.present(playerVC, animated: true)
    }

    private func presentLocalPlayer(
        item: OfflineDownloadItem,
        startAt: Double,
        initialDuration: Double = 0,
        restoreOrientationMode: String?,
        restoreScreenLocked: Bool
    ) {
        guard let presenter = Self.topViewController() else { return }
        let playlist = OfflineDownloadManager.shared.playlistForItem(item)
        let playerVC = VideoPlayerViewController(
            localItem: item,
            localPlaylist: playlist,
            renderer: .gpuNext,
            startAt: startAt,
            initialDuration: initialDuration,
            restoreOrientationMode: restoreOrientationMode,
            restoreScreenLocked: restoreScreenLocked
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
