import SwiftUI

struct HomeView: View {
    @StateObject private var viewModel = HomeViewModel()
    @ObservedObject private var sessionStore = ActiveSessionStore.shared
    @ObservedObject private var accountStore = AccountStore.shared
    @ObservedObject private var thumbCache = ContinueThumbCache.shared
    @ObservedObject private var downloadManager = OfflineDownloadManager.shared

    private var filteredRecords: [WatchRecord] {
        let activeId = accountStore.activeAccount?.accountId
        return sessionStore.watchRecords.filter { record in
            if record.accountId == "local" {
                return downloadManager.hasCompletedItem(id: record.fileId)
            }
            if let activeId = activeId {
                return record.accountId == activeId
            }
            return false
        }
    }

    private func canResumeJetsamSession(_ session: ActivePlayerSession) -> Bool {
        if session.sourceKind == .localFile {
            return downloadManager.hasCompletedItem(id: session.fileId)
        }
        return session.sourceKind == .googleDrive &&
            accountStore.accounts.contains(where: { $0.accountId == session.accountId })
    }

    private func allVisibleSelected(in records: [WatchRecord]) -> Bool {
        guard !records.isEmpty else { return false }
        return records.allSatisfy { viewModel.selectedRecordIds.contains($0.id) }
    }

    private func selectedVisibleCount(in records: [WatchRecord]) -> Int {
        return records.reduce(0) { count, record in
            count + (viewModel.selectedRecordIds.contains(record.id) ? 1 : 0)
        }
    }

