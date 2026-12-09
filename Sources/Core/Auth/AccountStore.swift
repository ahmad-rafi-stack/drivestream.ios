import Combine
import Foundation

/// Persists linked DriveAccount metadata & activeAccountId atomically in Application Support,
/// and stores each account's OAuthToken securely in KeychainStore.
final class AccountStore: ObservableObject {
    static let shared = AccountStore()

    @Published private(set) var accounts: [DriveAccount] = []
    @Published private(set) var activeAccountId: String?

    private struct PersistedAccountsPayload: Codable {
        var accounts: [DriveAccount]
        var activeAccountId: String?
    }

    private let lock = NSLock()
    private var accountsBacking: [DriveAccount] = []
    private var activeAccountIdBacking: String?
    private var hadCorruptLoad = false
    private let fileManager = FileManager.default
    private let accountsFileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    // In-memory token mirror for fast non-blocking reads by DriveByteSource
    private var tokenCache: [String: OAuthToken] = [:]

    private init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let authDir = appSupport.appendingPathComponent("Auth", isDirectory: true)
        try? fileManager.createDirectory(at: authDir, withIntermediateDirectories: true)
        accountsFileURL = authDir.appendingPathComponent("accounts.json")

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        loadFromDisk()
    }

    var activeAccount: DriveAccount? {
        lock.lock()
        let currentAccounts = accountsBacking
        let activeId = activeAccountIdBacking
        lock.unlock()
        if let activeId = activeId, let match = currentAccounts.first(where: { $0.accountId == activeId }) {
            return match
        }
        return currentAccounts.first
    }

    func account(for accountId: String) -> DriveAccount? {
        lock.lock()
        defer { lock.unlock() }
        return accountsBacking.first(where: { $0.accountId == accountId })
    }

    func upsertAccount(_ account: DriveAccount, token: OAuthToken, makeActive: Bool = true) {
        lock.lock()
        var updatedList = accountsBacking
        if let idx = updatedList.firstIndex(where: { $0.accountId == account.accountId }) {
            let originalAddedAt = updatedList[idx].addedAt
            updatedList[idx] = DriveAccount(
                accountId: account.accountId,
                email: account.email,
                displayName: account.displayName,
                photoLink: account.photoLink,
                needsReauth: account.needsReauth,
                addedAt: originalAddedAt
            )
        } else {
            updatedList.append(account)
        }

        let nextActiveId = makeActive ? account.accountId : (activeAccountIdBacking ?? account.accountId)
        accountsBacking = updatedList
        activeAccountIdBacking = nextActiveId
        hadCorruptLoad = false
        saveMetadataLocked(accounts: updatedList, activeAccountId: nextActiveId)
        lock.unlock()

        saveToken(token, for: account.accountId)
        publish(accounts: updatedList, activeAccountId: nextActiveId)
        DiagnosticLogger.shared.log(
            .info,
            category: "AccountStore",
            "Upserted account id=\(account.accountId) email=\(account.email) total=\(updatedList.count)"
        )
    }

    func setActiveAccount(accountId: String) {
        lock.lock()
        guard accountsBacking.contains(where: { $0.accountId == accountId }) else {
            lock.unlock()
            return
        }
        activeAccountIdBacking = accountId
        let currentList = accountsBacking
        saveMetadataLocked(accounts: currentList, activeAccountId: accountId)
        lock.unlock()

        publish(accounts: currentList, activeAccountId: accountId)
        DiagnosticLogger.shared.log(.info, category: "AccountStore", "Active account switched to \(accountId)")
    }

    func markNeedsReauth(accountId: String, needsReauth: Bool) {
        lock.lock()
        var updatedList = accountsBacking
        guard let idx = updatedList.firstIndex(where: { $0.accountId == accountId }) else {
            lock.unlock()
            return
        }
        updatedList[idx].needsReauth = needsReauth
        accountsBacking = updatedList
        let currentActive = activeAccountIdBacking
        saveMetadataLocked(accounts: updatedList, activeAccountId: currentActive)
        lock.unlock()

        publish(accounts: updatedList, activeAccountId: currentActive)
        DiagnosticLogger.shared.log(
            needsReauth ? .warning : .info,
            category: "AccountStore",
            "Account \(accountId) needsReauth=\(needsReauth)"
        )
    }

    func deleteAccountLocally(accountId: String) {
        lock.lock()
        tokenCache.removeValue(forKey: accountId)
        var updatedList = accountsBacking
        let prevCount = updatedList.count
        updatedList.removeAll(where: { $0.accountId == accountId })
        let nextActive: String?
        if activeAccountIdBacking == accountId {
            nextActive = updatedList.first?.accountId
        } else {
            nextActive = activeAccountIdBacking
        }
        accountsBacking = updatedList
        activeAccountIdBacking = nextActive
        if prevCount != updatedList.count && !(hadCorruptLoad && updatedList.isEmpty) {
            saveMetadataLocked(accounts: updatedList, activeAccountId: nextActive)
        }
        lock.unlock()

        _ = KeychainStore.shared.delete(account: Self.tokenKeychainAccount(for: accountId))

        publish(accounts: updatedList, activeAccountId: nextActive)
        DiagnosticLogger.shared.log(.info, category: "AccountStore", "Deleted account \(accountId) locally (remaining=\(updatedList.count))")
    }

    // MARK: - Keychain Token Storage

    func saveToken(_ token: OAuthToken, for accountId: String) {
        lock.lock()
        guard accountsBacking.contains(where: { $0.accountId == accountId }) else {
            lock.unlock()
            DiagnosticLogger.shared.log(.warning, category: "AccountStore", "Skipped saveToken for deleted account \(accountId)")
            return
        }
        tokenCache[accountId] = token
        lock.unlock()

        guard let data = try? encoder.encode(token) else { return }
        let res = KeychainStore.shared.write(data: data, account: Self.tokenKeychainAccount(for: accountId))
        if !res.isSuccess {
            DiagnosticLogger.shared.log(
                .error,
                category: "AccountStore",
                "Failed saving token to Keychain for \(accountId): OSStatus=\(res.status)"
            )
        }
    }

    func loadToken(for accountId: String) -> OAuthToken? {
        lock.lock()
        if let cached = tokenCache[accountId] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let res = KeychainStore.shared.readData(account: Self.tokenKeychainAccount(for: accountId))
        guard res.isSuccess, let data = res.value,
              let decoded = try? decoder.decode(OAuthToken.self, from: data) else {
            return nil
        }

        lock.lock()
        tokenCache[accountId] = decoded
        lock.unlock()
        return decoded
    }

    static func tokenKeychainAccount(for accountId: String) -> String {
        return "oauth.token.\(accountId)"
    }

    // MARK: - Private Helpers

    private func loadFromDisk() {
        guard fileManager.fileExists(atPath: accountsFileURL.path) else { return }
        let payload: PersistedAccountsPayload
        do {
            let data = try Data(contentsOf: accountsFileURL)
            payload = try decoder.decode(PersistedAccountsPayload.self, from: data)
        } catch {
            lock.lock()
            hadCorruptLoad = true
            lock.unlock()
            JSONPersistenceGuard.backupCorruptFile(
                at: accountsFileURL,
                category: "AccountStore",
                reason: error.localizedDescription
            )
            return
        }

        lock.lock()
        accountsBacking = payload.accounts
        activeAccountIdBacking = payload.activeAccountId ?? payload.accounts.first?.accountId
        let loadedAccounts = accountsBacking
        let loadedActiveId = activeAccountIdBacking
        lock.unlock()

        publish(accounts: loadedAccounts, activeAccountId: loadedActiveId)

        // Warm token cache from Keychain
        for acc in payload.accounts {
            _ = loadToken(for: acc.accountId)
        }
    }

    private func saveMetadataLocked(accounts: [DriveAccount], activeAccountId: String?) {
        let payload = PersistedAccountsPayload(accounts: accounts, activeAccountId: activeAccountId)
        if let data = try? encoder.encode(payload) {
            try? data.write(to: accountsFileURL, options: .atomic)
        }
    }

    private func publish(accounts: [DriveAccount], activeAccountId: String?) {
        let apply = {
            self.accounts = accounts
            self.activeAccountId = activeAccountId
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}
