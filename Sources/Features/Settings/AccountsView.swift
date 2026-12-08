import SwiftUI

struct AccountsView: View {
    @StateObject private var viewModel = AccountsViewModel()
    @ObservedObject private var accountStore = AccountStore.shared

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

                linkedAccountsSection
                addAccountSection
                cacheSection
                m1VerificationSection
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("Akun Google Drive")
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
            "OAuth Google Drive",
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
                Text("Token untuk \(acc.email) akan dicabut (best-effort) dan dihapus dari Keychain perangkat ini.")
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
                Text("Tambahkan GitHub Secret GDRIVE_CLIENT_ID di pengaturan repositori lalu build ulang IPA agar login OAuth Google aktif.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private var linkedAccountsSection: some View {
        Section(
            header: Text("Akun Tertaut (\(accountStore.accounts.count))"),
            footer: Text("Ketuk akun untuk berpindah akun aktif. Token disimpan di Keychain (bertahan setelah force quit & restart HP).")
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
                        image
                            .resizable()
                            .scaledToFill()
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
            Circle()
                .fill(Color.blue.opacity(0.85))
            Text(initials)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
        }
    }

    private var addAccountSection: some View {
        Section(
            header: Text("Tambah Akun"),
            footer: Text("Catatan (PRD §10): Karena scope drive.readonly bersifat restricted untuk aplikasi pribadi, layar \"Google belum memverifikasi aplikasi ini\" adalah 100% normal. Ketuk Lanjutan → Buka DriveStream (tidak aman), lalu centang izin baca Google Drive.")
        ) {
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
                        Text("+ Tambah Akun Google")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isSigningIn)
        }
    }

    private var cacheSection: some View {
        Section(
            header: Text("Penyimpanan Cache Gambar"),
            footer: Text("Cache memori (maks. 50 MB) otomatis dibersihkan saat background/memory warning; cache disk dibatasi maks. 150 MB.")
        ) {
            HStack {
                Text("Ukuran Cache Disk")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Text(formatBytes(viewModel.imageCacheBytes))
                    .font(.system(.subheadline, design: .monospaced))
            }

            Button(role: .destructive, action: {
                viewModel.clearImageCache()
            }) {
                HStack {
                    Image(systemName: "trash")
                    Text("Bersihkan Cache Gambar")
                }
            }
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private var m1VerificationSection: some View {
        Section(
            header: Text("Uji Verifikasi M1 (Single-Flight Refresh)"),
            footer: Text("Memaksa token akun aktif kedaluwarsa, lalu mengirim 10 panggilan paralel getAccessToken secara bersamaan. Exit criteria M1 lulus jika HTTP refresh aktual = 1.")
        ) {
            Button(action: {
                viewModel.runParallelRefreshVerification()
            }) {
                HStack {
                    if viewModel.isRunningParallelTest {
                        ProgressView()
                            .padding(.trailing, 4)
                        Text("Menjalankan 10 request paralel...")
                    } else {
                        Image(systemName: "bolt.horizontal.circle")
                        Text("Simulasi 10 Request Paralel (Token Kedaluwarsa)")
                    }
                }
            }
            .disabled(viewModel.isRunningParallelTest || accountStore.activeAccount == nil)

            if let report = viewModel.parallelTestReport {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Hasil Uji Single-Flight")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(report.passedSingleFlight ? "LULUS" : "GAGAL")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(report.passedSingleFlight ? Color.green : Color.red)
                            .cornerRadius(4)
                    }
                    resultRow("Akun", report.accountEmail)
                    resultRow("Request Berhasil", "\(report.succeededCount) / \(report.requestCount)")
                    resultRow("HTTP Refresh Aktual", "\(report.actualRefreshHTTPCount) (target: 1)")
                    resultRow("Token Unik Diterima", "\(report.uniqueAccessTokenCount)")
                    resultRow("Durasi", "\(report.durationMs) ms")
                    if let err = report.errorSummary {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func resultRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(.caption, design: .monospaced))
        }
    }
}
