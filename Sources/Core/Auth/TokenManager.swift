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

    private var inFlightRefreshes: [String: Task<OAuthToken, Error>] = [:]
    private var refreshHTTPCountByAccount: [String: Int] = [:]

    private init() {}

    // MARK: - Public API

    func validAccessToken(for accountId: String, forceRefresh: Bool = false) async throws -> String {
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

    /// Best-effort revoke at Google + delete Keychain token + remove account from AccountStore.
    func removeAccount(accountId: String) async {
        inFlightRefreshes[accountId]?.cancel()
        inFlightRefreshes.removeValue(forKey: accountId)

        let tokenToRevoke: String?
        if let existing = AccountStore.shared.loadToken(for: accountId) {
            tokenToRevoke = existing.refreshToken ?? existing.accessToken
        } else {
            tokenToRevoke = nil
        }

        if let rawToken = tokenToRevoke, !rawToken.isEmpty {
            await bestEffortRevoke(token: rawToken, accountId: accountId)
        }

        AccountStore.shared.deleteAccountLocally(accountId: accountId)
    }

    /// M1 exit criteria test: forces active account's token expired and fires `concurrency` (default 10)
    /// parallel `validAccessToken` calls, verifying exactly 1 HTTP refresh request is sent.
    func runParallelRefreshTest(accountId: String, concurrency: Int = 10) async -> ParallelRefreshTestReport {
        let startTime = Date()
        let email = AccountStore.shared.account(for: accountId)?.email ?? accountId

        guard AccountStore.shared.forceExpireTokenForTest(accountId: accountId) else {
            return ParallelRefreshTestReport(
                accountId: accountId,
                accountEmail: email,
                requestCount: concurrency,
                succeededCount: 0,
                failedCount: concurrency,
                actualRefreshHTTPCount: 0,
                uniqueAccessTokenCount: 0,
                durationMs: 0,
                errorSummary: "Token untuk akun ini tidak ditemukan di Keychain.",
                testedAt: Date()
            )
        }

        let beforeCount = refreshHTTPCountByAccount[accountId] ?? 0
        DiagnosticLogger.shared.log(
            .info,
            category: "TokenManager",
            "Starting M1 single-flight test: \(concurrency) parallel requests with forced-expired token (account=\(accountId))"
        )

        var tokens: [String] = []
        var errors: [String] = []

        await withTaskGroup(of: Result<String, Error>.self) { group in
            for _ in 0..<concurrency {
                group.addTask {
                    do {
                        let tok = try await TokenManager.shared.validAccessToken(for: accountId)
                        return .success(tok)
                    } catch {
                        return .failure(error)
                    }
                }
            }

            for await result in group {
                switch result {
                case .success(let tok):
                    tokens.append(tok)
                case .failure(let err):
                    errors.append(err.localizedDescription)
                }
            }
        }

        let afterCount = refreshHTTPCountByAccount[accountId] ?? 0
        let actualHTTP = afterCount - beforeCount
        let uniqueCount = Set(tokens).count
        let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)

        let report = ParallelRefreshTestReport(
            accountId: accountId,
            accountEmail: email,
            requestCount: concurrency,
            succeededCount: tokens.count,
            failedCount: errors.count,
            actualRefreshHTTPCount: actualHTTP,
            uniqueAccessTokenCount: uniqueCount,
            durationMs: durationMs,
            errorSummary: errors.first,
            testedAt: Date()
        )

        DiagnosticLogger.shared.log(
            report.passedSingleFlight ? .info : .warning,
            category: "TokenManager",
            "M1 single-flight test result: ok=\(report.succeededCount)/\(concurrency) httpRefresh=\(actualHTTP) uniqueTokens=\(uniqueCount) duration=\(durationMs)ms err=\(report.errorSummary ?? "none")"
        )
        return report
    }

    // MARK: - Single-Flight Refresh Core

    private func performSingleFlightRefresh(accountId: String, currentToken: OAuthToken) async throws -> OAuthToken {
        if let existingTask = inFlightRefreshes[accountId] {
            return try await existingTask.value
        }

        guard let refreshToken = currentToken.refreshToken, !refreshToken.isEmpty else {
            AccountStore.shared.markNeedsReauth(accountId: accountId, needsReauth: true)
            throw OAuthError.missingRefreshToken
        }

        let clientID = try OAuthPKCEClient.shared.resolvedClientID()
        refreshHTTPCountByAccount[accountId, default: 0] += 1
        let callIndex = refreshHTTPCountByAccount[accountId] ?? 1

        DiagnosticLogger.shared.log(
            .info,
            category: "TokenManager",
            "Dispatching single-flight HTTP token refresh #\(callIndex) for account=\(accountId)"
        )

        let task = Task<OAuthToken, Error> {
            return try await Self.executeRefreshHTTP(
                clientID: clientID,
                refreshToken: refreshToken,
                existingToken: currentToken,
                accountId: accountId
            )
        }

        inFlightRefreshes[accountId] = task
        defer {
            inFlightRefreshes.removeValue(forKey: accountId)
        }

        do {
            let newToken = try await task.value
            AccountStore.shared.saveToken(newToken, for: accountId)
            AccountStore.shared.markNeedsReauth(accountId: accountId, needsReauth: false)
            return newToken
        } catch let err as OAuthError {
            if case .invalidGrant = err {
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
/// directly with OAuth multi-account tokens (plus optional 401 simulation for testing).
final class AccountDriveTokenProvider: DriveTokenProvider {
    let accountId: String
    private let lock = NSLock()
    private var simulateCorruptToken: Bool = false
    private var activeTasks: [UUID: Task<Void, Never>] = [:]

    init(accountId: String) {
        self.accountId = accountId
    }

    var isSimulatingCorruptToken: Bool {
        lock.lock()
        defer { lock.unlock() }
        return simulateCorruptToken
    }

    func setSimulateCorruptToken(_ corrupt: Bool) {
        lock.lock()
        simulateCorruptToken = corrupt
        lock.unlock()
    }

    func currentAccessToken() -> String? {
        lock.lock()
        let corrupt = simulateCorruptToken
        lock.unlock()
        if corrupt {
            return "invalid_oauth_token_for_401_test"
        }
        return AccountStore.shared.loadToken(for: accountId)?.accessToken
    }

    func refreshAccessToken(
        failedToken: String?,
        timeoutSeconds: TimeInterval,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let taskId = UUID()
        let accId = accountId
        let task = Task { [weak self] in
            defer {
                self?.removeTask(id: taskId)
            }
            do {
                let freshToken = try await TokenManager.shared.refreshAfterUnauthorized(
                    accountId: accId,
                    failedToken: failedToken
                )
                self?.setSimulateCorruptToken(false)
                completion(.success(freshToken))
            } catch let err as OAuthError {
                if case .invalidGrant = err {
                    completion(.failure(DriveTokenError.invalidGrant))
                } else {
                    completion(.failure(err))
                }
            } catch is CancellationError {
                completion(.failure(DriveTokenError.cancelled))
            } catch {
                completion(.failure(error))
            }
        }

        lock.lock()
        activeTasks[taskId] = task
        lock.unlock()
    }

    func cancelPendingRefresh() {
        lock.lock()
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        lock.unlock()
        for t in tasks {
            t.cancel()
        }
    }

    private func removeTask(id: UUID) {
        lock.lock()
        activeTasks.removeValue(forKey: id)
        lock.unlock()
    }
}
