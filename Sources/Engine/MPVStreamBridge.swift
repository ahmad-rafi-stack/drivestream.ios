import Foundation
import Libmpv

/// Isolates `mpv_stream_cb` C callbacks for the custom `drive://` protocol (PRD §4 & §17).
/// Rule: NEVER invoke any libmpv API from inside stream callbacks (prevents deadlocks).
final class MPVStreamBridge {
    typealias StreamFactory = (_ uri: String) -> ByteStreamSource?

    private final class StreamCookieBox {
        let id = UUID()
        let uri: String
        let source: ByteStreamSource
        weak var bridge: MPVStreamBridge?

        init(uri: String, source: ByteStreamSource, bridge: MPVStreamBridge) {
            self.uri = uri
            self.source = source
            self.bridge = bridge
        }
    }

    private let streamFactory: StreamFactory
    private let registryLock = NSLock()
    private var activeBoxes: [UUID: StreamCookieBox] = [:]
    private var isClosed: Bool = false
    private var isBackgrounded: Bool = false

    init(streamFactory: @escaping StreamFactory) {
        self.streamFactory = streamFactory
    }

    deinit {
        DiagnosticLogger.shared.log(.debug, category: "MPVStreamBridge", "deinit")
    }

    /// Must be called on the mpv handle before `loadfile drive://...`.
    /// Caller MUST retain `self` until AFTER `mpv_terminate_destroy(handle)` returns.
    @discardableResult
    func register(on handle: OpaquePointer) -> CInt {
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = mpv_stream_cb_add_ro(handle, "drive", userData, Self.openCallback)
        if status < 0 {
            let err = mpv_error_string(status).map { String(cString: $0) } ?? "error \(status)"
            DiagnosticLogger.shared.log(.error, category: "MPVStreamBridge", "mpv_stream_cb_add_ro('drive') failed: \(err)")
        } else {
            DiagnosticLogger.shared.log(.info, category: "MPVStreamBridge", "Registered custom mpv_stream_cb protocol 'drive://'")
        }
        return status
    }

    func clearTransientCaches() {
        registryLock.lock()
        let sources = activeBoxes.values.map { $0.source }
        registryLock.unlock()

        for source in sources {
            source.clearTransientCache()
        }
    }

    func setBackgrounded(_ backgrounded: Bool) {
        registryLock.lock()
        isBackgrounded = backgrounded
        let sources = activeBoxes.values.map { $0.source }
        registryLock.unlock()

        for source in sources {
            source.setBackgrounded(backgrounded)
        }
    }

    func cancelAllActiveStreams() {
        registryLock.lock()
        let sources = activeBoxes.values.map { $0.source }
        registryLock.unlock()

        for source in sources {
            source.cancel()
        }
    }

    /// Permanently marks this bridge closed so no new `openCallback` can register,
    /// and cancels all active streams outside `registryLock`.
    func closeAndCancelAll() {
        registryLock.lock()
        isClosed = true
        let sources = activeBoxes.values.map { $0.source }
        registryLock.unlock()

        for source in sources {
            source.cancel()
        }
    }

    var totalActiveHTTPRequests: Int {
        registryLock.lock()
        let sources = activeBoxes.values.map { $0.source }
        registryLock.unlock()
        return sources.reduce(0) { $0 + $1.activeRequestCount }
    }

    var hasOfflineActiveStream: Bool {
        registryLock.lock()
        let sources = activeBoxes.values.map { $0.source }
        registryLock.unlock()
        return sources.contains { !$0.isOnline }
    }

    private func isBridgeClosed() -> Bool {
        registryLock.lock()
        defer { registryLock.unlock() }
        return isClosed
    }

    /// Atomically verifies `!isClosed` and registers `box` under `registryLock`.
    /// Returns `false` if bridge is already closed (caller must cancel & close outside lock).
    private func registerBox(_ box: StreamCookieBox) -> Bool {
        registryLock.lock()
        guard !isClosed else {
            registryLock.unlock()
            return false
        }
        activeBoxes[box.id] = box
        let backgrounded = isBackgrounded
        registryLock.unlock()
        if backgrounded {
            box.source.setBackgrounded(true)
        }
        return true
    }

