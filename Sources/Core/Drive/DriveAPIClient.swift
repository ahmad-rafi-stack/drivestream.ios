import Foundation

/// Google Drive v3 API client backed by `TokenManager` (PRD §10).
/// Supports full pagination (> 1000 items), shortcut resolution, prefix search (`name contains`),
/// sorting with client-side size fallback, thumbnailLink refresh, and temp-file media downloads.
final class DriveAPIClient {
    static let shared = DriveAPIClient()

    private static let filesEndpoint = "https://www.googleapis.com/drive/v3/files"
    private static let listFields = "nextPageToken,files(id,name,mimeType,size,modifiedTime,thumbnailLink,parents,shortcutDetails(targetId,targetMimeType),videoMediaMetadata(width,height,durationMillis))"
    private static let singleFileFields = "id,name,mimeType,size,modifiedTime,thumbnailLink,parents,shortcutDetails(targetId,targetMimeType),videoMediaMetadata(width,height,durationMillis)"

    private let session: URLSession
    private let isoFormatterWithFrac: ISO8601DateFormatter
    private let isoFormatterBasic: ISO8601DateFormatter

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        session = URLSession(configuration: config)

        isoFormatterWithFrac = ISO8601DateFormatter()
        isoFormatterWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        isoFormatterBasic = ISO8601DateFormatter()
        isoFormatterBasic.formatOptions = [.withInternetDateTime]
    }

    // MARK: - Folder Listing & Search

    func listFolder(
        accountId: String,
        folderId: String,
        sort: DriveSortOption = .nameNatural,
        pageSize: Int = 200,
        pageToken: String? = nil
    ) async throws -> DriveListPage {
        let escapedFolder = Self.escapeQueryValue(folderId)
        let query = "'\(escapedFolder)' in parents and trashed=false"
        return try await queryFiles(
            accountId: accountId,
            query: query,
            orderBy: sort.apiOrderBy,
            pageSize: pageSize,
            pageToken: pageToken
        )
    }

    func search(
        accountId: String,
        keyword: String,
        scopeFolderId: String? = nil,
        sort: DriveSortOption = .nameNatural,
        pageSize: Int = 200,
        pageToken: String? = nil
    ) async throws -> DriveListPage {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let escaped = Self.escapeQueryValue(trimmed)
        var parts = ["name contains '\(escaped)'", "trashed=false"]
        if let folderId = scopeFolderId, !folderId.isEmpty {
            let escapedFolder = Self.escapeQueryValue(folderId)
            parts.insert("'\(escapedFolder)' in parents", at: 0)
        }
        return try await queryFiles(
            accountId: accountId,
            query: parts.joined(separator: " and "),
            orderBy: sort.apiOrderBy,
            pageSize: pageSize,
            pageToken: pageToken
        )
    }

    /// Fetches fresh `thumbnailLink` when a cached thumbnail URL expires (403/404).
    func refreshThumbnailLink(accountId: String, fileId: String) async throws -> String? {
        var components = URLComponents(string: "\(Self.filesEndpoint)/\(fileId)")
        components?.queryItems = [
            URLQueryItem(name: "fields", value: "thumbnailLink"),
            URLQueryItem(name: "supportsAllDrives", value: "true")
        ]
        guard let url = components?.url else { throw DriveAPIError.invalidURL }
        let data = try await performAuthorizedGET(accountId: accountId, url: url)
        let decoded = try JSONDecoder().decode(ThumbnailOnlyDTO.self, from: data)
        return decoded.thumbnailLink
    }

    /// Fetches target metadata for a shortcut if needed.
    func fetchFileMetadata(accountId: String, fileId: String) async throws -> DriveItem {
        var components = URLComponents(string: "\(Self.filesEndpoint)/\(fileId)")
        components?.queryItems = [
            URLQueryItem(name: "fields", value: Self.singleFileFields),
            URLQueryItem(name: "supportsAllDrives", value: "true")
        ]
        guard let url = components?.url else { throw DriveAPIError.invalidURL }
        let data = try await performAuthorizedGET(accountId: accountId, url: url)
        let dto = try JSONDecoder().decode(DriveFileDTO.self, from: data)
        return mapDTO(dto)
    }

    /// Streams raw file content directly to a temporary disk file (never holds full image Data in RAM).
    func downloadFileToTempURL(accountId: String, fileId: String, destinationURL: URL) async throws {
        var components = URLComponents(string: "\(Self.filesEndpoint)/\(fileId)")
        components?.queryItems = [
            URLQueryItem(name: "alt", value: "media"),
            URLQueryItem(name: "supportsAllDrives", value: "true")
        ]
        guard let url = components?.url else { throw DriveAPIError.invalidURL }

        let backoff: [UInt64] = [1_000_000_000, 2_000_000_000, 4_000_000_000]
        var authRetried = false

        for attempt in 0...backoff.count {
            try Task.checkCancellation()
            let token = try await fetchValidToken(accountId: accountId)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let (tempFileURL, response) = try await session.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: tempFileURL)
                throw DriveAPIError.network("Respons download tidak valid")
            }

            if http.statusCode == 200 {
                let fm = FileManager.default
                if fm.fileExists(atPath: destinationURL.path) {
                    try? fm.removeItem(at: destinationURL)
                }
                try fm.moveItem(at: tempFileURL, to: destinationURL)
                return
            }

            try? FileManager.default.removeItem(at: tempFileURL)

            if http.statusCode == 401 && !authRetried {
                authRetried = true
                _ = try await refreshAfter401(accountId: accountId, failedToken: token)
                continue
            }

            if (http.statusCode == 429 || (500...599).contains(http.statusCode)) && attempt < backoff.count {
                try await Task.sleep(nanoseconds: backoff[attempt])
                continue
            }

            throw mapHTTPStatusError(statusCode: http.statusCode, data: Data())
        }

        throw DriveAPIError.network("Gagal mengunduh file setelah beberapa percobaan.")
    }

    // MARK: - Internal Query & Authorized HTTP

    private func queryFiles(
        accountId: String,
        query: String,
        orderBy: String,
        pageSize: Int,
        pageToken: String?
    ) async throws -> DriveListPage {
        var components = URLComponents(string: Self.filesEndpoint)
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "orderBy", value: orderBy),
            URLQueryItem(name: "pageSize", value: String(max(1, min(1000, pageSize)))),
            URLQueryItem(name: "fields", value: Self.listFields),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "includeItemsFromAllDrives", value: "true")
        ]
        if let pageToken = pageToken, !pageToken.isEmpty {
            items.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components?.queryItems = items

        guard let url = components?.url else {
            throw DriveAPIError.invalidURL
        }

        let data = try await performAuthorizedGET(accountId: accountId, url: url)
        do {
            let decoded = try JSONDecoder().decode(DriveListResponseDTO.self, from: data)
            let rawList = decoded.files ?? []
            var mapped: [DriveItem] = []
            var skippedCount = 0
            for entry in rawList {
                if let dto = entry.value {
                    mapped.append(mapDTO(dto))
                } else {
                    skippedCount += 1
                }
            }
            if skippedCount > 0 {
                DiagnosticLogger.shared.log(
                    .warning,
                    category: "DriveAPI",
                    "Skipped \(skippedCount) malformed Drive item(s) while decoding folder listing"
                )
            }
            return DriveListPage(items: mapped, nextPageToken: decoded.nextPageToken)
        } catch {
            throw DriveAPIError.decodingFailed(error.localizedDescription)
        }
    }

    private func performAuthorizedGET(accountId: String, url: URL) async throws -> Data {
        let backoff: [UInt64] = [1_000_000_000, 2_000_000_000, 4_000_000_000]
        var authRetried = false

        for attempt in 0...backoff.count {
            try Task.checkCancellation()
            let token = try await fetchValidToken(accountId: accountId)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    throw CancellationError()
                }
                if attempt < backoff.count {
                    try await Task.sleep(nanoseconds: backoff[attempt])
                    continue
                }
                throw DriveAPIError.network(error.localizedDescription)
            }

            guard let http = response as? HTTPURLResponse else {
                throw DriveAPIError.network("Respons HTTP tidak valid")
            }

            if http.statusCode == 200 {
                return data
            }

            if http.statusCode == 401 && !authRetried {
                authRetried = true
                _ = try await refreshAfter401(accountId: accountId, failedToken: token)
                continue
            }

            let reason = Self.parseErrorReason(from: data)
            let isRetryable403 = (http.statusCode == 403 && (reason == "rateLimitExceeded" || reason == "userRateLimitExceeded"))
            if (isRetryable403 || http.statusCode == 429 || (500...599).contains(http.statusCode)) && attempt < backoff.count {
                let jitter = UInt64.random(in: 0...300_000_000)
                try await Task.sleep(nanoseconds: backoff[attempt] + jitter)
                continue
            }

            throw mapHTTPStatusError(statusCode: http.statusCode, data: data)
        }

        throw DriveAPIError.network("Permintaan gagal setelah beberapa percobaan.")
    }

    private func fetchValidToken(accountId: String) async throws -> String {
        do {
            return try await TokenManager.shared.validAccessToken(for: accountId)
        } catch let err as OAuthError {
            if case .invalidGrant = err {
                throw DriveAPIError.needsReauth
            }
            if case .missingRefreshToken = err {
                throw DriveAPIError.needsReauth
            }
            throw DriveAPIError.network(err.localizedDescription)
        }
    }

    private func refreshAfter401(accountId: String, failedToken: String) async throws -> String {
        do {
            return try await TokenManager.shared.refreshAfterUnauthorized(
                accountId: accountId,
                failedToken: failedToken
            )
        } catch let err as OAuthError {
            if case .invalidGrant = err {
                throw DriveAPIError.needsReauth
            }
            throw DriveAPIError.unauthorized
        }
    }

    private func mapHTTPStatusError(statusCode: Int, data: Data) -> DriveAPIError {
        let reason = Self.parseErrorReason(from: data) ?? "HTTP \(statusCode)"
        switch statusCode {
        case 401:
            return .unauthorized
        case 403:
            return .forbidden(reason)
        case 404:
            return .notFound
        case 429:
            return .rateLimited
        case 500...599:
            return .serverError(statusCode)
        default:
            return .network("HTTP \(statusCode) (\(reason))")
        }
    }

    static func escapeQueryValue(_ raw: String) -> String {
        return raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }

    private static func parseErrorReason(from data: Data) -> String? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errObj = json["error"] as? [String: Any] else {
            return nil
        }
        if let errors = errObj["errors"] as? [[String: Any]],
           let first = errors.first,
           let reason = first["reason"] as? String {
            return reason
        }
        return errObj["message"] as? String
    }

    // MARK: - DTO Mapping

    private struct DriveListResponseDTO: Decodable {
        let nextPageToken: String?
        let files: [LossyDecodable<DriveFileDTO>]?
    }

    private struct ThumbnailOnlyDTO: Decodable {
        let thumbnailLink: String?
    }

    private struct DriveFileDTO: Decodable {
        struct VideoMetaDTO: Decodable {
            let width: Int?
            let height: Int?
            let durationMillis: String?
        }

        let id: String
        let name: String
        let mimeType: String
        let size: String?
        let modifiedTime: String?
        let thumbnailLink: String?
        let parents: [String]?
        let shortcutDetails: DriveItem.ShortcutDetails?
        let videoMediaMetadata: VideoMetaDTO?
    }

    private func mapDTO(_ dto: DriveFileDTO) -> DriveItem {
        let parsedSize = dto.size.flatMap { Int64($0) }
        let parsedDate = dto.modifiedTime.flatMap { str in
            isoFormatterWithFrac.date(from: str) ?? isoFormatterBasic.date(from: str)
        }
        let videoMeta: DriveItem.VideoMediaMetadata? = dto.videoMediaMetadata.map { vm in
            DriveItem.VideoMediaMetadata(
                width: vm.width,
                height: vm.height,
                durationMillis: vm.durationMillis.flatMap { Int64($0) }
            )
        }
        return DriveItem(
            id: dto.id,
            name: dto.name,
            mimeType: dto.mimeType,
            size: parsedSize,
            modifiedTime: dto.modifiedTime,
            modifiedDate: parsedDate,
            thumbnailLink: dto.thumbnailLink,
            parents: dto.parents ?? [],
            shortcutDetails: dto.shortcutDetails,
            videoMediaMetadata: videoMeta
        )
    }
}