    var body: some View {
        let records = filteredRecords
        return NavigationView {
            List {
                if !viewModel.isSelecting,
                   let activeSession = sessionStore.activeSession,
                   canResumeJetsamSession(activeSession) {
                    jetsamRecoverySection(activeSession)
                }

                continueWatchingSection(records: records)
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("Beranda")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if viewModel.isSelecting {
                        Button(allVisibleSelected(in: records) ? "Batal Pilih" : "Pilih Semua") {
                            viewModel.toggleSelectAll(in: records)
                        }
                    } else if !records.isEmpty {
                        Button("Pilih") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                viewModel.enterSelectionMode()
                            }
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if viewModel.isSelecting {
                        Button("Selesai") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                viewModel.exitSelectionMode()
                            }
                        }
                        .font(.body.weight(.semibold))
                    } else {
                        accountPickerMenu
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if viewModel.isSelecting {
                    selectionBottomBar(selectedCount: selectedVisibleCount(in: records))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            viewModel.handleAppearIfNeeded()
        }
        .onChange(of: accountStore.activeAccountId) { _ in
            if viewModel.isSelecting {
                viewModel.exitSelectionMode()
            }
        }
        .onChange(of: records.isEmpty) { isEmpty in
            if isEmpty && viewModel.isSelecting {
                viewModel.exitSelectionMode()
            }
        }
        .alert(
            "DriveStream",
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

    // MARK: - Cold-Start / Jetsam Recovery Banner (PRD §6)

    private func jetsamRecoverySection(_ session: ActivePlayerSession) -> some View {
        Section(header: Text("Lanjutkan Sesi Terakhir")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 32))
                        .foregroundColor(.accentColor)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Lanjutkan \(AppPreferences.decodeDisplayName(session.fileName))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(2)
                        Text("Posisi terakhir • \(AppPreferences.formatClock(session.position))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Button(action: {
                        viewModel.resumeJetsamSession(session)
                    }) {
                        Text("Lanjutkan")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)

                    Button(role: .destructive, action: {
                        viewModel.dismissJetsamBanner()
                    }) {
                        Text("Abaikan")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Continue Watching Section (PRD §9 & §12)

    private func continueWatchingSection(records: [WatchRecord]) -> some View {
        Section(
            header: Text("Lanjutkan Menonton"),
            footer: Text(accountStore.activeAccount.map { "Riwayat untuk \($0.email). Geser kiri pada item untuk menghapus." } ?? "Tautkan akun Google Drive di tab Pengaturan untuk mulai menonton.")
        ) {
            if accountStore.accounts.isEmpty && records.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "play.tv")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary)
                    Text("Belum Ada Akun Google Drive")
                        .font(.subheadline.weight(.semibold))
                    Text("Buka tab Pengaturan untuk menambahkan akun Google Drive.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else if records.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 34))
                        .foregroundColor(.secondary)
                    Text("Belum ada riwayat tontonan")
                        .font(.subheadline.weight(.semibold))
                    Text("Putar video dari tab Jelajah agar muncul di sini.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                ForEach(records) { record in
                    let isSelected = viewModel.selectedRecordIds.contains(record.id)
                    Button(action: {
                        if viewModel.isSelecting {
                            viewModel.toggleSelection(for: record.id)
                        } else {
                            viewModel.openWatchRecord(record)
                        }
                    }) {
                        ContinueWatchingRowView(
                            record: record,
                            thumbRevision: thumbCache.revision,
                            isSelecting: viewModel.isSelecting,
                            isSelected: isSelected
                        )
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if !viewModel.isSelecting {
                            Button(role: .destructive) {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    viewModel.deleteRecord(record)
                                }
                            } label: {
                                Label("Hapus", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    private func selectionBottomBar(selectedCount count: Int) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Text(count == 0 ? "Pilih item untuk dihapus" : "\(count) item dipilih")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Button(role: .destructive) {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        viewModel.deleteSelectedRecords()
                    }
                } label: {
                    Text(count > 0 ? "Hapus (\(count))" : "Hapus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(count == 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }

    private var accountPickerMenu: some View {
        Menu {
            if accountStore.accounts.isEmpty {
                Text("Belum ada akun tertaut")
            } else {
                ForEach(accountStore.accounts) { account in
                    Button(action: {
                        AccountStore.shared.setActiveAccount(accountId: account.accountId)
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
}

private struct ContinueWatchingRowView: View {
    let record: WatchRecord
    let thumbRevision: Int
    let isSelecting: Bool
    let isSelected: Bool

    @State private var thumbnail: UIImage?

    init(record: WatchRecord, thumbRevision: Int, isSelecting: Bool, isSelected: Bool) {
        self.record = record
        self.thumbRevision = thumbRevision
        self.isSelecting = isSelecting
        self.isSelected = isSelected
        _thumbnail = State(
            initialValue: ContinueThumbCache.shared.cachedThumbnail(
                accountId: record.accountId,
                fileId: record.fileId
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
                    .fill(Color.purple.opacity(0.16))

                if let thumb = thumbnail {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 80, height: 52)
                        .clipped()
                } else {
                    Image(systemName: "film.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.purple)
                }
            }
            .frame(width: 80, height: 52)
            .cornerRadius(8)

            VStack(alignment: .leading, spacing: 5) {
                Text(AppPreferences.decodeDisplayName(record.fileName))
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                    .lineLimit(2)

                ProgressView(value: record.isWatched ? 1.0 : record.progressFraction)
                    .tint(record.isWatched ? .green : .accentColor)

                HStack(spacing: 8) {
                    if record.accountId == "local" {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption2)
                            Text("Offline")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundColor(.green)
                    }
                    if record.isWatched {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                            Text("Selesai")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundColor(.green)
                    } else {
                        Text(AppPreferences.formatClock(record.position))
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        let rem = AppPreferences.formatRemainingTime(position: record.position, duration: record.duration)
                        if !rem.isEmpty {
                            Text("• \(rem)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .task(id: "\(record.id)|\(thumbRevision)") {
            if let mem = ContinueThumbCache.shared.cachedThumbnail(accountId: record.accountId, fileId: record.fileId) {
                if thumbnail !== mem {
                    thumbnail = mem
                }
                return
            }
            let loaded = await ContinueThumbCache.shared.loadThumbnailAsync(
                accountId: record.accountId,
                fileId: record.fileId
            )
            if !Task.isCancelled {
                thumbnail = loaded
            }
        }
    }
}