    private func unregisterBox(_ id: UUID) {
        registryLock.lock()
        activeBoxes.removeValue(forKey: id)
        registryLock.unlock()
    }

    // MARK: - C Callbacks (NO libmpv API calls permitted inside these functions)

    private static let openCallback: mpv_stream_cb_open_ro_fn = { userData, uriPtr, infoPtr in
        guard let userData = userData,
              let uriPtr = uriPtr,
              let infoPtr = infoPtr else {
            return CInt(MPV_ERROR_LOADING_FAILED.rawValue)
        }

        let bridge = Unmanaged<MPVStreamBridge>.fromOpaque(userData).takeUnretainedValue()
        guard !bridge.isBridgeClosed() else {
            return CInt(MPV_ERROR_LOADING_FAILED.rawValue)
        }
        let uri = String(cString: uriPtr)

        guard let source = bridge.streamFactory(uri) else {
            DiagnosticLogger.shared.log(.error, category: "MPVStreamBridge", "Stream factory rejected URI: \(uri)")
            return CInt(MPV_ERROR_LOADING_FAILED.rawValue)
        }

        guard source.open() else {
            source.close()
            DiagnosticLogger.shared.log(.error, category: "MPVStreamBridge", "Stream open() failed for URI: \(uri)")
            return CInt(MPV_ERROR_LOADING_FAILED.rawValue)
        }

        let box = StreamCookieBox(uri: uri, source: source, bridge: bridge)
        guard bridge.registerBox(box) else {
            source.cancel()
            source.close()
            DiagnosticLogger.shared.log(.info, category: "MPVStreamBridge", "Rejected stream open on closed bridge: \(uri)")
            return CInt(MPV_ERROR_LOADING_FAILED.rawValue)
        }

        infoPtr.pointee.cookie = Unmanaged.passRetained(box).toOpaque()
        infoPtr.pointee.read_fn = MPVStreamBridge.readCallback
        infoPtr.pointee.seek_fn = MPVStreamBridge.seekCallback
        infoPtr.pointee.size_fn = MPVStreamBridge.sizeCallback
        infoPtr.pointee.close_fn = MPVStreamBridge.closeCallback
        infoPtr.pointee.cancel_fn = MPVStreamBridge.cancelCallback
        return 0
    }

    private static let readCallback: mpv_stream_cb_read_fn = { cookie, buf, nbytes in
        guard let cookie = cookie, let buf = buf else { return -1 }
        let box = Unmanaged<StreamCookieBox>.fromOpaque(cookie).takeUnretainedValue()
        let clampedCount = Int(min(nbytes, UInt64(Int.max)))
        return box.source.read(into: buf, maxLength: clampedCount)
    }

    private static let seekCallback: mpv_stream_cb_seek_fn = { cookie, offset in
        guard let cookie = cookie else {
            return Int64(MPV_ERROR_GENERIC.rawValue)
        }
        let box = Unmanaged<StreamCookieBox>.fromOpaque(cookie).takeUnretainedValue()
        let result = box.source.seek(to: offset)
        if result >= 0 {
            return result
        }
        if result == -2 {
            return Int64(MPV_ERROR_UNSUPPORTED.rawValue)
        }
        return Int64(MPV_ERROR_GENERIC.rawValue)
    }

    private static let sizeCallback: mpv_stream_cb_size_fn = { cookie in
        guard let cookie = cookie else {
            return Int64(MPV_ERROR_UNSUPPORTED.rawValue)
        }
        let box = Unmanaged<StreamCookieBox>.fromOpaque(cookie).takeUnretainedValue()
        if let result = box.source.size(), result >= 0 {
            return result
        }
        return Int64(MPV_ERROR_UNSUPPORTED.rawValue)
    }

    private static let cancelCallback: mpv_stream_cb_cancel_fn = { cookie in
        guard let cookie = cookie else { return }
        let box = Unmanaged<StreamCookieBox>.fromOpaque(cookie).takeUnretainedValue()
        box.source.cancel()
    }

    private static let closeCallback: mpv_stream_cb_close_fn = { cookie in
        guard let cookie = cookie else { return }
        let box = Unmanaged<StreamCookieBox>.fromOpaque(cookie).takeRetainedValue()
        box.bridge?.unregisterBox(box.id)
        box.source.close()
    }
}
