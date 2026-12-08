import Foundation

/// Protocol implemented by custom byte stream sources (e.g. DriveByteSource)
/// and consumed by MPVStreamBridge without importing Libmpv in Streaming/.
protocol ByteStreamSource: AnyObject {
    var activeRequestCount: Int { get }
    func open() -> Bool
    /// Blocking read. Returns > 0 bytes read (short read allowed), 0 ONLY on EOF (offset >= size), -1 on error.
    func read(into buffer: UnsafeMutablePointer<CChar>, maxLength: Int) -> Int64
    /// Returns resulting offset (>= 0), or negative value on error (-1 generic, -2 unsupported).
    func seek(to offset: Int64) -> Int64
    /// Returns total file size in bytes (>= 0), or -2 if unsupported/unknown.
    func size() -> Int64
    /// Non-blocking interrupt to wake up blocked reads and cancel active I/O.
    func cancel()
    /// Final cleanup called when mpv closes the stream.
    func close()
    /// Drops non-pinned transient cache blocks (called on background / memory warning).
    func clearTransientCache()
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

/// M0.5B Spike token provider with manual token entry & 401 corruption simulation.
final class ManualSpikeTokenProvider: DriveTokenProvider {
    private let lock = NSLock()
    private var realToken: String
    private var simulateCorruptToken: Bool = false
    private var waiters: [(Result<String, Error>) -> Void] = []
    private var onNeedsFreshToken: (() -> Void)?

    init(initialToken: String, onNeedsFreshToken: (() -> Void)? = nil) {
        self.realToken = initialToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.onNeedsFreshToken = onNeedsFreshToken
    }

    func setOnNeedsFreshToken(_ handler: (() -> Void)?) {
        lock.lock()
        onNeedsFreshToken = handler
        lock.unlock()
    }

    var isSimulatingCorruptToken: Bool {
        lock.lock()
        defer { lock.unlock() }
        return simulateCorruptToken
    }

    func setSimulateCorruptToken(_ corrupt: Bool) {
        lock.lock()
        simulateCorruptToken = corrupt
        let validToken = realToken
        let pending = (!corrupt && !validToken.isEmpty) ? waiters : []
        if !pending.isEmpty {
            waiters.removeAll()
        }
        lock.unlock()

        DiagnosticLogger.shared.log(
            .info,
            category: "SpikeAuth",
            corrupt ? "Simulasi token rusak (401) DIAKTIFKAN" : "Simulasi token rusak DIMATIKAN (token asli dipulihkan)"
        )
        for cb in pending {
            cb(.success(validToken))
        }
    }

    func updateRealToken(_ newToken: String) {
        let trimmed = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        realToken = trimmed
        simulateCorruptToken = false
        let pending = waiters
        waiters.removeAll()
        lock.unlock()

        SpikeConfigStore.shared.saveAccessToken(trimmed)
        DiagnosticLogger.shared.log(
            .info,
            category: "SpikeAuth",
            "Token manual diperbarui (len=\(trimmed.count)); membangunkan \(pending.count) waiter"
        )
        for cb in pending {
            if trimmed.isEmpty {
                cb(.failure(DriveTokenError.missingToken))
            } else {
                cb(.success(trimmed))
            }
        }
    }

    func currentAccessToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if simulateCorruptToken {
            return "invalid_spike_token_for_401_test"
        }
        return realToken.isEmpty ? nil : realToken
    }

    func refreshAccessToken(
        failedToken: String?,
        timeoutSeconds: TimeInterval,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        lock.lock()
        if !simulateCorruptToken, !realToken.isEmpty, realToken != failedToken {
            let fresh = realToken
            lock.unlock()
            completion(.success(fresh))
            return
        }
        let notify = onNeedsFreshToken
        waiters.append(completion)
        lock.unlock()

        if let notify = notify {
            DispatchQueue.main.async {
                notify()
            }
        }

        // Timeout safety so waiter does not hang forever if user never provides a token.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let pending = self.waiters
            self.waiters.removeAll()
            self.lock.unlock()
            for cb in pending {
                cb(.failure(DriveTokenError.timedOut))
            }
        }
    }

    func cancelPendingRefresh() {
        lock.lock()
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for cb in pending {
            cb(.failure(DriveTokenError.cancelled))
        }
    }
}
