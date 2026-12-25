import SwiftUI

struct DriveBrowserView: View {
    @StateObject private var viewModel = DriveBrowserViewModel()
    @ObservedObject private var accountStore = AccountStore.shared
    @ObservedObject private var sessionStore = ActiveSessionStore.shared
    @ObservedObject private var thumbCache = ContinueThumbCache.shared
    @ObservedObject private var downloadManager = OfflineDownloadManager.shared

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                if accountStore.accounts.isEmpty {
                    emptyAccountState
                } else {
                    searchBarHeader
                    breadcrumbBar
                    if let banner = viewModel.statusBannerMessage {
                        downloadStatusBanner(banner)
                    }
                    if viewModel.isLoading && !viewModel.items.isEmpty {
                        inlineLoadingStrip
                    }
                    Divider()
                    contentBody
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 18, coordinateSpace: .local)
                    .onEnded { value in
                        guard viewModel.folderStack.count > 1 else { return }
                        if value.startLocation.x < 28,
                           value.translation.width > 65,
                           abs(value.translation.height) < 55 {
                            viewModel.navigateUp()
                        }
                    }
            )
            .navigationTitle(viewModel.isSearching ? "Hasil Pencarian" : viewModel.currentFolder.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if viewModel.folderStack.count > 1 {
                        Button(action: {
                            viewModel.navigateUp()
                        }) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 18, weight: .semibold))
                                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Kembali ke folder sebelumnya")
                    } else {
                        accountSwitcherMenu
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if viewModel.displayMode == .grid {
                        Button(action: {
                            Task { await viewModel.refresh() }
                        }) {
                            Image(systemName: "arrow.clockwise")
                                .frame(minWidth: 34, minHeight: 34)
                                .contentShape(Rectangle())
                        }
                        .disabled(viewModel.isLoading)
                        .accessibilityLabel("Muat Ulang Folder")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    sortMenu
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: {
                        viewModel.toggleDisplayMode()
                    }) {
                        Image(systemName: viewModel.displayMode == .list ? "square.grid.2x2" : "list.bullet")
                            .frame(minWidth: 34, minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Ganti Tampilan Daftar/Grid")
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            viewModel.onAppear()
        }
        .alert(
            "Google Drive",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: - Toolbar Menus

    private var accountSwitcherMenu: some View {
        Menu {
            if accountStore.accounts.isEmpty {
                Text("Belum ada akun tertaut")
            } else {
                ForEach(accountStore.accounts) { account in
                    Button(action: {
                        viewModel.switchAccount(account)
                    }) {
                        HStack {
                            Text(account.email)
                            if accountStore.activeAccount?.accountId == account.accountId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "person.crop.circle")
                if let active = accountStore.activeAccount {
                    Text(active.initials)
                        .font(.caption.weight(.semibold))
                }
            }
            .frame(minWidth: 36, minHeight: 34)
            .contentShape(Rectangle())
        }
    }

    private var sortMenu: some View {
        Menu {
            ForEach(DriveSortOption.allCases) { option in
                Button(action: {
                    viewModel.selectSort(option)
                }) {
                    HStack {
                        Text(option.label)
                        if viewModel.sortOption == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .frame(minWidth: 34, minHeight: 34)
                .contentShape(Rectangle())
        }
    }

    // MARK: - Real-Time Search & Breadcrumbs

    private var searchBarHeader: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)

                TextField("Cari awalan nama...", text: $viewModel.searchText, onCommit: {
                    viewModel.submitSearchImmediately()
                })
                .font(.subheadline)
                .autocapitalization(.none)
                .disableAutocorrection(true)

                if viewModel.isLoading && viewModel.isSearching {
                    ProgressView()
                        .scaleEffect(0.75)
                }

                if !viewModel.searchText.isEmpty || viewModel.isSearching {
                    Button(action: {
                        viewModel.clearSearch()
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                            .frame(minWidth: 28, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(UIColor.secondarySystemBackground))
            .cornerRadius(10)

            if !viewModel.searchText.isEmpty || viewModel.isSearching {
                Picker("Cakupan", selection: Binding(
                    get: { viewModel.searchScope },
                    set: { viewModel.changeSearchScope($0) }
                )) {
                    ForEach(SearchScopeMode.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(SegmentedPickerStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(viewModel.folderStack.enumerated()), id: \.element.id) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Button(action: {
                        viewModel.jumpToCrumb(crumb)
                    }) {
                        Text(crumb.name)
                            .font(.caption.weight(idx == viewModel.folderStack.count - 1 ? .semibold : .regular))
                            .foregroundColor(idx == viewModel.folderStack.count - 1 ? .primary : .accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 7)
                            .background(
                                idx == viewModel.folderStack.count - 1
                                    ? Color(UIColor.tertiarySystemFill)
                                    : Color.clear
                            )
                            .cornerRadius(6)
                            .contentShape(Rectangle())
                    }
                }

                Spacer(minLength: 12)

                if !viewModel.items.isEmpty {
                    Text("\(viewModel.items.count) item\(viewModel.hasMorePages ? "+" : "")")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private func downloadStatusBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundColor(.accentColor)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundColor(.primary)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.12))
    }

    private var inlineLoadingStrip: some View {
        HStack(spacing: 8) {
            ProgressView()
                .scaleEffect(0.8)
            Text(viewModel.isSearching ? "Mencari di Google Drive..." : "Memuat ulang...")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(UIColor.secondarySystemBackground))
    }

    // MARK: - Content Area

    @ViewBuilder
    private var contentBody: some View {
        if viewModel.isLoading && viewModel.items.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                Text(viewModel.isSearching ? "Mencari di Google Drive..." : "Memuat Google Drive...")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if viewModel.items.isEmpty {
            ScrollView {
                VStack(spacing: 12) {
                    Image(systemName: viewModel.isSearching ? "magnifyingglass" : "folder")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                        .padding(.top, 60)
                    Text(viewModel.isSearching ? "Tidak ada file dengan awalan tersebut." : "Folder ini kosong.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Button("Muat Ulang") {
                        viewModel.reloadCurrentView(clearExistingItems: false)
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                await viewModel.refresh()
            }
        } else if viewModel.displayMode == .list {
            listView
        } else {
            gridView
        }
    }

    private func resolvedWatchRecord(
        for item: DriveItem,
        accountId: String,
        downloadItem: OfflineDownloadItem?
    ) -> WatchRecord? {
        guard item.isVideo else { return nil }
        if let dl = downloadItem, dl.status.isCompleted {
            return downloadManager.resolvedWatchRecord(for: dl)
        }
        return sessionStore.loadWatchRecord(accountId: accountId, fileId: item.effectiveId)
    }

    private var listView: some View {
        let activeAccountId = accountStore.activeAccount?.accountId ?? ""
        return List {
            ForEach(viewModel.items) { item in
                let downloadItem = item.isVideo ? downloadManager.existingItem(forAccountId: activeAccountId, fileId: item.effectiveId) : nil
                let record = resolvedWatchRecord(for: item, accountId: activeAccountId, downloadItem: downloadItem)
                HStack(spacing: 8) {
                    Button(action: {
                        viewModel.handleItemTap(item)
                    }) {
                        DriveListRowView(
                            item: item,
                            accountId: activeAccountId,
                            watchRecord: record,
                            thumbRevision: thumbCache.revision
                        )
                    }
                    .buttonStyle(PlainButtonStyle())

                    if item.isVideo {
                        DriveDownloadCircleButton(
                            downloadItem: downloadItem,
                            onDownload: { viewModel.downloadVideo(item) },
                            onPause: { id in downloadManager.pauseDownload(id: id) },
                            onResume: { id in downloadManager.resumeDownload(id: id) },
                            onPlayOffline: { viewModel.handleItemTap(item) }
                        )
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if item.isFolder {
                        Button(role: .destructive) {
                            viewModel.hideFolder(item)
                        } label: {
                            Label("Sembunyikan", systemImage: "eye.slash")
                        }
                    } else if item.isVideo && (downloadItem == nil || downloadItem?.status.failureMessage != nil || downloadItem?.status.isPaused == true) {
                        Button {
                            viewModel.downloadVideo(item)
                        } label: {
                            Label("Unduh", systemImage: "arrow.down.circle.fill")
                        }
                        .tint(.blue)
                    }
                }
                .contextMenu {
                    if item.isFolder {
                        Button(role: .destructive) {
                            viewModel.hideFolder(item)
                        } label: {
                            Label("Sembunyikan Folder", systemImage: "eye.slash")
                        }
                    } else if item.isVideo {
                        if let dl = downloadItem, dl.status.isCompleted {
                            Button {
                                viewModel.handleItemTap(item)
                            } label: {
                                Label("Putar Offline", systemImage: "play.circle.fill")
                            }
                            Button {
                                viewModel.playVideoFromDrive(item)
                            } label: {
                                Label("Putar dari Drive (Streaming)", systemImage: "icloud")
                            }
                        } else if let dl = downloadItem, dl.status.isActiveOrQueued {
                            Button(role: .destructive) {
                                downloadManager.cancelAndRemoveDownload(id: dl.id)
                            } label: {
                                Label("Batalkan Unduhan", systemImage: "xmark.circle")
                            }
                        } else {
                            Button {
                                viewModel.downloadVideo(item)
                            } label: {
                                Label("Unduh ke Lokal", systemImage: "arrow.down.circle")
                            }
                        }
                    }
                }
                .onAppear {
                    viewModel.loadMoreIfNeeded(currentItem: item)
                }
            }

            if viewModel.isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView()
                    Text("Memuat halaman berikutnya...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.vertical, 8)
            }
        }
        .listStyle(PlainListStyle())
        .refreshable {
            await viewModel.refresh()
        }
    }

    private var gridView: some View {
        let activeAccountId = accountStore.activeAccount?.accountId ?? ""
        return ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 12) {
                ForEach(viewModel.items) { item in
                    let downloadItem = item.isVideo ? downloadManager.existingItem(forAccountId: activeAccountId, fileId: item.effectiveId) : nil
                    let record = resolvedWatchRecord(for: item, accountId: activeAccountId, downloadItem: downloadItem)
                    Button(action: {
                        viewModel.handleItemTap(item)
                    }) {
                        DriveGridCellView(
                            item: item,
                            accountId: activeAccountId,
                            watchRecord: record,
                            downloadStatus: downloadItem?.status,
                            thumbRevision: thumbCache.revision
                        )
                    }
                    .buttonStyle(PlainButtonStyle())
                    .contextMenu {
                        if item.isFolder {
                            Button(role: .destructive) {
                                viewModel.hideFolder(item)
                            } label: {
                                Label("Sembunyikan Folder", systemImage: "eye.slash")
                            }
                        } else if item.isVideo {
                            if let dl = downloadItem, dl.status.isCompleted {
                                Button {
                                    viewModel.handleItemTap(item)
                                } label: {
                                    Label("Putar Offline", systemImage: "play.circle.fill")
                                }
                                Button {
                                    viewModel.playVideoFromDrive(item)
                                } label: {
                                    Label("Putar dari Drive (Streaming)", systemImage: "icloud")
                                }
                            } else if let dl = downloadItem, dl.status.isActiveOrQueued {
                                Button(role: .destructive) {
                                    downloadManager.cancelAndRemoveDownload(id: dl.id)
                                } label: {
                                    Label("Batalkan Unduhan", systemImage: "xmark.circle")
                                }
                            } else {
                                Button {
                                    viewModel.downloadVideo(item)
                                } label: {
                                    Label("Unduh ke Lokal", systemImage: "arrow.down.circle")
                                }
                            }
                        }
                    }
                    .onAppear {
                        viewModel.loadMoreIfNeeded(currentItem: item)
                    }
                }
            }
            .padding(12)

            if viewModel.isLoadingMore {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Memuat halaman berikutnya...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 12)
            }
        }
        .refreshable {
            await viewModel.refresh()
        }
    }

    private var emptyAccountState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "externaldrive.badge.person.crop")
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text("Belum Ada Akun Google Drive")
                .font(.headline)
            Text("Buka tab Pengaturan di bawah untuk menautkan akun Google Drive kamu.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }
}

// MARK: - List Row, Grid Cell & Async Thumbnail

private struct DriveListRowView: View {
    let item: DriveItem
    let accountId: String
    let watchRecord: WatchRecord?
    let thumbRevision: Int

    var body: some View {
        HStack(spacing: 12) {
            DriveThumbnailView(
                item: item,
                accountId: accountId,
                size: CGSize(width: 48, height: 48),
                thumbRevision: thumbRevision
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(item.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    if item.isShortcut {
                        Image(systemName: "arrow.uturn.right.circle.fill")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    if item.isFolder {
                        Text("Folder")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else {
                        if !item.formattedSize.isEmpty {
                            Text(item.formattedSize)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        if let dur = item.formattedDuration {
                            Text(dur)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        if !item.fileExtension.isEmpty {
                            Text(item.fileExtension.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        if let rec = watchRecord, rec.isWatched {
                            Text("Selesai")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.green)
                        }
                    }
                }

                if let rec = watchRecord, !rec.isWatched, rec.progressFraction > 0.01 {
                    ProgressView(value: rec.progressFraction)
                        .tint(.accentColor)
                        .frame(maxWidth: 160)
                }
            }

            Spacer(minLength: 4)

            if item.isFolder {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

private struct DriveDownloadCircleButton: View {
    let downloadItem: OfflineDownloadItem?
    let onDownload: () -> Void
    let onPause: (String) -> Void
    let onResume: (String) -> Void
    let onPlayOffline: () -> Void

    var body: some View {
        Button(action: handleTap) {
            ZStack {
                if let item = downloadItem {
                    switch item.status {
                    case .completed:
                        Circle()
                            .fill(Color.green)
                            .frame(width: 28, height: 28)
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)

                    case .downloading:
                        DriveDownloadingProgressRingView(
                            itemId: item.id,
                            fallbackFraction: item.progressFraction
                        )

                    case .queued:
                        Circle()
                            .stroke(Color.accentColor.opacity(0.35), lineWidth: 2)
                            .frame(width: 28, height: 28)
                        Image(systemName: "clock")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.accentColor)

                    case .paused:
                        Circle()
                            .stroke(Color.accentColor, lineWidth: 2)
                            .frame(width: 28, height: 28)
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.accentColor)
                            .offset(x: 1)

                    case .failed:
                        Circle()
                            .fill(Color.red.opacity(0.16))
                            .frame(width: 28, height: 28)
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.red)
                    }
                } else {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 28, height: 28)
                    Image(systemName: "arrow.down")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .frame(width: 40, height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(BorderlessButtonStyle())
        .accessibilityLabel(accessibilityTitle)
    }

    private var accessibilityTitle: String {
        guard let item = downloadItem else { return "Unduh ke lokal" }
        switch item.status {
        case .completed: return "Tersimpan lokal, putar offline"
        case .downloading: return "Jeda unduhan"
        case .queued: return "Dalam antrean, jeda unduhan"
        case .paused: return "Lanjutkan unduhan"
        case .failed: return "Coba lagi unduhan"
        }
    }

    private func handleTap() {
        guard let item = downloadItem else {
            onDownload()
            return
        }
        switch item.status {
        case .completed:
            onPlayOffline()
        case .downloading, .queued:
            onPause(item.id)
        case .paused, .failed:
            onResume(item.id)
        }
    }
}

private struct DriveDownloadingProgressRingView: View {
    let itemId: String
    let fallbackFraction: Double
    @ObservedObject private var activeProgress = OfflineDownloadManager.shared.activeProgress

    private var fraction: Double {
        if let prog = activeProgress.current, prog.itemId == itemId {
            return prog.progressFraction
        }
        return fallbackFraction
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.accentColor.opacity(0.25), lineWidth: 2.5)
                .frame(width: 28, height: 28)
            Circle()
                .trim(from: 0, to: CGFloat(max(0.04, fraction)))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 28, height: 28)
            Image(systemName: "pause.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.accentColor)
        }
    }
}

private struct DriveGridCellView: View {
    let item: DriveItem
    let accountId: String
    let watchRecord: WatchRecord?
    let downloadStatus: OfflineDownloadStatus?
    let thumbRevision: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                DriveThumbnailView(
                    item: item,
                    accountId: accountId,
                    size: CGSize(width: 108, height: 84),
                    thumbRevision: thumbRevision
                )
                    .frame(maxWidth: .infinity)
                    .frame(height: 84)

                if let dlStatus = downloadStatus, dlStatus.isCompleted || dlStatus.isActiveOrQueued {
                    Image(systemName: dlStatus.isCompleted ? "arrow.down.circle.fill" : "arrow.down.circle")
                        .font(.caption)
                        .foregroundColor(dlStatus.isCompleted ? .green : .blue)
                        .padding(3)
                        .background(Color.black.opacity(0.65))
                        .clipShape(Circle())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(4)
                }

                if let rec = watchRecord, rec.isWatched {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundColor(.green)
                        .padding(4)
                        .background(Color.black.opacity(0.65))
                        .clipShape(Circle())
                        .padding(4)
                } else if let dur = item.formattedDuration {
                    Text(dur)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.7))
                        .cornerRadius(4)
                        .padding(4)
                }
            }

            if let rec = watchRecord, !rec.isWatched, rec.progressFraction > 0.01 {
                ProgressView(value: rec.progressFraction)
                    .tint(.accentColor)
            }

            Text(item.name)
                .font(.caption.weight(.medium))
                .foregroundColor(.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !item.formattedSize.isEmpty {
                Text(item.formattedSize)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else if item.isFolder {
                Text(item.isShortcut ? "Shortcut Folder" : "Folder")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(6)
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(10)
        .contentShape(Rectangle())
    }
}

private struct DriveThumbnailView: View {
    let item: DriveItem
    let accountId: String
    let size: CGSize
    let thumbRevision: Int

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(fallbackBackgroundColor)

            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            } else {
                VStack(spacing: 2) {
                    Image(systemName: item.fallbackSymbolName)
                        .font(.system(size: min(size.width, size.height) * 0.42))
                        .foregroundColor(fallbackIconColor)
                    if item.isVideo && !item.fileExtension.isEmpty && size.height >= 70 {
                        Text(item.fileExtension.uppercased())
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(fallbackIconColor)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .cornerRadius(8)
        .task(id: "\(accountId)|\(item.cacheKey)|\(item.isVideo ? thumbRevision : 0)") {
            guard !item.isFolder else {
                image = nil
                return
            }
            if item.isVideo, !accountId.isEmpty,
               let sceneThumb = ContinueThumbCache.shared.loadThumbnail(accountId: accountId, fileId: item.effectiveId) {
                image = sceneThumb
                return
            }
            guard item.thumbnailLink != nil, !accountId.isEmpty else {
                image = nil
                return
            }
            if let cached = DriveImagePipeline.shared.cachedThumbnail(for: item, accountId: accountId) {
                image = cached
                return
            }
            let loaded = await DriveImagePipeline.shared.loadThumbnail(for: item, accountId: accountId)
            if !Task.isCancelled {
                image = loaded
            }
        }
    }

    private var fallbackBackgroundColor: Color {
        if item.isFolder { return Color.blue.opacity(0.14) }
        if item.isVideo { return Color.purple.opacity(0.14) }
        if item.isImage { return Color.green.opacity(0.14) }
        if item.isSubtitle { return Color.orange.opacity(0.14) }
        return Color.gray.opacity(0.14)
    }

    private var fallbackIconColor: Color {
        if item.isFolder { return .blue }
        if item.isVideo { return .purple }
        if item.isImage { return .green }
        if item.isSubtitle { return .orange }
        return .gray
    }
}
