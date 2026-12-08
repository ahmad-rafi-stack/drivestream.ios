import Foundation

struct DriveAccount: Codable, Equatable, Identifiable {
    /// Unique Google Drive user permissionId (PRD §10).
    let accountId: String
    var email: String
    var displayName: String
    var photoLink: String?
    var needsReauth: Bool
    let addedAt: Date

    var id: String { accountId }

    var initials: String {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = trimmedName.isEmpty ? email : trimmedName
        let parts = source.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "_" || $0 == "@" })
        if parts.count >= 2, let first = parts[0].first, let second = parts[1].first {
            return String([first, second]).uppercased()
        }
        return String(source.prefix(2)).uppercased()
    }
}

struct OAuthToken: Codable, Equatable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date
    let grantedScopes: [String]

    var remainingSeconds: TimeInterval {
        return expiresAt.timeIntervalSinceNow
    }

    var isExpiredOrNearExpiry: Bool {
        return remainingSeconds < 180.0
    }
}

enum OAuthError: LocalizedError {
    case missingClientID
    case invalidClientID
    case userCancelled
    case invalidCallback
    case stateMismatch
    case missingAuthorizationCode
    case scopeNotGranted(String)
    case tokenExchangeFailed(String)
    case profileFetchFailed(String)
    case missingRefreshToken
    case invalidGrant
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .missingClientID:
            return "GDriveClientID kosong di Info.plist. Pastikan GitHub Secret GDRIVE_CLIENT_ID sudah diisi sebelum build IPA."
        case .invalidClientID:
            return "Format GDriveClientID tidak valid (harus berakhir .apps.googleusercontent.com)."
        case .userCancelled:
            return "Login dibatalkan oleh pengguna."
        case .invalidCallback:
            return "URL callback OAuth tidak valid."
        case .stateMismatch:
            return "Validasi keamanan OAuth (state) tidak cocok."
        case .missingAuthorizationCode:
            return "Kode otorisasi OAuth tidak ditemukan pada callback."
        case .scopeNotGranted(let required):
            return "Izin Google Drive (\(required)) tidak dicentang. Silakan login ulang dan centang izin baca Google Drive."
        case .tokenExchangeFailed(let detail):
            return "Gagal menukar kode OAuth: \(detail)"
        case .profileFetchFailed(let detail):
            return "Gagal mengambil profil akun Google Drive: \(detail)"
        case .missingRefreshToken:
            return "Refresh token tidak tersedia untuk akun ini. Silakan login ulang."
        case .invalidGrant:
            return "Akses akun dicabut atau kedaluwarsa (invalid_grant). Perlu login ulang."
        case .networkError(let detail):
            return "Kesalahan jaringan OAuth: \(detail)"
        }
    }
}

struct ParallelRefreshTestReport: Equatable {
    let accountId: String
    let accountEmail: String
    let requestCount: Int
    let succeededCount: Int
    let failedCount: Int
    let actualRefreshHTTPCount: Int
    let uniqueAccessTokenCount: Int
    let durationMs: Int
    let errorSummary: String?
    let testedAt: Date

    var passedSingleFlight: Bool {
        return succeededCount == requestCount && actualRefreshHTTPCount == 1 && failedCount == 0
    }
}
