import Combine
import Foundation

@MainActor
final class AccountsViewModel: ObservableObject {
    @Published var isSigningIn: Bool = false
    @Published var isRunningParallelTest: Bool = false
    @Published var parallelTestReport: ParallelRefreshTestReport?
    @Published var errorMessage: String?
    @Published var statusBannerMessage: String?
    @Published var accountPendingDeletion: DriveAccount?
    @Published private(set) var imageCacheBytes: Int64 = 0
    @Published private(set) var nowTick: Date = Date()

    private var timer: Timer?

    init() {}

    func onAppear() {
        nowTick = Date()
        startTimerIfNeeded()
        refreshImageCacheSize()
    }

    func onDisappear() {
        stopTimer()
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let newTimer = Timer(timeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.nowTick = Date()
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    func refreshImageCacheSize() {
        Task {
            let bytes = await DriveImagePipeline.shared.diskCacheSizeBytesAsync()
            self.imageCacheBytes = bytes
        }
    }

    func clearImageCache() {
        DriveImagePipeline.shared.clearAllCaches()
        refreshImageCacheSize()
        statusBannerMessage = "Cache gambar memori & disk berhasil dibersihkan."
    }

    deinit {
        timer?.invalidate()
    }

    var isClientIDConfigured: Bool {
        return (try? OAuthPKCEClient.shared.resolvedClientID()) != nil
    }

    func signInOrAddAccount() {
        guard !isSigningIn else { return }
        isSigningIn = true
        errorMessage = nil
        statusBannerMessage = nil

        Task {
            defer {
                self.isSigningIn = false
                self.nowTick = Date()
            }
            do {
                let (account, token) = try await OAuthPKCEClient.shared.signIn()
                AccountStore.shared.upsertAccount(account, token: token, makeActive: true)
                self.statusBannerMessage = "Akun \(account.email) berhasil ditautkan & diaktifkan."
            } catch let oauthErr as OAuthError {
                if case .userCancelled = oauthErr {
                    return
                }
                self.errorMessage = oauthErr.localizedDescription
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func selectActiveAccount(_ account: DriveAccount) {
        AccountStore.shared.setActiveAccount(accountId: account.accountId)
        nowTick = Date()
    }

    func confirmDeleteAccount(_ account: DriveAccount) {
        accountPendingDeletion = account
    }

    func performDeleteAccount() {
        guard let target = accountPendingDeletion else { return }
        accountPendingDeletion = nil
        Task {
            await TokenManager.shared.removeAccount(accountId: target.accountId)
            self.statusBannerMessage = "Akun \(target.email) dihapus."
            self.nowTick = Date()
        }
    }

    func runParallelRefreshVerification() {
        guard !isRunningParallelTest else { return }
        guard let active = AccountStore.shared.activeAccount else {
            errorMessage = "Belum ada akun Google Drive aktif untuk diuji."
            return
        }

        isRunningParallelTest = true
        errorMessage = nil
        statusBannerMessage = nil

        Task {
            let report = await TokenManager.shared.runParallelRefreshTest(
                accountId: active.accountId,
                concurrency: 10
            )
            self.parallelTestReport = report
            self.isRunningParallelTest = false
            self.nowTick = Date()
        }
    }

    func tokenStatusText(for account: DriveAccount) -> String {
        _ = nowTick
        if account.needsReauth {
            return "Perlu login ulang"
        }
        guard let token = AccountStore.shared.loadToken(for: account.accountId) else {
            return "Token tidak ditemukan di Keychain"
        }
        let remaining = Int(token.remainingSeconds)
        if remaining <= 0 {
            return "Token kedaluwarsa (auto-refresh saat dipakai)"
        }
        let mins = remaining / 60
        let secs = remaining % 60
        if mins > 0 {
            return "Token valid • sisa \(mins) mnt \(secs) dtk"
        }
        return "Token valid • sisa \(secs) dtk"
    }
}
