import Foundation

/// Thread-safe OAuth token manager backed by Swift `actor` (PRD §10 & §16 M1).
/// - Single-flight refresh per `accountId` (N parallel expired requests -> 1 HTTP refresh call)
/// - Proactive refresh when remaining token lifetime < 180 seconds
/// - Never overwrites existing `refresh_token` when Google omits `refresh_token` in refresh response
/// - Marks `needsReauth = true` on `invalid_grant` without retry loops
actor TokenManager {
    static let shared = TokenManager()

    private static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    private static let revokeEndpoint = "https://oauth2.googleapis.com/revoke"
    private static let proactiveRefreshThreshold: TimeInterval = 180.0

    private var inFlightRefreshes: [String: (id: UUID, task: Task<OAuthToken, Error>)] = [:]
    private var deletingAccountIds: Set<String> = []

    private init() {}

    // MARK: - Public API

    func validAccessToken(for accountId: String, forceRefresh: Bool = false) async throws -> String {
        guard !deletingAccountIds.contains(accountId) else {
            throw CancellationError()
        }
        if let account = AccountStore.shared.account(for: accountId), account.needsReauth {
            throw OAuthError.invalidGrant
        }

        guard let existing = AccountStore.shared.loadToken(for: accountId) else {
            throw OAuthError.missingRefreshToken
        }

        if !forceRefresh && existing.remainingSeconds >= Self.proactiveRefreshThreshold {
            return existing.accessToken
        }

        let refreshed = try await performSingleFlightRefresh(accountId: accountId, currentToken: existing)
        return refreshed.accessToken
    }

    /// Called by `AccountDriveTokenProvider` when `DriveByteSource` receives HTTP 401.
    /// Avoids redundant refresh if another request already refreshed to a different valid token.
    func refreshAfterUnauthorized(accountId: String, failedToken: String?) async throws -> String {
        guard !deletingAccountIds.contains(accountId) else {
            throw CancellationError()
        }
        if let account = AccountStore.shared.account(for: accountId), account.needsReauth {
            throw OAuthError.invalidGrant
        }

        guard let existing = AccountStore.shared.loadToken(for: accountId) else {
            throw OAuthError.missingRefreshToken
        }

        if let failed = failedToken,
           !failed.isEmpty,
           existing.accessToken != failed,
           existing.remainingSeconds >= Self.proactiveRefreshThreshold {
            return existing.accessToken
        }

        let refreshed = try await performSingleFlightRefresh(accountId: accountId, currentToken: existing)
        return refreshed.accessToken
    }

    /// Delete local account & token FIRST (preventing actor-reentrancy token resurrection),
    /// then perform best-effort revoke at Google.
    func removeAccount(accountId: String) async {
        deletingAccountIds.insert(accountId)
        defer {
            deletingAccountIds.remove(accountId)
        }

        let tokenToRevoke: String?
        if let existing = AccountStore.shared.loadToken(for: accountId) {
            tokenToRevoke = existing.refreshToken ?? existing.accessToken
        } else {
            tokenToRevoke = nil
        }

        inFlightRefreshes[accountId]?.task.cancel()
        inFlightRefreshes.removeValue(forKey: accountId)

        let deletedFileIds = ActiveSessionStore.shared.watchRecords(for: accountId).map { $0.fileId }
        AccountStore.shared.deleteAccountLocally(accountId: accountId)
        ActiveSessionStore.shared.removeAllData(forAccountId: accountId, sync: true)
        HiddenFoldersStore.shared.removeAll(forAccountId: accountId)
        FolderTrackPreferencesStore.shared.removeAll(forAccountId: accountId)
        ContinueThumbCache.shared.removeAll(forAccountId: accountId, legacyFileIds: deletedFileIds)
        DriveImagePipeline.shared.clearCaches(forAccountId: accountId)
        ExternalSubtitleManager.shared.clearCache(forAccountId: accountId)
        await MainActor.run {
            OfflineDownloadManager.shared.cancelActiveDownloads(forAccountId: accountId)
        }

        if let rawToken = tokenToRevoke, !rawToken.isEmpty {
            await bestEffortRevoke(token: rawToken, accountId: accountId)
        }

        inFlightRefreshes[accountId]?.task.cancel()
        inFlightRefreshes.removeValue(forKey: accountId)
    }

    // MARK: - Single-Flight Refresh Core

    private func performSingleFlightRefresh(accountId: String, currentToken: OAuthToken) async throws -> OAuthToken {
        guard !deletingAccountIds.contains(accountId) else {
            throw CancellationError()
        }
        if let existingEntry = inFlightRefreshes[accountId] {
            let token = try await existingEntry.task.value
            try Task.checkCancellation()
            guard !deletingAccountIds.contains(accountId),
                  AccountStore.shared.account(for: accountId) != nil else {
                throw CancellationError()
            }
            return token
        }

        guard let refreshToken = currentToken.refreshToken, !refreshToken.isEmpty else {
            AccountStore.shared.markNeedsReauth(accountId: accountId, needsReauth: true)
            throw OAuthError.missingRefreshToken
        }

        let clientID = try OAuthPKCEClient.shared.resolvedClientID()
        DiagnosticLogger.shared.log(
            .info,
            category: "TokenManager",
            "Dispatching single-flight HTTP token refresh for account=\(accountId)"
        )

        let refreshId = UUID()
        let task = Task<OAuthToken, Error> {
            return try await Self.executeRefreshHTTP(
                clientID: clientID,
                refreshToken: refreshToken,
                existingToken: currentToken,
                accountId: accountId
            )
        }

        inFlightRefreshes[accountId] = (id: refreshId, task: task)
        defer {
            if inFlightRefreshes[accountId]?.id == refreshId {
                inFlightRefreshes.removeValue(forKey: accountId)
            }
        }

        do {
            let newToken = try await task.value
            try Task.checkCancellation()
            guard !deletingAccountIds.contains(accountId),
                  AccountStore.shared.account(for: accountId) != nil else {
                throw CancellationError()
            }
            AccountStore.shared.saveToken(newToken, for: accountId)
            AccountStore.shared.markNeedsReauth(accountId: accountId, needsReauth: false)
            return newToken
        } catch let err as OAuthError {
            if case .invalidGrant = err,
               !deletingAccountIds.contains(accountId),
               AccountStore.shared.account(for: accountId) != nil {
                AccountStore.shared.markNeedsReauth(accountId: accountId, needsReauth: true)
            }
            throw err
        } catch {
            throw error
        }
    }

    private struct RefreshResponse: Decodable {
        let access_token: String
        let expires_in: Int
        let refresh_token: String?
        let scope: String?
    }

    private struct RefreshErrorResponse: Decodable {
        let error: String?
        let error_description: String?
    }

    private static func executeRefreshHTTP(
        clientID: String,
        refreshToken: String,
        existingToken: OAuthToken,
        accountId: String
    ) async throws -> OAuthToken {
        var request = URLRequest(url: URL(string: Self.tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20

        request.httpBody = OAuthPKCEClient.formURLEncodedBody([
            ("client_id", clientID),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token")
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw OAuthError.networkError("Respons refresh token tidak valid")
        }

        if http.statusCode == 200 {
            let decoded = try JSONDecoder().decode(RefreshResponse.self, from: data)
            // PRD §10: Never overwrite existing refresh_token if Google omits refresh_token in response
            let preservedRefreshToken: String
            if let returnedRefresh = decoded.refresh_token, !returnedRefresh.isEmpty {
                preservedRefreshToken = returnedRefresh
            } else {
                preservedRefreshToken = refreshToken
            }

            let scopes: [String]
            if let scopeStr = decoded.scope, !scopeStr.isEmpty {
                scopes = scopeStr.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            } else {
                scopes = existingToken.grantedScopes
            }

            let expiresAt = Date().addingTimeInterval(TimeInterval(max(60, decoded.expires_in)))
            DiagnosticLogger.shared.log(
                .info,
                category: "TokenManager",
                "Token refresh succeeded for account=\(accountId) expiresIn=\(decoded.expires_in)s"
            )
            return OAuthToken(
                accessToken: decoded.access_token,
                refreshToken: preservedRefreshToken,
                expiresAt: expiresAt,
                grantedScopes: scopes
            )
        }

        let errBody = try? JSONDecoder().decode(RefreshErrorResponse.self, from: data)
        if errBody?.error == "invalid_grant" {
            DiagnosticLogger.shared.log(
                .error,
                category: "TokenManager",
                "Token refresh returned invalid_grant for account=\(accountId) -> marking needsReauth"
            )
            throw OAuthError.invalidGrant
        }

        let detail = errBody?.error_description ?? errBody?.error ?? "HTTP \(http.statusCode)"
        DiagnosticLogger.shared.log(
            .error,
            category: "TokenManager",
            "Token refresh failed HTTP \(http.statusCode) for account=\(accountId): \(detail)"
        )
        if http.statusCode == 429 || (500...599).contains(http.statusCode) {
            throw OAuthError.networkError("HTTP \(http.statusCode): \(detail)")
        }
        throw OAuthError.tokenExchangeFailed(detail)
    }

    private func bestEffortRevoke(token: String, accountId: String) async {
        var request = URLRequest(url: URL(string: Self.revokeEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 8
        request.httpBody = OAuthPKCEClient.formURLEncodedBody([("token", token)])

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            DiagnosticLogger.shared.log(.info, category: "TokenManager", "Best-effort revoke for \(accountId) returned HTTP \(code)")
        } catch {
            DiagnosticLogger.shared.log(.warning, category: "TokenManager", "Best-effort revoke failed for \(accountId): \(error.localizedDescription)")
        }
    }
}

/// Bridges Swift `actor TokenManager` to `DriveTokenProvider` so `DriveByteSource` can stream
/// directly with OAuth multi-account tokens.
final class AccountDriveTokenProvider: DriveTokenProvider {
    private final class PendingRefresh {
        var task: Task<Void, Never>?
        var completion: ((Result<String, Error>) -> Void)?

        init(completion: @escaping (Result<String, Error>) -> Void) {
            self.completion = completion
        }
    }

    let accountId: String
    private let lock = NSLock()
    private var activeRefreshes: [UUID: PendingRefresh] = [:]

    init(accountId: String) {
        self.accountId = accountId
    }

    func currentAccessToken() -> String? {
        return AccountStore.shared.loadToken(for: accountId)?.accessToken
    }

    func refreshAccessToken(
        failedToken: String?,
        timeoutSeconds: TimeInterval,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let taskId = UUID()
        let accId = accountId
        let entry = PendingRefresh(completion: completion)

        lock.lock()
        activeRefreshes[taskId] = entry
        lock.unlock()

        let task = Task { [weak self] in
            do {
                let freshToken = try await TokenManager.shared.refreshAfterUnauthorized(
                    accountId: accId,
                    failedToken: failedToken
                )
                self?.finishRefresh(id: taskId, result: .success(freshToken))
            } catch let err as OAuthError {
                if case .invalidGrant = err {
                    self?.finishRefresh(id: taskId, result: .failure(DriveTokenError.invalidGrant))
                } else {
                    self?.finishRefresh(id: taskId, result: .failure(err))
                }
            } catch is CancellationError {
                self?.finishRefresh(id: taskId, result: .failure(DriveTokenError.cancelled))
            } catch {
                self?.finishRefresh(id: taskId, result: .failure(error))
            }
        }

        lock.lock()
        if activeRefreshes[taskId] != nil {
            entry.task = task
            lock.unlock()
        } else {
            lock.unlock()
            task.cancel()
        }
    }

    func cancelPendingRefresh() {
        lock.lock()
        let entries = Array(activeRefreshes.values)
        activeRefreshes.removeAll()
        var completions: [(Result<String, Error>) -> Void] = []
        for entry in entries {
            if let cb = entry.completion {
                entry.completion = nil
                completions.append(cb)
            }
        }
        lock.unlock()

        for entry in entries {
            entry.task?.cancel()
        }
        for cb in completions {
            cb(.failure(DriveTokenError.cancelled))
        }
    }

    private func finishRefresh(id: UUID, result: Result<String, Error>) {
        lock.lock()
        let entry = activeRefreshes.removeValue(forKey: id)
        let cb = entry?.completion
        entry?.completion = nil
        lock.unlock()
        cb?(result)
    }
}
