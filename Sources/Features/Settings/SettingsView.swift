import SwiftUI

struct SettingsView: View {
    @StateObject private var viewModel = SettingsViewModel()
    @ObservedObject private var accountStore = AccountStore.shared
    @ObservedObject private var prefs = AppPreferences.shared
    @ObservedObject private var hiddenFoldersStore = HiddenFoldersStore.shared
    @ObservedObject private var sessionMarker = SessionMarker.shared

    var body: some View {
        NavigationView {
            List {
                if !viewModel.isClientIDConfigured {
                    missingClientIDSection
                }

                if let banner = viewModel.statusBannerMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            Text(banner)
                                .font(.subheadline)
                        }
                    }
                }

                accountsSection
                preferencesSection
                storageCacheSection
                diagnosticsSection
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("Pengaturan")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                viewModel.onAppear()
            }
            .onDisappear {
                viewModel.onDisappear()
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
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
        .alert(
            "Hapus Akun?",
            isPresented: Binding(
                get: { viewModel.accountPendingDeletion != nil },
                set: { if !$0 { viewModel.accountPendingDeletion = nil } }
            )
        ) {
            Button("Batal", role: .cancel) {
                viewModel.accountPendingDeletion = nil
            }
            Button("Hapus", role: .destructive) {
                viewModel.performDeleteAccount()
            }
        } message: {
            if let acc = viewModel.accountPendingDeletion {
                Text("Token untuk \(acc.email) akan dicabut (best-effort) dan dihapus dari perangkat ini.")
            } else {
                Text("")
            }
        }
    }

    // MARK: - Sections

    private var missingClientIDSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("GDRIVE_CLIENT_ID belum dikonfigurasi")
                        .font(.subheadline.weight(.semibold))
                }
                Text("Tambahkan GitHub Secret GDRIVE_CLIENT_ID lalu build ulang IPA agar login Google Drive aktif.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private var accountsSection: some View {
        Section(
            header: Text("Akun Google Drive (\(accountStore.accounts.count))"),
            footer: Text("Ketuk akun untuk berpindah akun aktif. Saat menambah akun, layar \"Google belum memverifikasi aplikasi ini\" adalah normal untuk aplikasi pribadi — ketuk Lanjutan → Buka DriveStream.")
        ) {
            if accountStore.accounts.isEmpty {
                Text("Belum ada akun Google Drive yang ditautkan.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
                ForEach(accountStore.accounts) { account in
                    accountRow(account)
                }
            }

            Button(action: {
                viewModel.signInOrAddAccount()
            }) {
                HStack {
                    if viewModel.isSigningIn {
                        ProgressView()
                            .padding(.trailing, 4)
                        Text("Membuka login Google...")
                    } else {
                        Image(systemName: "person.badge.plus")
                        Text("Tambah Akun Google")
                            .font(.subheadline.weight(.semibold))
                    }
                }
            }
            .disabled(viewModel.isSigningIn)
        }
    }

    private func accountRow(_ account: DriveAccount) -> some View {
        let isActive = (accountStore.activeAccount?.accountId == account.accountId)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                avatarView(for: account)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(account.displayName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if isActive {
                            Text("Aktif")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green)
                                .cornerRadius(4)
                        }
                    }

                    Text(account.email)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)

                    if account.needsReauth {
                        Text("Perlu login ulang")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.red)
                    } else {
                        Text(viewModel.tokenStatusText(for: account))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                viewModel.selectActiveAccount(account)
            }

            HStack(spacing: 10) {
                if account.needsReauth {
                    Button(action: {
                        viewModel.signInOrAddAccount()
                    }) {
                        Text("Login Ulang")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                }

                Spacer()

                Button(role: .destructive, action: {
                    viewModel.confirmDeleteAccount(account)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("Hapus Akun")
                    }
                    .font(.caption)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }

    private func avatarView(for account: DriveAccount) -> some View {
        Group {
            if let link = account.photoLink, let url = URL(string: link) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        initialsAvatar(account.initials)
                    }
                }
            } else {
                initialsAvatar(account.initials)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(Circle())
    }

    private func initialsAvatar(_ initials: String) -> some View {
        ZStack {
            Circle().fill(Color.blue.opacity(0.85))
            Text(initials)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
        }
    }

    private var preferencesSection: some View {
        let activeAccId = accountStore.activeAccount?.accountId ?? ""
        let hiddenCount = hiddenFoldersStore.hiddenFolders(for: activeAccId).count

        return Section(
            header: Text("Pemutar & Jelajah"),
            footer: Text("Auto-Skip membaca chapter OP/ED tertanam pada MKV/MP4. Jika file tanpa chapter, tombol manual Skip OP muncul bersama HUD di awal episode.")
        ) {
            Toggle("Auto-Skip Opening & Ending", isOn: $prefs.autoSkipOpeningEnding)
                .font(.subheadline)

            Toggle("Tombol Skip OP Manual (Tanpa Chapter)", isOn: $prefs.showManualSkipOPButton)
                .font(.subheadline)

            if prefs.showManualSkipOPButton {
                HStack {
                    Text("Durasi Skip OP Manual")
                        .font(.subheadline)
                    Spacer()
                    Picker("Durasi Skip OP", selection: $prefs.manualSkipOPSeconds) {
                        ForEach(AppPreferences.supportedManualSkipDurations, id: \.self) { sec in
                            Text("\(sec) dtk").tag(sec)
                        }
                    }
                    .pickerStyle(SegmentedPickerStyle())
                    .frame(maxWidth: 190)
                }
            }

            Toggle("Gestur Geser Kecerahan & Volume", isOn: $prefs.enableBrightnessVolumeGestures)
                .font(.subheadline)

            Toggle("Otomatis buka ulang player setelah jetsam", isOn: $prefs.autoReopenPlayerAfterJetsam)
                .font(.subheadline)

            NavigationLink(destination: HiddenFoldersView()) {
                HStack {
                    Text("Kelola Folder Tersembunyi")
                        .font(.subheadline)
                    Spacer()
                    if hiddenCount > 0 {
                        Text("\(hiddenCount)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private var storageCacheSection: some View {
        Section(
            header: Text("Penyimpanan & Cache"),
            footer: Text("Mencakup cache gambar/foto (maks. 150 MB), thumbnail Beranda, dan subtitle eksternal sementara.")
        ) {
            HStack {
                Text("Ukuran Cache")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Text(AppPreferences.formatByteCount(viewModel.totalCacheBytes))
                    .font(.system(.subheadline, design: .monospaced))
            }

            Button(role: .destructive, action: {
                viewModel.clearAllCaches()
            }) {
                HStack {
                    Image(systemName: "trash")
                    Text("Bersihkan Cache")
                }
            }
        }
    }

    private var diagnosticsSection: some View {
        Section(header: Text("Diagnostik & Info")) {
            Toggle("Tampilkan HUD Diagnostik di Player", isOn: $prefs.showPlayerDiagnosticsHUD)
                .font(.subheadline)

            HStack {
                Text("Status Sesi Lalu")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Text(sessionMarker.previousOutcome.title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(sessionMarker.previousOutcome.isAbnormal ? .orange : .green)
                    .multilineTextAlignment(.trailing)
            }

            HStack {
                Text("Versi Aplikasi")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Text(viewModel.appVersionDisplay)
                    .font(.system(.subheadline, design: .monospaced))
            }

            Button(action: {
                viewModel.exportLogsViaShareSheet()
            }) {
                HStack {
                    Image(systemName: "square.and.arrow.up")
                    Text("Ekspor Log")
                }
            }
        }
    }
}

struct HiddenFoldersView: View {
    @ObservedObject private var accountStore = AccountStore.shared
    @ObservedObject private var hiddenStore = HiddenFoldersStore.shared

    private var records: [HiddenFolderRecord] {
        guard let accId = accountStore.activeAccount?.accountId else { return [] }
        return hiddenStore.hiddenFolders(for: accId)
    }

    var body: some View {
        List {
            if records.isEmpty {
                Text("Tidak ada folder yang disembunyikan untuk akun aktif.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
                ForEach(records) { record in
                    HStack {
                        Image(systemName: "folder.fill")
                            .foregroundColor(.blue)
                        Text(record.folderName)
                            .font(.subheadline)
                            .lineLimit(2)
                        Spacer()
                        Button("Tampilkan") {
                            hiddenStore.unhideFolder(accountId: record.accountId, folderId: record.folderId)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .listStyle(InsetGroupedListStyle())
        .navigationTitle("Folder Tersembunyi")
        .navigationBarTitleDisplayMode(.inline)
    }
}
