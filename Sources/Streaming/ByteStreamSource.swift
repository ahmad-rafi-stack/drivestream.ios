import Foundation

/// Protocol implemented by custom byte stream sources (e.g. DriveByteSource)
/// and consumed by MPVStreamBridge without importing Libmpv in Streaming/.
protocol ByteStreamSource: AnyObject {
    var activeRequestCount: Int { get }
    var isOnline: Bool { get }
    func open() -> Bool
    /// Blocking read. Returns > 0 bytes read (short read allowed), 0 ONLY on EOF (offset >= size), -1 on error.
    func read(into buffer: UnsafeMutablePointer<CChar>, maxLength: Int) -> Int64
    /// Returns resulting offset (>= 0), or negative value on error (-1 generic, -2 unsupported).
    func seek(to offset: Int64) -> Int64
    /// Returns total file size in bytes (>= 0), or `nil` if unknown/unsupported.
    func size() -> Int64?
    /// Non-blocking interrupt to wake up blocked reads and cancel active I/O.
    func cancel()
    /// Final cleanup called when mpv closes the stream.
    func close()
    /// Drops non-pinned transient cache blocks (called on background / memory warning).
    func clearTransientCache()
    /// Notifies the stream whether the app is currently backgrounded so retry/failure timers pause while suspended.
    func setBackgrounded(_ backgrounded: Bool)
}

enum DriveTokenError: LocalizedError {
    case missingToken
    case cancelled
    case timedOut
    case invalidGrant

    var errorDescription: String? {
        switch self {
        case .missingToken:
            return "Access token Google Drive kosong."
        case .cancelled:
            return "Permintaan pembaruan token dibatalkan."
        case .timedOut:
            return "Waktu tunggu token baru habis."
        case .invalidGrant:
            return "Perlu login ulang (invalid_grant)."
        }
    }
}

protocol DriveTokenProvider: AnyObject {
    func currentAccessToken() -> String?
    /// Single-flight token refresh. Called when DriveByteSource receives HTTP 401.
    func refreshAccessToken(
        failedToken: String?,
        timeoutSeconds: TimeInterval,
        completion: @escaping (Result<String, Error>) -> Void
    )
    func cancelPendingRefresh()
}
