import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

/// Native iOS OAuth 2.0 PKCE S256 client for Google Drive (PRD §10).
/// Reads `GDriveClientID` from Info.plist, uses `ASWebAuthenticationSession` with ephemeral session,
/// verifies granted `drive.readonly` scope, and fetches Drive `permissionId` profile.
final class OAuthPKCEClient {
    static let shared = OAuthPKCEClient()
    static let requiredScope = "https://www.googleapis.com/auth/drive.readonly"

    private static let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    private static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    private static let aboutEndpoint = "https://www.googleapis.com/drive/v3/about?fields=user(displayName,emailAddress,permissionId,photoLink)"

    private var activeSession: ASWebAuthenticationSession?
    private var activeContextProvider: WebAuthPresentationContextProvider?

    private init() {}

    // MARK: - Client ID & Redirect URI Configuration

    func resolvedClientID() throws -> String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "GDriveClientID") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !raw.contains("$(") else {
            throw OAuthError.missingClientID
        }
        guard raw.hasSuffix(".apps.googleusercontent.com") else {
            throw OAuthError.invalidClientID
        }
        return raw
    }

    func callbackURLScheme(for clientID: String) -> String {
        return clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    func redirectURI(for clientID: String) -> String {
        return "\(callbackURLScheme(for: clientID)):/oauth2redirect"
    }

    // MARK: - Interactive Sign-In Flow

    func signIn() async throws -> (account: DriveAccount, token: OAuthToken) {
        let clientID = try resolvedClientID()
        let scheme = callbackURLScheme(for: clientID)
        let redirect = redirectURI(for: clientID)

        let codeVerifier = try Self.generateRandomBase64URL(byteCount: 32)
        let codeChallenge = Self.sha256Base64URL(codeVerifier)
        let state = try Self.generateRandomBase64URL(byteCount: 24)

        var components = URLComponents(string: Self.authEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.requiredScope),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "select_account consent"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]

        guard let authURL = components.url else {
            throw OAuthError.invalidCallback
        }

        DiagnosticLogger.shared.log(
            .info,
            category: "OAuth",
            "Starting ASWebAuthenticationSession (ephemeral=true, scope=\(Self.requiredScope))"
        )

        let callbackURL = try await startWebAuthSession(authURL: authURL, callbackScheme: scheme)

        guard let callbackComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw OAuthError.invalidCallback
        }
        let queryMap = Dictionary(
            (callbackComponents.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let val = item.value else { return nil }
                return (item.name, val)
            },
            uniquingKeysWith: { _, last in last }
        )

        if let errorParam = queryMap["error"] {
            if errorParam == "access_denied" {
                throw OAuthError.userCancelled
            }
            throw OAuthError.tokenExchangeFailed(errorParam)
        }

        guard let returnedState = queryMap["state"], returnedState == state else {
            throw OAuthError.stateMismatch
        }
        guard let authCode = queryMap["code"], !authCode.isEmpty else {
            throw OAuthError.missingAuthorizationCode
        }

        // 1. Exchange authorization code for tokens
        let token = try await exchangeCodeForToken(
            code: authCode,
            clientID: clientID,
            redirectURI: redirect,
            codeVerifier: codeVerifier
        )

        // 2. Verify required scope was actually granted
        guard token.grantedScopes.contains(Self.requiredScope) else {
            DiagnosticLogger.shared.log(
                .error,
                category: "OAuth",
                "Required scope \(Self.requiredScope) missing in granted scopes: \(token.grantedScopes.joined(separator: ","))"
            )
            throw OAuthError.scopeNotGranted(Self.requiredScope)
        }

        // 3. Fetch Google Drive profile (`permissionId` as unique accountId)
        let profile = try await fetchDriveProfile(accessToken: token.accessToken)

        // 4. Preserve existing refresh token if re-authenticating and Google omitted refresh_token
        let existingToken = AccountStore.shared.loadToken(for: profile.permissionId)
        let finalRefreshToken: String?
        if let newRefresh = token.refreshToken, !newRefresh.isEmpty {
            finalRefreshToken = newRefresh
        } else {
            finalRefreshToken = existingToken?.refreshToken
        }

        let finalToken = OAuthToken(
            accessToken: token.accessToken,
            refreshToken: finalRefreshToken,
            expiresAt: token.expiresAt,
            grantedScopes: token.grantedScopes
        )

        let account = DriveAccount(
            accountId: profile.permissionId,
            email: profile.emailAddress,
            displayName: profile.displayName,
            photoLink: profile.photoLink,
            needsReauth: false,
            addedAt: Date()
        )

        DiagnosticLogger.shared.log(
            .info,
            category: "OAuth",
            "OAuth sign-in succeeded | permissionId=\(account.accountId) email=\(account.email) hasRefreshToken=\(finalRefreshToken != nil)"
        )
        return (account, finalToken)
    }

    // MARK: - ASWebAuthenticationSession Bridge

    @MainActor
    private func startWebAuthSession(authURL: URL, callbackScheme: String) async throws -> URL {
        return try await withCheckedThrowingContinuation { continuation in
            let provider = WebAuthPresentationContextProvider()
            let session = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: callbackScheme
            ) { [weak self] callbackURL, error in
                DispatchQueue.main.async {
                    self?.activeSession = nil
                    self?.activeContextProvider = nil
                }

                if let error = error {
                    let nsErr = error as NSError
                    if nsErr.domain == ASWebAuthenticationSessionErrorDomain,
                       nsErr.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        continuation.resume(throwing: OAuthError.userCancelled)
                    } else {
                        continuation.resume(throwing: OAuthError.networkError(error.localizedDescription))
                    }
                    return
                }

                guard let callbackURL = callbackURL else {
                    continuation.resume(throwing: OAuthError.invalidCallback)
                    return
                }
                continuation.resume(returning: callbackURL)
            }

            // PRD §10: Always show Google account chooser for multi-account login
            session.prefersEphemeralWebBrowserSession = true
            session.presentationContextProvider = provider

            self.activeContextProvider = provider
            self.activeSession = session

            if !session.start() {
                self.activeSession = nil
                self.activeContextProvider = nil
                continuation.resume(throwing: OAuthError.invalidCallback)
            }
        }
    }

    // MARK: - Token Exchange & Profile Fetch

    private struct TokenEndpointResponse: Decodable {
        let access_token: String
        let expires_in: Int
        let refresh_token: String?
        let scope: String?
        let token_type: String?
    }

    private struct TokenErrorResponse: Decodable {
        let error: String?
        let error_description: String?
    }

    private struct AboutResponse: Decodable {
        struct User: Decodable {
            let displayName: String?
            let emailAddress: String?
            let permissionId: String?
            let photoLink: String?
        }
        let user: User?
    }

    private struct DriveProfile {
        let permissionId: String
        let displayName: String
        let emailAddress: String
        let photoLink: String?
    }

    private func exchangeCodeForToken(
        code: String,
        clientID: String,
        redirectURI: String,
        codeVerifier: String
    ) async throws -> OAuthToken {
        var request = URLRequest(url: URL(string: Self.tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20

        let bodyParams: [(String, String)] = [
            ("code", code),
            ("client_id", clientID),
            ("redirect_uri", redirectURI),
            ("code_verifier", codeVerifier),
            ("grant_type", "authorization_code")
        ]
        request.httpBody = Self.formURLEncodedBody(bodyParams)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OAuthError.tokenExchangeFailed("Respons HTTP tidak valid")
        }

        if http.statusCode == 200 {
            let decoded = try JSONDecoder().decode(TokenEndpointResponse.self, from: data)
            let scopes = (decoded.scope ?? "")
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            let expiresAt = Date().addingTimeInterval(TimeInterval(max(60, decoded.expires_in)))
            return OAuthToken(
                accessToken: decoded.access_token,
                refreshToken: decoded.refresh_token,
                expiresAt: expiresAt,
                grantedScopes: scopes
            )
        }

        let errBody = try? JSONDecoder().decode(TokenErrorResponse.self, from: data)
        let detail = errBody?.error_description ?? errBody?.error ?? "HTTP \(http.statusCode)"
        DiagnosticLogger.shared.log(.error, category: "OAuth", "Token exchange HTTP \(http.statusCode): \(detail)")
        throw OAuthError.tokenExchangeFailed(detail)
    }

    private func fetchDriveProfile(accessToken: String) async throws -> DriveProfile {
        var request = URLRequest(url: URL(string: Self.aboutEndpoint)!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OAuthError.profileFetchFailed("Respons HTTP tidak valid")
        }
        guard http.statusCode == 200 else {
            DiagnosticLogger.shared.log(.error, category: "OAuth", "about.get failed HTTP \(http.statusCode)")
            throw OAuthError.profileFetchFailed("HTTP \(http.statusCode)")
        }

        let decoded = try JSONDecoder().decode(AboutResponse.self, from: data)
        guard let user = decoded.user,
              let permissionId = user.permissionId,
              !permissionId.isEmpty else {
            throw OAuthError.profileFetchFailed("permissionId tidak ditemukan pada respons Drive")
        }

        let email = user.emailAddress ?? "unknown@google"
        let displayName = (user.displayName?.isEmpty == false) ? user.displayName! : email
        return DriveProfile(
            permissionId: permissionId,
            displayName: displayName,
            emailAddress: email,
            photoLink: user.photoLink
        )
    }

    // MARK: - PKCE & Form Encoding Helpers

    static func formURLEncodedBody(_ items: [(String, String)]) -> Data? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=/")
        let pairs = items.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }
        return pairs.joined(separator: "&").data(using: .utf8)
    }

    private static func generateRandomBase64URL(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw OAuthError.networkError("SecRandomCopyBytes failed (\(status))")
        }
        return base64URLEncode(Data(bytes))
    }

    private static func sha256Base64URL(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return base64URLEncode(Data(digest))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private final class WebAuthPresentationContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let keyWindow = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) {
            return keyWindow
        }
        if let anyWindow = scenes.first?.windows.first {
            return anyWindow
        }
        return ASPresentationAnchor()
    }
}
