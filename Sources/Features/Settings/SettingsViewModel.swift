import Combine
import Foundation
import UIKit

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var isSigningIn: Bool = false
    @Published var errorMessage: String?
    @Published var statusBannerMessage: String?
    @Published var accountPendingDeletion: DriveAccount?
    @Published private(set) var totalCacheBytes: Int64 = 0
    @Published private(set) var nowTick: Date = Date()

    private var timer: Timer?

    init() {}

    deinit {
        timer?.invalidate()
    }

    var isClientIDConfigured: Bool {
        return (try? OAuthPKCEClient.shared.resolvedClientID()) != nil
    }

    var appVersionDisplay: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "v\(version) (\(build))"
    }

    func onAppear() {
        nowTick = Date()
        startTimerIfNeeded()
        refreshCacheSize()
    }

    func onDisappear() {
        timer?.invalidate()
        timer = nil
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

    func refreshCacheSize() {
        Task {
            async let imgBytes = DriveImagePipeline.shared.diskCacheSizeBytesAsync()
            async let subBytes = ExternalSubtitleManager.shared.diskCacheSizeBytesAsync()
            async let thumbBytes = ContinueThumbCache.shared.diskSizeBytesAsync()
            let total = await imgBytes + subBytes + thumbBytes
            self.totalCacheBytes = total
        }
    }

    func clearAllCaches() {
        DriveImagePipeline.shared.clearAllCaches()
        ExternalSubtitleManager.shared.clearCache()
        ContinueThumbCache.shared.clearAll()
        refreshCacheSize()
        statusBannerMessage = "Cache gambar, thumbnail & subtitle berhasil dibersihkan."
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

    func tokenStatusText(for account: DriveAccount) -> String {
        _ = nowTick
        if account.needsReauth {
            return "Perlu login ulang"
        }
        guard let token = AccountStore.shared.loadToken(for: account.accountId) else {
            return "Token tidak ditemukan"
        }
        let remaining = Int(token.remainingSeconds)
        if remaining <= 0 {
            return "Siap perbarui otomatis"
        }
        let mins = remaining / 60
        if mins > 0 {
            return "Aktif • refresh otomatis dalam \(mins) mnt"
        }
        return "Aktif • refresh otomatis sebentar lagi"
    }

    func exportLogsViaShareSheet() {
        DiagnosticLogger.shared.log(.info, category: "Settings", "User requested log export via Share Sheet")
        guard let fileURL = DiagnosticLogger.shared.exportLogBundleURL() else {
            errorMessage = "Gagal menyiapkan file ekspor log."
            return
        }
        guard let presenter = Self.topViewController() else {
            errorMessage = "Tidak dapat membuka Share Sheet saat ini."
            return
        }
        let activityVC = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        presenter.present(activityVC, animated: true)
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
