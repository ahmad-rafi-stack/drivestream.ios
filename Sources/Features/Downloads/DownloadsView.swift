import SwiftUI
import UIKit

struct DownloadsView: View {
    @ObservedObject private var downloadManager = OfflineDownloadManager.shared
    @ObservedObject private var sessionStore = ActiveSessionStore.shared
    @ObservedObject private var thumbCache = ContinueThumbCache.shared

    @State private var folderPendingDeletion: OfflineFolderGroup?
    @State private var alertErrorMessage: String?

    var body: some View {
        NavigationView {
            Group {
                if downloadManager.items.isEmpty {
                    emptyStateView
                } else {
                    List {
                        storageSummarySection

                        if !downloadManager.activeAndPendingItems.isEmpty {
                            activeTransfersSection
                        }

                        if !downloadManager.completedFolders.isEmpty {
                            foldersSection
                        }

                        if !downloadManager.completedLooseFiles.isEmpty {
                            looseFilesSection
                        }
                    }
                    .listStyle(InsetGroupedListStyle())
                }
            }
            .navigationTitle("Unduhan")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .alert(
            "Hapus Folder Unduhan?",
            isPresented: Binding(
                get: { folderPendingDeletion != nil },
                set: { if !$0 { folderPendingDeletion = nil } }
            )
        ) {
            Button("Batal", role: .cancel) {
                folderPendingDeletion = nil
            }
            Button("Hapus Semua", role: .destructive) {
                if let folder = folderPendingDeletion {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        downloadManager.deleteFolder(slug: folder.folderSlug)
                    }
                }
                folderPendingDeletion = nil
            }
        } message: {
            if let folder = folderPendingDeletion {
                Text("Folder \"\(folder.displayName)\" beserta \(folder.videoCount) video (\(AppPreferences.formatByteCount(folder.totalBytes))) akan dihapus permanen dari perangkat ini.")
            } else {
                Text("")
            }
        }
        .alert(
            "Unduhan",
            isPresented: Binding(
                get: { alertErrorMessage != nil },
                set: { if !$0 { alertErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                alertErrorMessage = nil
            }
        } message: {
            Text(alertErrorMessage ?? "")
        }
    }

    // MARK: - Sections

    private var storageSummarySection: some View {
        let folderCount = downloadManager.completedFolders.count
        let videoCount = downloadManager.totalCompletedVideoCount
        let usedText = AppPreferences.formatByteCount(downloadManager.totalCompletedBytes)
        let freeText = downloadManager.availableDeviceSpaceBytes().map { AppPreferences.formatByteCount($0) }

        return Section {
            HStack(spacing: 12) {
                Image(systemName: "internaldrive.fill")
                    .font(.system(size: 22))
                    .foregroundColor(.accentColor)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor.opacity(0.14))
                    .cornerRadius(8)

                VStack(alignment: .leading, spacing: 3) {
                    Text(summaryHeadline(folderCount: folderCount, videoCount: videoCount))
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 6) {
                        Text("Terpakai \(usedText)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let freeText = freeText {
                            Text("• Sisa \(freeText)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Spacer()
            }
            .padding(.vertical, 2)
        }
    }

    private func summaryHeadline(folderCount: Int, videoCount: Int) -> String {
        if videoCount == 0 {
            return "Menyiapkan unduhan lokal"
        }
        if folderCount > 0 {
            return "\(folderCount) folder • \(videoCount) video tersimpan"
        }
        return "\(videoCount) video tersimpan"
    }

    private var activeTransfersSection: some View {
        Section(header: Text("Sedang Mengunduh (\(downloadManager.activeAndPendingItems.count))")) {
            ForEach(downloadManager.activeAndPendingItems) { item in
                ActiveDownloadRowView(item: item)
            }
        }
    }

    private var foldersSection: some View {
        Section(
            header: Text("Folder"),
            footer: Text("Video otomatis dikelompokkan berdasarkan folder asalnya di Google Drive.")
        ) {
            ForEach(downloadManager.completedFolders) { folder in
                NavigationLink(
                    destination: DownloadFolderDetailView(
                        folderSlug: folder.folderSlug,
                        initialDisplayName: folder.displayName
                    )
                ) {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.blue.opacity(0.14))
                            Image(systemName: "folder.fill")
                                .font(.system(size: 22))
                                .foregroundColor(.blue)
                        }
                        .frame(width: 46, height: 46)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(folder.displayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.primary)
                                .lineLimit(2)

                            Text("\(folder.videoCount) video • \(AppPreferences.formatByteCount(folder.totalBytes))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        folderPendingDeletion = folder
                    } label: {
                        Label("Hapus", systemImage: "trash")
                    }
                    Button {
                        promptRenameFolder(folder)
                    } label: {
                        Label("Ubah Nama", systemImage: "pencil")
                    }
                    .tint(.blue)
                }
                .contextMenu {
                    Button {
                        promptRenameFolder(folder)
                    } label: {
                        Label("Ubah Nama Folder", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        folderPendingDeletion = folder
                    } label: {
                        Label("Hapus Folder", systemImage: "trash")
                    }
                }
            }
        }
    }

    private var looseFilesSection: some View {
        Section(header: Text("File Lepas")) {
            ForEach(downloadManager.completedLooseFiles) { item in
                let record = sessionStore.loadWatchRecord(accountId: "local", fileId: item.id)
                Button(action: {
                    OfflinePlayerPresenter.present(
                        item: item,
                        playlist: downloadManager.completedLooseFiles
                    )
                }) {
                    OfflineVideoRowView(
                        item: item,
                        watchRecord: record,
                        thumbRevision: thumbCache.revision,
                        isSelecting: false,
                        isSelected: false
                    )
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            downloadManager.deleteItem(item)
                        }
                    } label: {
                        Label("Hapus", systemImage: "trash")
                    }
                    Button {
                        promptRenameFile(item)
                    } label: {
                        Label("Ubah Nama", systemImage: "pencil")
                    }
                    .tint(.blue)
                }
                .contextMenu {
                    Button {
                        promptRenameFile(item)
                    } label: {
                        Label("Ubah Nama File", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            downloadManager.deleteItem(item)
                        }
                    } label: {
                        Label("Hapus", systemImage: "trash")
                    }
                }
            }
        }
    }

    private func promptRenameFolder(_ folder: OfflineFolderGroup) {
        OfflineTextInputAlert.present(
            title: "Ubah Nama Folder",
            message: nil,
            initialText: folder.displayName,
            placeholder: "Nama folder baru",
            confirmTitle: "Simpan"
        ) { newName in
            Task { @MainActor in
                if case .failure(let err) = await downloadManager.renameFolder(fromSlug: folder.folderSlug, toNewDisplayName: newName) {
                    alertErrorMessage = err.localizedDescription
                }
            }
        }
    }

    private func promptRenameFile(_ item: OfflineDownloadItem) {
        let baseName = (item.fileName as NSString).deletingPathExtension
        let ext = item.fileExtension.isEmpty ? (item.fileName as NSString).pathExtension : item.fileExtension
        let msg = ext.isEmpty ? nil : "Ekstensi .\(ext.lowercased()) dipertahankan otomatis."
        OfflineTextInputAlert.present(
            title: "Ubah Nama File",
            message: msg,
            initialText: baseName.isEmpty ? item.fileName : baseName,
            placeholder: "Nama file baru",
            confirmTitle: "Simpan"
        ) { newName in
            Task { @MainActor in
                if case .failure(let err) = await downloadManager.renameItem(id: item.id, toNewName: newName) {
                    alertErrorMessage = err.localizedDescription
                }
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text("Belum Ada Unduhan Lokal")
                .font(.headline)
            Text("Tekan lama atau geser kiri pada video di tab Jelajah untuk mengunduh. File otomatis masuk ke folder asalnya dan bisa diputar offline kapan saja.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }
}

// MARK: - Folder Detail View (1-Tap Episode List + Multi-Select Delete)

private struct DownloadFolderDetailView: View {
    let folderSlug: String
    let initialDisplayName: String

    @ObservedObject private var downloadManager = OfflineDownloadManager.shared
    @ObservedObject private var sessionStore = ActiveSessionStore.shared
    @ObservedObject private var thumbCache = ContinueThumbCache.shared

    @State private var isSelecting: Bool = false
    @State private var selectedIds: Set<String> = []
    @State private var alertErrorMessage: String?

    private var folderGroup: OfflineFolderGroup? {
        downloadManager.folderGroup(forSlug: folderSlug)
    }

    private var episodes: [OfflineDownloadItem] {
        folderGroup?.items ?? []
    }

    private var displayTitle: String {
        folderGroup?.displayName ?? initialDisplayName
    }

    private var allSelected: Bool {
        guard !episodes.isEmpty else { return false }
        return episodes.allSatisfy { selectedIds.contains($0.id) }
    }

    private var selectedCount: Int {
        episodes.reduce(0) { $0 + (selectedIds.contains($1.id) ? 1 : 0) }
    }

    var body: some View {
        Group {
            if episodes.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "folder")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("Folder ini sudah kosong.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
            } else {
                List {
                    Section(
                        header: Text("\(episodes.count) video • \(AppPreferences.formatByteCount(folderGroup?.totalBytes ?? 0))")
                    ) {
                        ForEach(episodes) { item in
                            let record = sessionStore.loadWatchRecord(accountId: "local", fileId: item.id)
                            let isSelected = selectedIds.contains(item.id)
                            Button(action: {
                                if isSelecting {
                                    toggleSelection(item.id)
                                } else {
                                    OfflinePlayerPresenter.present(item: item, playlist: episodes)
                                }
                            }) {
                                OfflineVideoRowView(
                                    item: item,
                                    watchRecord: record,
                                    thumbRevision: thumbCache.revision,
                                    isSelecting: isSelecting,
                                    isSelected: isSelected
                                )
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if !isSelecting {
                                    Button(role: .destructive) {
                                        withAnimation(.easeInOut(duration: 0.25)) {
                                            downloadManager.deleteItem(item)
                                        }
                                    } label: {
                                        Label("Hapus", systemImage: "trash")
                                    }
                                    Button {
                                        promptRenameFile(item)
                                    } label: {
                                        Label("Ubah Nama", systemImage: "pencil")
                                    }
                                    .tint(.blue)
                                }
                            }
                            .contextMenu {
                                if !isSelecting {
                                    Button {
                                        promptRenameFile(item)
                                    } label: {
                                        Label("Ubah Nama File", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        withAnimation(.easeInOut(duration: 0.25)) {
                                            downloadManager.deleteItem(item)
                                        }
                                    } label: {
                                        Label("Hapus", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(InsetGroupedListStyle())
            }
        }
        .navigationTitle(displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if isSelecting {
                    HStack(spacing: 12) {
                        Button(allSelected ? "Batal Pilih" : "Pilih Semua") {
                            if allSelected {
                                selectedIds.removeAll()
                            } else {
                                selectedIds = Set(episodes.map { $0.id })
                            }
                        }
                        Button("Selesai") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isSelecting = false
                                selectedIds.removeAll()
                            }
                        }
                        .font(.body.weight(.semibold))
                    }
                } else if !episodes.isEmpty {
                    Button("Pilih") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedIds.removeAll()
                            isSelecting = true
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        Text(selectedCount == 0 ? "Pilih video untuk dihapus" : "\(selectedCount) video dipilih")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button(role: .destructive) {
                            let toDelete = selectedIds
                            selectedIds.removeAll()
                            isSelecting = false
                            withAnimation(.easeInOut(duration: 0.25)) {
                                downloadManager.deleteItems(ids: toDelete)
                            }
                        } label: {
                            Text(selectedCount > 0 ? "Hapus (\(selectedCount))" : "Hapus")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(selectedCount == 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: episodes.isEmpty) { isEmpty in
            if isEmpty && isSelecting {
                isSelecting = false
                selectedIds.removeAll()
            }
        }
        .alert(
            "Unduhan",
            isPresented: Binding(
                get: { alertErrorMessage != nil },
                set: { if !$0 { alertErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                alertErrorMessage = nil
            }
        } message: {
            Text(alertErrorMessage ?? "")
        }
    }

    private func promptRenameFile(_ item: OfflineDownloadItem) {
        let baseName = (item.fileName as NSString).deletingPathExtension
        let ext = item.fileExtension.isEmpty ? (item.fileName as NSString).pathExtension : item.fileExtension
        let msg = ext.isEmpty ? nil : "Ekstensi .\(ext.lowercased()) dipertahankan otomatis."
        OfflineTextInputAlert.present(
            title: "Ubah Nama File",
            message: msg,
            initialText: baseName.isEmpty ? item.fileName : baseName,
            placeholder: "Nama file baru",
            confirmTitle: "Simpan"
        ) { newName in
            Task { @MainActor in
                if case .failure(let err) = await downloadManager.renameItem(id: item.id, toNewName: newName) {
                    alertErrorMessage = err.localizedDescription
                }
            }
        }
    }

    private func toggleSelection(_ id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }
}

// MARK: - Active Transfer Row

private struct ActiveDownloadRowView: View {
    let item: OfflineDownloadItem
    @ObservedObject private var downloadManager = OfflineDownloadManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(AppPreferences.decodeDisplayName(item.fileName))
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(2)

                    if !item.folderDisplayName.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.fill")
                                .font(.caption2)
                                .foregroundColor(.blue)
                            Text(item.folderDisplayName)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 8)

                actionButtons
            }

            if item.status.isDownloading || item.status.isPaused {
                ProgressView(value: item.progressFraction)
                    .tint(item.status.isPaused ? .orange : .accentColor)
            }

            statusCaption
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 10) {
            switch item.status {
            case .downloading, .queued:
                Button(action: {
                    downloadManager.pauseDownload(id: item.id)
                }) {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Jeda unduhan")

                Button(action: {
                    downloadManager.cancelAndRemoveDownload(id: item.id)
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Batalkan unduhan")

            case .paused:
                Button(action: {
                    downloadManager.resumeDownload(id: item.id)
                }) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Lanjutkan unduhan")

                Button(action: {
                    downloadManager.cancelAndRemoveDownload(id: item.id)
                }) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.red)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Hapus unduhan")

            case .failed:
                Button(action: {
                    downloadManager.resumeDownload(id: item.id)
                }) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.orange)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Coba lagi unduhan")

                Button(action: {
                    downloadManager.cancelAndRemoveDownload(id: item.id)
                }) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.red)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Hapus unduhan")

            case .completed:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var statusCaption: some View {
        switch item.status {
        case .queued:
            Text("Menunggu antrean...")
                .font(.caption2)
                .foregroundColor(.secondary)

        case .downloading:
            let pct = Int((item.progressFraction * 100.0).rounded())
            let dl = AppPreferences.formatByteCount(item.downloadedBytes)
            if item.expectedBytes > 0 {
                let total = AppPreferences.formatByteCount(item.expectedBytes)
                Text("\(dl) / \(total) • \(pct)%")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
            } else {
                Text("Mengunduh • \(dl)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
            }

        case .paused:
            let dl = AppPreferences.formatByteCount(item.downloadedBytes)
            if item.expectedBytes > 0 {
                let total = AppPreferences.formatByteCount(item.expectedBytes)
                Text("Dijeda • \(dl) / \(total)")
                    .font(.caption2)
                    .foregroundColor(.orange)
            } else {
                Text("Dijeda • \(dl)")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }

        case .failed(let message):
            Text(message)
                .font(.caption2)
                .foregroundColor(.red)
                .lineLimit(2)

        case .completed:
            EmptyView()
        }
    }
}

// MARK: - Completed Offline Video Row (Zero Main-Thread Disk I/O)

private struct OfflineVideoRowView: View {
    let item: OfflineDownloadItem
    let watchRecord: WatchRecord?
    let thumbRevision: Int
    let isSelecting: Bool
    let isSelected: Bool

    @State private var thumbnail: UIImage?

    init(
        item: OfflineDownloadItem,
        watchRecord: WatchRecord?,
        thumbRevision: Int,
        isSelecting: Bool,
        isSelected: Bool
    ) {
        self.item = item
        self.watchRecord = watchRecord
        self.thumbRevision = thumbRevision
        self.isSelecting = isSelecting
        self.isSelected = isSelected
        _thumbnail = State(
            initialValue: ContinueThumbCache.shared.cachedThumbnail(
                accountId: "local",
                fileId: item.id
            )
        )
    }

    var body: some View {
        HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .transition(.opacity.combined(with: .scale))
            }

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.purple.opacity(0.14))

                if let thumb = thumbnail {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 72, height: 48)
                        .clipped()
                } else {
                    Image(systemName: "film.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.purple)
                }
            }
            .frame(width: 72, height: 48)
            .cornerRadius(8)

            VStack(alignment: .leading, spacing: 4) {
                Text(AppPreferences.decodeDisplayName(item.fileName))
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    Text(AppPreferences.formatByteCount(item.displaySizeBytes))
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if !item.fileExtension.isEmpty {
                        Text(item.fileExtension.uppercased())
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.secondary)
                    }

                    if !item.sidecarSubtitleRelativePaths.isEmpty {
                        Text("SUB")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.orange)
                    }
                }

                if let rec = watchRecord, !rec.isWatched, rec.progressFraction > 0.01 {
                    ProgressView(value: rec.progressFraction)
                        .tint(.accentColor)
                        .frame(maxWidth: 160)
                }
            }

            Spacer(minLength: 4)

            if let rec = watchRecord, rec.isWatched {
                Image(systemName: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundColor(.green)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .task(id: "\(item.id)|\(thumbRevision)") {
            if let mem = ContinueThumbCache.shared.cachedThumbnail(accountId: "local", fileId: item.id) {
                if thumbnail !== mem { thumbnail = mem }
                return
            }
            let loaded = await ContinueThumbCache.shared.loadThumbnailAsync(
                accountId: "local",
                fileId: item.id
            )
            if !Task.isCancelled {
                thumbnail = loaded
            }
        }
    }
}

// MARK: - Presenter Helper

@MainActor
private enum OfflinePlayerPresenter {
    static func present(item: OfflineDownloadItem, playlist: [OfflineDownloadItem]) {
        guard let presenter = topViewController() else { return }
        let saved = ActiveSessionStore.shared.loadWatchRecord(accountId: "local", fileId: item.id)
        let startAt = (saved?.isWatched == true) ? 0 : (saved?.position ?? 0)
        let initialDuration = (saved?.duration ?? 0) > 0 ? (saved?.duration ?? 0) : (item.durationSeconds ?? 0)

        let playerVC = VideoPlayerViewController(
            localItem: item,
            localPlaylist: playlist,
            renderer: .gpuNext,
            startAt: startAt,
            initialDuration: initialDuration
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

/// Native iOS 15 text-input alert (SwiftUI `.alert` with `TextField` requires iOS 16+).
@MainActor
private enum OfflineTextInputAlert {
    static func present(
        title: String,
        message: String?,
        initialText: String,
        placeholder: String,
        confirmTitle: String,
        onConfirm: @escaping (String) -> Void
    ) {
        guard let presenter = topViewController() else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addTextField { textField in
            textField.text = initialText
            textField.placeholder = placeholder
            textField.clearButtonMode = .whileEditing
            textField.autocapitalizationType = .sentences
            textField.returnKeyType = .done
        }
        alert.addAction(UIAlertAction(title: "Batal", style: .cancel))
        alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { _ in
            let value = alert.textFields?.first?.text ?? ""
            onConfirm(value)
        })
        presenter.present(alert, animated: true)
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
