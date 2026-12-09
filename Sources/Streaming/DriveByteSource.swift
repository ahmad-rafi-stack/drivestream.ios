import Foundation
import Network

/// HTTP Range streaming source for Google Drive (PRD §4 & §4.1).
/// - 4 MiB Range requests with max 1 prefetch block (backpressure)
/// - Pins head block (block 0) and tail block (last block) for fast MKV seeks
/// - Strictly verifies HTTP 206 + Content-Range; never forwards error bodies to mpv
/// - Retries from exact last delivered byte offset
/// - Handles 401 refresh (max 2x), 403 cannotDownloadAbusiveFile, 403/429/5xx backoff, 416 reload, NWPathMonitor offline hold (> 60s fails with -1)
final class DriveByteSource: NSObject, ByteStreamSource, URLSessionDataDelegate {
    private static let blockSize: Int64 = 4 * 1024 * 1024 // 4 MiB
    private static let maxFailureWindowSeconds: TimeInterval = 60.0
    private static let maxAuthRetries = 2
    private static let backoffSchedule: [TimeInterval] = [1.0, 2.0, 4.0, 8.0]

    let accountId: String
    let fileId: String
    private let tokenProvider: DriveTokenProvider
    private let onStatusChange: ((String?) -> Void)?
    private let onFileSizeChanged: ((Int64) -> Void)?

    private let condition = NSCondition()
    private let onlineLock = NSLock()
    private var _isNetworkOnline = true
    private let delegateQueue: OperationQueue
    private var session: URLSession!
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.rafi.drivestream.netmonitor", qos: .utility)

    // Protected by `condition`
    private var fileSize: Int64 = -1
    private var hasKnownInitialSize = false
    private var hasVerifiedSizeFromServer = false
    private var sizeMismatchReloadRequired = false
    private var resolvedFileName: String?
    private var currentOffset: Int64 = 0
    private var isOpen = false
    private var isCancelled = false
    private var isClosed = false
    private var isBackgrounded = false
    private var acknowledgeAbuse = false
    private var permanentError: String?

    // Block caches (protected by `condition`)
    // Pinned head (block 0) + pinned tail (last block) = max 2 extra blocks
    private var pinnedHeadBlock: Data?
    private var pinnedTailBlockIndex: Int64?
    private var pinnedTailBlock: Data?
    // Transient blocks keyed by blockIndex (only current + 1 prefetch)
    private var transientBlocks: [Int64: Data] = [:]

    // Active range transfer states keyed by taskIdentifier
    private final class ActiveTransfer {
        let task: URLSessionDataTask
        let blockIndex: Int64
        let requestedStart: Int64
        let requestedEnd: Int64
        let tokenUsed: String
        let isPrefetch: Bool
        var httpStatusCode: Int = 0
        var isValid206: Bool = false
        var responseStartOffset: Int64 = 0
        var receivedData = Data()
        var errorBody = Data()
        var completed = false
        var transportError: Error?

        init(
            task: URLSessionDataTask,
            blockIndex: Int64,
            requestedStart: Int64,
            requestedEnd: Int64,
            tokenUsed: String,
            isPrefetch: Bool
        ) {
            self.task = task
            self.blockIndex = blockIndex
            self.requestedStart = requestedStart
            self.requestedEnd = requestedEnd
            self.tokenUsed = tokenUsed
            self.isPrefetch = isPrefetch
        }

        var availableEndOffset: Int64 {
            return responseStartOffset + Int64(receivedData.count)
        }
    }

    private var activeTransfersByTaskId: [Int: ActiveTransfer] = [:]
    private var primaryTransfer: ActiveTransfer?
    private var prefetchTransfer: ActiveTransfer?

    // Metadata synchronous helper (uses same delegateQueue)
    private var metadataTasksCount: Int = 0
    private var activeMetadataTask: URLSessionDataTask?

    private final class RefreshWaitState {
        var done = false
        var result: Result<String, Error> = .failure(DriveTokenError.timedOut)
    }

    private final class MetadataWaitState {
        var done = false
        var data: Data?
        var http: HTTPURLResponse?
        var error: Error?
    }

    /// Accumulates active foreground failure duration using monotonic `systemUptime`.
    /// Time spent backgrounded/suspended is excluded from the 60-second failure budget.
    private struct ActiveFailureBudget {
        private var accumulatedSeconds: TimeInterval = 0
        private var lastTickUptime: TimeInterval?

        mutating func advance(isBackgrounded: Bool, maxStepCap: TimeInterval? = nil) -> TimeInterval {
            let now = ProcessInfo.processInfo.systemUptime
            if isBackgrounded {
                lastTickUptime = nil
                return accumulatedSeconds
            }
            if let prev = lastTickUptime {
                let rawDelta = max(0, now - prev)
                let delta = maxStepCap.map { min(rawDelta, $0) } ?? rawDelta
                accumulatedSeconds += delta
            }
            lastTickUptime = now
            return accumulatedSeconds
        }

        mutating func pause() {
            lastTickUptime = nil
        }

        var elapsedSeconds: TimeInterval {
            return accumulatedSeconds
        }
    }

    init(
        accountId: String,
        fileId: String,
        tokenProvider: DriveTokenProvider,
        knownFileSize: Int64? = nil,
        onStatusChange: ((String?) -> Void)? = nil,
        onFileSizeChanged: ((Int64) -> Void)? = nil
    ) {
        self.accountId = accountId
        self.fileId = fileId
        self.tokenProvider = tokenProvider
        self.onStatusChange = onStatusChange
        self.onFileSizeChanged = onFileSizeChanged

        if let known = knownFileSize, known > 0 {
            self.fileSize = known
            self.hasKnownInitialSize = true
            self.pinnedTailBlockIndex = (known - 1) / Self.blockSize
        }

        let queue = OperationQueue()
        queue.name = "com.rafi.drivestream.drivebytesource.\(fileId.prefix(8))"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        self.delegateQueue = queue

        super.init()

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)

        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let online = (path.status == .satisfied)
            self.onlineLock.lock()
            let changed = (self._isNetworkOnline != online)
            self._isNetworkOnline = online
            self.onlineLock.unlock()

            self.condition.lock()
            self.condition.broadcast()
            self.condition.unlock()

            if changed {
                DiagnosticLogger.shared.log(
                    online ? .info : .warning,
                    category: "DriveStream",
                    online ? "Jaringan pulih (NWPathMonitor satisfied)" : "Jaringan terputus (NWPathMonitor unsatisfied)"
                )
                self.emitStatus(online ? nil : "Menunggu koneksi...")
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    deinit {
        DiagnosticLogger.shared.log(.debug, category: "DriveStream", "DriveByteSource deinit fileId=\(fileId)")
    }

    var activeRequestCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return activeTransfersByTaskId.count + metadataTasksCount
    }

    var isOnline: Bool {
        onlineLock.lock()
        defer { onlineLock.unlock() }
        return _isNetworkOnline
    }

    // MARK: - ByteStreamSource

    func open() -> Bool {
        condition.lock()
        if isClosed || isCancelled {
            condition.unlock()
            return false
        }
        isOpen = true
        currentOffset = 0
        let initialSize = fileSize
        condition.unlock()

        DiagnosticLogger.shared.log(
            .info,
            category: "DriveStream",
            "Opened drive://\(accountId)/\(fileId) without network (knownSize=\(initialSize >= 0 ? "\(initialSize)" : "unknown"))"
        )
        return true
    }

    func size() -> Int64? {
        condition.lock()
        if fileSize >= 0 {
            let known = fileSize
            condition.unlock()
            return known
        }
        if isClosed || isCancelled || sizeMismatchReloadRequired || permanentError != nil {
            condition.unlock()
            return nil
        }
        condition.unlock()

        // Lazy cancellable fallback when DriveItem.size was unavailable (e.g. Home/Jetsam/Shortcut).
        // Because open() already returned, mpv cancel_fn and MPVStreamBridge.activeBoxes are active.
        guard fetchMetadataWithRetries() else {
            return nil
        }

        condition.lock()
        defer { condition.unlock() }
        return fileSize >= 0 ? fileSize : nil
    }

    func seek(to offset: Int64) -> Int64 {
        condition.lock()
        defer { condition.unlock() }

        if isClosed || isCancelled || sizeMismatchReloadRequired {
            return -1
        }
        if offset < 0 {
            DiagnosticLogger.shared.log(.warning, category: "DriveStream", "Negative seek offset: \(offset)")
            return -1
        }
        if fileSize >= 0 && offset > fileSize {
            DiagnosticLogger.shared.log(.warning, category: "DriveStream", "Seek out of range: \(offset) / \(fileSize)")
            return -1
        }

        // Never block or perform network I/O in seek() (mpv calls seek(0) right after open before cancel_fn is installed).
        currentOffset = offset

        // Cancel primary or prefetch transfer if it no longer covers the new target block.
        let targetBlock = offset / Self.blockSize
        if let primary = primaryTransfer, primary.blockIndex != targetBlock || offset < primary.requestedStart {
            primary.task.cancel()
            activeTransfersByTaskId.removeValue(forKey: primary.task.taskIdentifier)
            primaryTransfer = nil
        }
        if let prefetch = prefetchTransfer, prefetch.blockIndex != targetBlock && prefetch.blockIndex != targetBlock + 1 {
            prefetch.task.cancel()
            activeTransfersByTaskId.removeValue(forKey: prefetch.task.taskIdentifier)
            prefetchTransfer = nil
        }

        // Promote matching prefetch to primary if user seeked into the prefetched block.
        if primaryTransfer == nil, let prefetch = prefetchTransfer, prefetch.blockIndex == targetBlock, offset >= prefetch.requestedStart {
            primaryTransfer = prefetch
            prefetchTransfer = nil
        }

        condition.broadcast()
        return currentOffset
    }

    func read(into buffer: UnsafeMutablePointer<CChar>, maxLength: Int) -> Int64 {
        guard maxLength > 0 else { return 0 }

        var failureBudget = ActiveFailureBudget()
        var authRetryCount = 0
        var transientRetryIndex = 0

        while true {
            condition.lock()

            if isClosed || isCancelled || sizeMismatchReloadRequired {
                condition.unlock()
                return -1
            }

            if let err = permanentError {
                condition.unlock()
                DiagnosticLogger.shared.log(.error, category: "DriveStream", "Read aborted due to permanent error: \(err)")
                return -1
            }

            // Ensure fileSize is known before computing Range end offsets.
            if fileSize < 0 {
                condition.unlock()
                guard fetchMetadataWithRetries() else {
                    return -1
                }
                continue
            }

            // EOF ONLY when currentOffset >= verified fileSize.
            // If fileSize came from cached knownFileSize (unverified) and offset >= fileSize,
            // verify with server first so a stale smaller cached size never produces a false EOF.
            if currentOffset >= fileSize {
                if hasVerifiedSizeFromServer {
                    condition.unlock()
                    return 0
                }
                let unverifiedSize = fileSize
                condition.unlock()
                guard fetchMetadataWithRetries() else {
                    return -1
                }
                condition.lock()
                let verifiedSize = fileSize
                if verifiedSize != unverifiedSize {
                    clearAllCachedBlocksLocked()
                    sizeMismatchReloadRequired = true
                    condition.broadcast()
                    condition.unlock()
                    notifyFileSizeChanged(verifiedSize)
                    return -1
                }
                if currentOffset >= verifiedSize {
                    condition.unlock()
                    return 0
                }
                condition.unlock()
                continue
            }

            let targetOffset = currentOffset
            let blockIndex = targetOffset / Self.blockSize

            // 1. Check cached blocks (pinned head, pinned tail, or transient)
            if let cachedBlock = cachedBlockLocked(for: blockIndex) {
                let blockStart = blockIndex * Self.blockSize
                let localOffset = Int(targetOffset - blockStart)
                if localOffset >= 0 && localOffset < cachedBlock.count {
                    let toCopy = min(maxLength, cachedBlock.count - localOffset)
                    cachedBlock.withUnsafeBytes { rawBuf in
                        if let base = rawBuf.baseAddress {
                            memcpy(buffer, base.advanced(by: localOffset), toCopy)
                        }
                    }
                    currentOffset += Int64(toCopy)
                    evictOldTransientBlocksLocked(currentBlock: blockIndex)
                    maybeStartPrefetchLocked(nextBlock: blockIndex + 1)
                    condition.unlock()
                    emitStatus(nil)
                    return Int64(toCopy)
                }
            }

            // 2. Check active primary transfer for already-arrived bytes (enables fast short reads!)
            if let transfer = primaryTransfer {
                if transfer.isValid206 && targetOffset >= transfer.responseStartOffset && targetOffset < transfer.availableEndOffset {
                    let localOffset = Int(targetOffset - transfer.responseStartOffset)
                    let toCopy = min(maxLength, transfer.receivedData.count - localOffset)
                    if toCopy > 0 {
                        transfer.receivedData.withUnsafeBytes { rawBuf in
                            if let base = rawBuf.baseAddress {
                                memcpy(buffer, base.advanced(by: localOffset), toCopy)
                            }
                        }
                        currentOffset += Int64(toCopy)
                        maybeStartPrefetchLocked(nextBlock: blockIndex + 1)
                        condition.unlock()
                        emitStatus(nil)
                        return Int64(toCopy)
                    }
                }

                // If transfer finished without delivering bytes for targetOffset, inspect outcome & handle error/retry
                if transfer.completed {
                    primaryTransfer = nil
                    if transfer.transportError == nil && transfer.isValid206 && targetOffset >= transfer.availableEndOffset {
                        // Cleanly finished this Range segment; proceed immediately to next segment/block
                        condition.unlock()
                        continue
                    }
                    let outcome = evaluateTransferOutcomeLocked(transfer, allowFastReconnect: transientRetryIndex == 0)
                    if case .retryImmediate = outcome {
                        transientRetryIndex = 1
                    }
                    condition.unlock()

                    switch handleRetryAction(
                        outcome,
                        failedToken: transfer.tokenUsed,
                        failureBudget: &failureBudget,
                        authRetryCount: &authRetryCount,
                        transientRetryIndex: &transientRetryIndex
                    ) {
                    case .retryNow:
                        continue
                    case .cancelled:
                        return -1
                    case .permanentFailure(let reason):
                        setPermanentError(reason)
                        return -1
                    }
                }

                // Wait for more bytes, completion, seek, or cancel
                let waitUntil = Date().addingTimeInterval(0.5)
                condition.wait(until: waitUntil)
                condition.unlock()
                continue
            }

            // 3. No active primary transfer — if offline, hold read until NWPathMonitor recovers or > 60s active foreground
            if !isOnline {
                if isBackgrounded {
                    condition.unlock()
                    guard waitWhileBackgroundedIfNeeded(budget: &failureBudget) else {
                        return -1
                    }
                    continue
                }
                let elapsed = failureBudget.advance(isBackgrounded: false, maxStepCap: 1.5)
                if elapsed > Self.maxFailureWindowSeconds {
                    condition.unlock()
                    setPermanentError("Koneksi jaringan terputus lebih dari 60 detik.")
                    return -1
                }
                emitStatus("Menunggu koneksi...")
                condition.wait(until: Date().addingTimeInterval(0.5))
                condition.unlock()
                continue
            }

            // 3b. While backgrounded, do not open new HTTP sockets; wait until foreground or cancel().
            if isBackgrounded {
                condition.wait(until: Date().addingTimeInterval(0.5))
                condition.unlock()
                continue
            }

            // 4. Start a new primary Range request starting at exact `targetOffset` (or block start if aligned)
            guard let token = tokenProvider.currentAccessToken(), !token.isEmpty else {
                condition.unlock()
                switch handleRetryAction(
                    .unauthorized,
                    failedToken: nil,
                    failureBudget: &failureBudget,
                    authRetryCount: &authRetryCount,
                    transientRetryIndex: &transientRetryIndex
                ) {
                case .retryNow:
                    continue
                case .cancelled:
                    return -1
                case .permanentFailure(let reason):
                    setPermanentError(reason)
                    return -1
                }
            }

            startPrimaryTransferLocked(offset: targetOffset, blockIndex: blockIndex, token: token)
            condition.unlock()
        }
    }

    func cancel() {
        condition.lock()
        isCancelled = true
        let tasks = Array(activeTransfersByTaskId.values.map { $0.task })
        let metaTask = activeMetadataTask
        activeMetadataTask = nil
        activeTransfersByTaskId.removeAll()
        primaryTransfer = nil
        prefetchTransfer = nil
        condition.broadcast()
        condition.unlock()

        metaTask?.cancel()
        for task in tasks {
            task.cancel()
        }
        tokenProvider.cancelPendingRefresh()
        DiagnosticLogger.shared.log(.info, category: "DriveStream", "Stream cancelled fileId=\(fileId)")
    }

    func close() {
        condition.lock()
        if isClosed {
            condition.unlock()
            return
        }
        isClosed = true
        isCancelled = true
        activeTransfersByTaskId.removeAll()
        primaryTransfer = nil
        prefetchTransfer = nil
        transientBlocks.removeAll()
        pinnedHeadBlock = nil
        pinnedTailBlock = nil
        condition.broadcast()
        condition.unlock()

        tokenProvider.cancelPendingRefresh()
        pathMonitor.cancel()
        session.invalidateAndCancel()
        DiagnosticLogger.shared.log(.info, category: "DriveStream", "Stream closed & URLSession invalidated fileId=\(fileId)")
    }

    func clearTransientCache() {
        condition.lock()
        let droppedBlocks = transientBlocks.count
        transientBlocks.removeAll()
        var tasksToCancel: [URLSessionDataTask] = []
        if let primary = primaryTransfer {
            activeTransfersByTaskId.removeValue(forKey: primary.task.taskIdentifier)
            tasksToCancel.append(primary.task)
            primaryTransfer = nil
        }
        if let prefetch = prefetchTransfer {
            activeTransfersByTaskId.removeValue(forKey: prefetch.task.taskIdentifier)
            tasksToCancel.append(prefetch.task)
            prefetchTransfer = nil
        }
        condition.broadcast()
        condition.unlock()

        for task in tasksToCancel {
            task.cancel()
        }
        DiagnosticLogger.shared.log(
            .info,
            category: "DriveStream",
            "Cleared transient cache (dropped \(droppedBlocks) blocks, cancelled \(tasksToCancel.count) in-flight transfer(s), kept pinned head/tail)"
        )
    }

    func setBackgrounded(_ backgrounded: Bool) {
        condition.lock()
        let changed = (isBackgrounded != backgrounded)
        isBackgrounded = backgrounded
        var tasksToCancel: [URLSessionDataTask] = []
        if backgrounded {
            if let primary = primaryTransfer {
                activeTransfersByTaskId.removeValue(forKey: primary.task.taskIdentifier)
                tasksToCancel.append(primary.task)
                primaryTransfer = nil
            }
            if let prefetch = prefetchTransfer {
                activeTransfersByTaskId.removeValue(forKey: prefetch.task.taskIdentifier)
                tasksToCancel.append(prefetch.task)
                prefetchTransfer = nil
            }
        }
        if changed || !tasksToCancel.isEmpty {
            condition.broadcast()
        }
        condition.unlock()

        for task in tasksToCancel {
            task.cancel()
        }
    }

    // MARK: - URLSessionDataDelegate & Redirect Policy

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var mutableReq = request
        if let originalRange = task.originalRequest?.value(forHTTPHeaderField: "Range") {
            mutableReq.setValue(originalRange, forHTTPHeaderField: "Range")
        }

        let targetHost = request.url?.host?.lowercased() ?? ""
        let isGoogleAPIs = (targetHost == "googleapis.com" || targetHost.hasSuffix(".googleapis.com"))
        if isGoogleAPIs {
            if let originalAuth = task.originalRequest?.value(forHTTPHeaderField: "Authorization") {
                mutableReq.setValue(originalAuth, forHTTPHeaderField: "Authorization")
            }
        } else {
            mutableReq.setValue(nil, forHTTPHeaderField: "Authorization")
            DiagnosticLogger.shared.log(
                .info,
                category: "DriveStream",
                "HTTP redirect \(response.statusCode) to non-googleapis host=\(targetHost) (Authorization stripped, Range preserved)"
            )
        }
        completionHandler(mutableReq)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        condition.lock()
        guard let transfer = activeTransfersByTaskId[dataTask.taskIdentifier] else {
            condition.unlock()
            completionHandler(.cancel)
            return
        }

        transfer.httpStatusCode = http.statusCode

        if http.statusCode == 206 {
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let parsed = Self.parseContentRange(contentRange),
               parsed.start == transfer.requestedStart {
                if let total = parsed.total, total >= 0 {
                    if fileSize >= 0 && fileSize != total {
                        // Cached knownFileSize (or previous size) does not match server's authoritative total.
                        // Wipe all cached blocks, abort in-flight transfers, and ask MPVEngine to reload at same position.
                        let oldSize = fileSize
                        fileSize = total
                        hasVerifiedSizeFromServer = true
                        pinnedTailBlockIndex = total > 0 ? (total - 1) / Self.blockSize : nil
                        clearAllCachedBlocksLocked()
                        let otherTasks = activeTransfersByTaskId.values
                            .filter { $0.task.taskIdentifier != dataTask.taskIdentifier }
                            .map { $0.task }
                        activeTransfersByTaskId.removeAll()
                        primaryTransfer = nil
                        prefetchTransfer = nil
                        sizeMismatchReloadRequired = true
                        condition.broadcast()
                        condition.unlock()

                        DiagnosticLogger.shared.log(
                            .warning,
                            category: "DriveStream",
                            "Content-Range total mismatch on HTTP 206 (cached=\(oldSize), actual=\(total)) -> cleared cache & requesting reload"
                        )
                        for task in otherTasks {
                            task.cancel()
                        }
                        completionHandler(.cancel)
                        notifyFileSizeChanged(total)
                        return
                    }
                    fileSize = total
                    hasVerifiedSizeFromServer = true
                    pinnedTailBlockIndex = total > 0 ? (total - 1) / Self.blockSize : nil
                } else {
                    hasVerifiedSizeFromServer = true
                }
                transfer.isValid206 = true
                transfer.responseStartOffset = parsed.start
                condition.unlock()
                completionHandler(.allow)
                return
            } else {
                DiagnosticLogger.shared.log(
                    .error,
                    category: "DriveStream",
                    "Invalid Content-Range on HTTP 206 (expected start=\(transfer.requestedStart), header=\(http.value(forHTTPHeaderField: "Content-Range") ?? "nil"))"
                )
                transfer.isValid206 = false
                condition.unlock()
                completionHandler(.cancel)
                return
            }
        }

        // For non-206 responses, allow body into private `errorBody` ONLY (never delivered to mpv)
        // so we can parse Google Drive error reason (cannotDownloadAbusiveFile, downloadQuotaExceeded, etc.).
        transfer.isValid206 = false
        condition.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock()
        guard let transfer = activeTransfersByTaskId[dataTask.taskIdentifier] else {
            condition.unlock()
            return
        }

        if transfer.isValid206 {
            transfer.receivedData.append(data)
            condition.broadcast()
        } else if transfer.errorBody.count < 8192 {
            transfer.errorBody.append(data)
        }
        condition.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.lock()
        guard let transfer = activeTransfersByTaskId.removeValue(forKey: task.taskIdentifier) else {
            condition.unlock()
            return
        }

        transfer.transportError = error
        transfer.completed = true

        // Store full block in cache if transfer completed cleanly and started at block boundary.
        let expectedBlockStart = transfer.blockIndex * Self.blockSize
        let expectedLength = Int(transfer.requestedEnd - transfer.requestedStart + 1)
        if error == nil,
           transfer.isValid206,
           transfer.responseStartOffset == expectedBlockStart,
           transfer.receivedData.count >= expectedLength {
            storeCompletedBlockLocked(blockIndex: transfer.blockIndex, data: transfer.receivedData)
        }

        if prefetchTransfer?.task.taskIdentifier == task.taskIdentifier {
            prefetchTransfer = nil
        }

        condition.broadcast()
        condition.unlock()
    }

    // MARK: - Internal Transfer & Cache Helpers (Condition Locked)

    private func cachedBlockLocked(for blockIndex: Int64) -> Data? {
        if blockIndex == 0, let head = pinnedHeadBlock {
            return head
        }
        if let tailIdx = pinnedTailBlockIndex, blockIndex == tailIdx, let tail = pinnedTailBlock {
            return tail
        }
        return transientBlocks[blockIndex]
    }

    private func storeCompletedBlockLocked(blockIndex: Int64, data: Data) {
        if blockIndex == 0 {
            pinnedHeadBlock = data
            return
        }
        if let tailIdx = pinnedTailBlockIndex, blockIndex == tailIdx {
            pinnedTailBlock = data
            return
        }
        transientBlocks[blockIndex] = data
        // Enforce tight transient cap (max 2 transient blocks: current + 1 prefetch)
        if transientBlocks.count > 2 {
            let currentBlock = currentOffset / Self.blockSize
            let sortedKeys = transientBlocks.keys.sorted {
                abs($0 - currentBlock) > abs($1 - currentBlock)
            }
            for key in sortedKeys where transientBlocks.count > 2 {
                transientBlocks.removeValue(forKey: key)
            }
        }
    }

    private func evictOldTransientBlocksLocked(currentBlock: Int64) {
        for key in Array(transientBlocks.keys) {
            if key < currentBlock || key > currentBlock + 1 {
                transientBlocks.removeValue(forKey: key)
            }
        }
    }

    private func startPrimaryTransferLocked(offset: Int64, blockIndex: Int64, token: String) {
        // If a prefetch transfer already covers this block from <= offset, promote it!
        if let prefetch = prefetchTransfer,
           prefetch.blockIndex == blockIndex,
           prefetch.requestedStart <= offset {
            primaryTransfer = prefetch
            prefetchTransfer = nil
            return
        }

        let blockEnd = min((blockIndex + 1) * Self.blockSize - 1, fileSize - 1)
        guard offset <= blockEnd else { return }

        let transfer = makeTransferLocked(
            blockIndex: blockIndex,
            startOffset: offset,
            endOffset: blockEnd,
            token: token,
            isPrefetch: false
        )
        primaryTransfer = transfer
        activeTransfersByTaskId[transfer.task.taskIdentifier] = transfer
        transfer.task.resume()
    }

    private func maybeStartPrefetchLocked(nextBlock: Int64) {
        guard fileSize > 0, !isClosed, !isCancelled, isOnline else { return }
        guard prefetchTransfer == nil else { return }

        let nextStart = nextBlock * Self.blockSize
        guard nextStart < fileSize else { return }
        guard cachedBlockLocked(for: nextBlock) == nil else { return }
        guard primaryTransfer?.blockIndex != nextBlock else { return }
        guard let token = tokenProvider.currentAccessToken(), !token.isEmpty else { return }

        let nextEnd = min((nextBlock + 1) * Self.blockSize - 1, fileSize - 1)
        let transfer = makeTransferLocked(
            blockIndex: nextBlock,
            startOffset: nextStart,
            endOffset: nextEnd,
            token: token,
            isPrefetch: true
        )
        prefetchTransfer = transfer
        activeTransfersByTaskId[transfer.task.taskIdentifier] = transfer
        transfer.task.resume()
    }

    private func makeTransferLocked(
        blockIndex: Int64,
        startOffset: Int64,
        endOffset: Int64,
        token: String,
        isPrefetch: Bool
    ) -> ActiveTransfer {
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(fileId)")!
        var queryItems = [
            URLQueryItem(name: "alt", value: "media"),
            URLQueryItem(name: "supportsAllDrives", value: "true")
        ]
        if acknowledgeAbuse {
            queryItems.append(URLQueryItem(name: "acknowledgeAbuse", value: "true"))
        }
        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("bytes=\(startOffset)-\(endOffset)", forHTTPHeaderField: "Range")

        let task = session.dataTask(with: request)
        return ActiveTransfer(
            task: task,
            blockIndex: blockIndex,
            requestedStart: startOffset,
            requestedEnd: endOffset,
            tokenUsed: token,
            isPrefetch: isPrefetch
        )
    }

    // MARK: - Error Classification & Retry Policy (§4.1)

    private enum TransferOutcome {
        case retryImmediate
        case unauthorized
        case abusiveFileRetry
        case backoffRetry(String)
        case rangeNotSatisfiable
        case networkOffline
        case cancelled
        case fatal(String)
    }

    private enum RetryDecision {
        case retryNow
        case cancelled
        case permanentFailure(String)
    }

    private func evaluateTransferOutcomeLocked(_ transfer: ActiveTransfer, allowFastReconnect: Bool = false) -> TransferOutcome {
        if isClosed || isCancelled || sizeMismatchReloadRequired {
            return .cancelled
        }

        if let err = transfer.transportError {
            if Self.isCancellationError(err) {
                return (isClosed || isCancelled || sizeMismatchReloadRequired) ? .cancelled : .retryImmediate
            }
            let nsErr = err as NSError
            if allowFastReconnect && nsErr.code == NSURLErrorNetworkConnectionLost && isOnline {
                return .retryImmediate
            }
            if !isOnline || nsErr.code == NSURLErrorNotConnectedToInternet || nsErr.code == NSURLErrorNetworkConnectionLost {
                return .networkOffline
            }
            return .backoffRetry("Transport error: \(err.localizedDescription)")
        }

        let code = transfer.httpStatusCode
        if code == 206 && transfer.isValid206 {
            return .retryImmediate
        }

        let errorReason = Self.parseGoogleErrorReason(from: transfer.errorBody)
        DiagnosticLogger.shared.log(
            .warning,
            category: "DriveStream",
            "HTTP \(code) on Range bytes=\(transfer.requestedStart)-\(transfer.requestedEnd) reason=\(errorReason ?? "none")"
        )

        switch code {
        case 401:
            return .unauthorized
        case 403:
            if errorReason == "cannotDownloadAbusiveFile" {
                if !acknowledgeAbuse {
                    acknowledgeAbuse = true
                    return .abusiveFileRetry
                }
                return .fatal("File ditandai berbahaya oleh Google Drive dan tetap ditolak meski acknowledgeAbuse=true.")
            }
            if errorReason == "downloadQuotaExceeded" {
                return .fatal("Kuota unduhan Google Drive untuk file ini terlampaui.")
            }
            if errorReason == "rateLimitExceeded" || errorReason == "userRateLimitExceeded" {
                return .backoffRetry("HTTP 403 rate limit (\(errorReason ?? ""))")
            }
            return .fatal("Akses Google Drive ditolak (HTTP 403: \(errorReason ?? "forbidden")).")
        case 404:
            return .fatal("File tidak ditemukan di Google Drive (HTTP 404).")
        case 416:
            return .rangeNotSatisfiable
        case 429, 500...599:
            return .backoffRetry("HTTP \(code)")
        default:
            return .backoffRetry("Unexpected HTTP status \(code)")
        }
    }

    private func handleRetryAction(
        _ outcome: TransferOutcome,
        failedToken: String?,
        failureBudget: inout ActiveFailureBudget,
        authRetryCount: inout Int,
        transientRetryIndex: inout Int
    ) -> RetryDecision {
        if isCancelledOrClosed() {
            return .cancelled
        }

        if case .cancelled = outcome {
            return .cancelled
        }
        if case .fatal(let message) = outcome {
            return .permanentFailure(message)
        }

        // Hold only on retry/failure paths while backgrounded so suspended time never consumes the 60s budget.
        guard waitWhileBackgroundedIfNeeded(budget: &failureBudget) else {
            return .cancelled
        }

        let elapsed = failureBudget.advance(isBackgrounded: false, maxStepCap: 15.0)
        if elapsed > Self.maxFailureWindowSeconds {
            return .permanentFailure("Gagal streaming lebih dari 60 detik.")
        }

        switch outcome {
        case .cancelled:
            return .cancelled

        case .retryImmediate:
            return .retryNow

        case .abusiveFileRetry:
            DiagnosticLogger.shared.log(.warning, category: "DriveStream", "Retrying fileId=\(fileId) with acknowledgeAbuse=true")
            return .retryNow

        case .unauthorized:
            if isCancelledOrClosed() {
                return .cancelled
            }
            authRetryCount += 1
            if authRetryCount > Self.maxAuthRetries {
                return .permanentFailure("Token ditolak (HTTP 401) setelah \(Self.maxAuthRetries)x pembaruan.")
            }
            let remaining = max(1.0, Self.maxFailureWindowSeconds - elapsed)
            emitStatus("401: Menunggu token baru...")
            DiagnosticLogger.shared.log(.warning, category: "DriveStream", "HTTP 401 -> requesting token refresh (attempt \(authRetryCount)/\(Self.maxAuthRetries))")

            let waitState = RefreshWaitState()
            tokenProvider.refreshAccessToken(failedToken: failedToken, timeoutSeconds: remaining) { [weak self] result in
                guard let self = self else { return }
                self.condition.lock()
                waitState.result = result
                waitState.done = true
                self.condition.broadcast()
                self.condition.unlock()
            }

            let deadline = Date().addingTimeInterval(remaining)
            condition.lock()
            while !waitState.done && !isCancelled && !isClosed && !sizeMismatchReloadRequired && Date() < deadline {
                condition.wait(until: deadline)
            }
            let abortedByStream = isCancelled || isClosed || sizeMismatchReloadRequired
            let currentlyBackgrounded = isBackgrounded
            let refreshResult = waitState.result
            condition.unlock()
            let currentlyOnline = isOnline

            if abortedByStream {
                tokenProvider.cancelPendingRefresh()
                return .cancelled
            }

            switch refreshResult {
            case .success:
                emitStatus(nil)
                return .retryNow
            case .failure(let err):
                if Self.isCancellationError(err) {
                    if isCancelledOrClosed() || !currentlyBackgrounded {
                        return .cancelled
                    }
                }
                if case DriveTokenError.invalidGrant = err {
                    return .permanentFailure("Perlu login ulang (invalid_grant).")
                }
                if let oauthErr = err as? OAuthError {
                    switch oauthErr {
                    case .invalidGrant:
                        return .permanentFailure("Perlu login ulang (invalid_grant).")
                    case .missingRefreshToken, .missingClientID, .invalidClientID:
                        return .permanentFailure(oauthErr.localizedDescription)
                    case .networkError:
                        break // retryable transient error below
                    default:
                        if !currentlyBackgrounded && currentlyOnline {
                            return .permanentFailure(oauthErr.localizedDescription)
                        }
                    }
                }
                if currentlyBackgrounded || !currentlyOnline || Self.isTransientRefreshError(err) {
                    // Transient network/suspend interruption during token refresh: do NOT burn authRetryCount or set permanentError.
                    authRetryCount = max(0, authRetryCount - 1)
                    DiagnosticLogger.shared.log(
                        .warning,
                        category: "DriveStream",
                        "Transient token refresh failure (bg=\(currentlyBackgrounded), online=\(currentlyOnline)): \(err.localizedDescription) -> will retry"
                    )
                    guard waitWhileBackgroundedIfNeeded(budget: &failureBudget) else {
                        return .cancelled
                    }
                    if !isOnline {
                        emitStatus("Menunggu koneksi...")
                        waitInterruptible(seconds: 0.5)
                    } else {
                        let baseDelay = Self.backoffSchedule[min(transientRetryIndex, Self.backoffSchedule.count - 1)]
                        transientRetryIndex += 1
                        let jitter = Double.random(in: 0.0...0.35)
                        let delay = min(baseDelay + jitter, max(0.2, Self.maxFailureWindowSeconds - failureBudget.elapsedSeconds))
                        emitStatus("Mencoba perbarui sesi...")
                        waitInterruptible(seconds: delay)
                    }
                    return isCancelledOrClosed() ? .cancelled : .retryNow
                }
                return .permanentFailure(err.localizedDescription)
            }

        case .rangeNotSatisfiable:
            DiagnosticLogger.shared.log(.warning, category: "DriveStream", "HTTP 416 -> reloading Drive metadata")
            if fetchMetadataWithRetries() {
                condition.lock()
                clearAllCachedBlocksLocked()
                if fileSize >= 0 && currentOffset > fileSize {
                    currentOffset = fileSize
                }
                condition.unlock()
                return .retryNow
            }
            return isCancelledOrClosed() ? .cancelled : .permanentFailure("HTTP 416 dan gagal memuat ulang metadata file.")

        case .networkOffline:
            emitStatus("Menunggu koneksi...")
            waitInterruptible(seconds: 0.5)
            return isCancelledOrClosed() ? .cancelled : .retryNow

        case .backoffRetry(let detail):
            let baseDelay = Self.backoffSchedule[min(transientRetryIndex, Self.backoffSchedule.count - 1)]
            transientRetryIndex += 1
            let jitter = Double.random(in: 0.0...0.35)
            let delay = min(baseDelay + jitter, max(0.2, Self.maxFailureWindowSeconds - elapsed))
            DiagnosticLogger.shared.log(
                .warning,
                category: "DriveStream",
                String(format: "%@ -> backoff %.2fs", detail, delay)
            )
            emitStatus("Mencoba ulang koneksi...")
            waitInterruptible(seconds: delay)
            return isCancelledOrClosed() ? .cancelled : .retryNow

        case .fatal(let message):
            return .permanentFailure(message)
        }
    }

    // MARK: - Metadata Fetch

    private func fetchMetadataWithRetries() -> Bool {
        var failureBudget = ActiveFailureBudget()
        var authRetries = 0
        var backoffIdx = 0

        while !isCancelledOrClosed() {
            let online = isOnline
            condition.lock()
            let backgrounded = isBackgrounded
            condition.unlock()

            if !online {
                if backgrounded {
                    guard waitWhileBackgroundedIfNeeded(budget: &failureBudget) else {
                        return false
                    }
                    continue
                }
                let elapsed = failureBudget.advance(isBackgrounded: false, maxStepCap: 1.5)
                if elapsed > Self.maxFailureWindowSeconds {
                    setPermanentError("Offline > 60 detik saat mengambil metadata Drive.")
                    return false
                }
                emitStatus("Menunggu koneksi...")
                waitInterruptible(seconds: 0.5)
                continue
            }

            guard let token = tokenProvider.currentAccessToken(), !token.isEmpty else {
                let decision = handleRetryAction(
                    .unauthorized,
                    failedToken: nil,
                    failureBudget: &failureBudget,
                    authRetryCount: &authRetries,
                    transientRetryIndex: &backoffIdx
                )
                if case .retryNow = decision { continue }
                if case .permanentFailure(let msg) = decision { setPermanentError(msg) }
                return false
            }

            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(fileId)")!
            components.queryItems = [
                URLQueryItem(name: "fields", value: "id,name,size,mimeType"),
                URLQueryItem(name: "supportsAllDrives", value: "true")
            ]
            var request = URLRequest(url: components.url!)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let waitState = MetadataWaitState()

            let task = session.dataTask(with: request) { [weak self] data, response, error in
                guard let self = self else { return }
                self.condition.lock()
                waitState.data = data
                waitState.http = response as? HTTPURLResponse
                waitState.error = error
                waitState.done = true
                self.condition.broadcast()
                self.condition.unlock()
            }

            condition.lock()
            if isCancelled || isClosed || sizeMismatchReloadRequired {
                condition.unlock()
                return false
            }
            metadataTasksCount += 1
            activeMetadataTask = task
            condition.unlock()

            task.resume()

            let waitDeadline = Date().addingTimeInterval(25.0)
            condition.lock()
            while !waitState.done && !isCancelled && !isClosed && !sizeMismatchReloadRequired && Date() < waitDeadline {
                condition.wait(until: waitDeadline)
            }
            metadataTasksCount = max(0, metadataTasksCount - 1)
            if activeMetadataTask?.taskIdentifier == task.taskIdentifier {
                activeMetadataTask = nil
            }
            let abortedNow = isCancelled || isClosed || sizeMismatchReloadRequired
            let respDone = waitState.done
            let respData = waitState.data
            let respHTTP = waitState.http
            let respErr = waitState.error
            condition.unlock()

            if abortedNow {
                task.cancel()
                return false
            }

            if !respDone {
                task.cancel()
                let decision = handleRetryAction(
                    .backoffRetry("Metadata timeout"),
                    failedToken: token,
                    failureBudget: &failureBudget,
                    authRetryCount: &authRetries,
                    transientRetryIndex: &backoffIdx
                )
                if case .retryNow = decision { continue }
                if case .permanentFailure(let msg) = decision { setPermanentError(msg) }
                return false
            }

            if let err = respErr {
                if Self.isCancellationError(err) && isCancelledOrClosed() {
                    return false
                }
                let decision = handleRetryAction(
                    .backoffRetry("Metadata error: \(err.localizedDescription)"),
                    failedToken: token,
                    failureBudget: &failureBudget,
                    authRetryCount: &authRetries,
                    transientRetryIndex: &backoffIdx
                )
                if case .retryNow = decision { continue }
                if case .permanentFailure(let msg) = decision { setPermanentError(msg) }
                return false
            }

            let statusCode = respHTTP?.statusCode ?? 0
            if statusCode == 200, let data = respData {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let sizeStr = json["size"] as? String,
                   let parsedSize = Int64(sizeStr),
                   parsedSize >= 0 {
                    condition.lock()
                    if fileSize >= 0 && fileSize != parsedSize {
                        clearAllCachedBlocksLocked()
                    }
                    fileSize = parsedSize
                    hasVerifiedSizeFromServer = true
                    resolvedFileName = json["name"] as? String
                    pinnedTailBlockIndex = parsedSize > 0 ? (parsedSize - 1) / Self.blockSize : nil
                    condition.unlock()
                    emitStatus(nil)
                    return true
                }
                setPermanentError("Metadata Drive tidak memiliki ukuran file yang valid.")
                return false
            }

            let reason = Self.parseGoogleErrorReason(from: respData ?? Data())
            let outcome: TransferOutcome
            switch statusCode {
            case 401:
                outcome = .unauthorized
            case 403:
                if reason == "rateLimitExceeded" || reason == "userRateLimitExceeded" {
                    outcome = .backoffRetry("Metadata HTTP 403 rate limit")
                } else {
                    outcome = .fatal("Akses metadata ditolak (HTTP 403: \(reason ?? "forbidden")).")
                }
            case 404:
                outcome = .fatal("File tidak ditemukan di Google Drive (HTTP 404).")
            case 429, 500...599:
                outcome = .backoffRetry("Metadata HTTP \(statusCode)")
            default:
                outcome = .fatal("Gagal ambil metadata Drive (HTTP \(statusCode)).")
            }

            let decision = handleRetryAction(
                outcome,
                failedToken: token,
                failureBudget: &failureBudget,
                authRetryCount: &authRetries,
                transientRetryIndex: &backoffIdx
            )
            if case .retryNow = decision { continue }
            if case .permanentFailure(let msg) = decision { setPermanentError(msg) }
            return false
        }

        return false
    }

    // MARK: - Utilities

    private func clearAllCachedBlocksLocked() {
        transientBlocks.removeAll()
        pinnedHeadBlock = nil
        pinnedTailBlock = nil
    }

    private func isCancelledOrClosed() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return isCancelled || isClosed || sizeMismatchReloadRequired
    }

    /// Pauses retry/failure progress while app is backgrounded/suspended.
    /// Always wakes immediately on `cancel()`, `close()`, `sizeMismatchReloadRequired`, or foreground return.
    private func waitWhileBackgroundedIfNeeded(budget: inout ActiveFailureBudget) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard isBackgrounded else {
            return !(isCancelled || isClosed || sizeMismatchReloadRequired)
        }
        budget.pause()
        while isBackgrounded && !isCancelled && !isClosed && !sizeMismatchReloadRequired {
            condition.wait(until: Date().addingTimeInterval(0.5))
        }
        budget.pause()
        return !(isCancelled || isClosed || sizeMismatchReloadRequired)
    }

    private func notifyFileSizeChanged(_ newSize: Int64) {
        onFileSizeChanged?(newSize)
    }

    private static func isTransientRefreshError(_ error: Error) -> Bool {
        if case DriveTokenError.timedOut = error {
            return true
        }
        if case OAuthError.networkError = error {
            return true
        }
        if error is URLError {
            return true
        }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain || nsErr.domain == NSPOSIXErrorDomain
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if case DriveTokenError.cancelled = error {
            return true
        }
        if let urlErr = error as? URLError, urlErr.code == .cancelled {
            return true
        }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    private func setPermanentError(_ message: String) {
        condition.lock()
        permanentError = message
        condition.broadcast()
        condition.unlock()
        DiagnosticLogger.shared.log(.error, category: "DriveStream", "Permanent error: \(message)")
        emitStatus(message)
    }

    private func waitInterruptible(seconds: TimeInterval) {
        condition.lock()
        if !isCancelled && !isClosed && !sizeMismatchReloadRequired {
            condition.wait(until: Date().addingTimeInterval(seconds))
        }
        condition.unlock()
    }

    private func emitStatus(_ message: String?) {
        guard let handler = onStatusChange else { return }
        DispatchQueue.main.async {
            handler(message)
        }
    }

    private static func parseContentRange(_ header: String) -> (start: Int64, end: Int64, total: Int64?)? {
        // Expected format: "bytes 0-4194303/123456789" or "bytes 0-4194303/*"
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6)
        let slashParts = rest.split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2 else { return nil }

        let rangeParts = slashParts[0].split(separator: "-", maxSplits: 1)
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(rangeParts[1].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }

        let totalStr = slashParts[1].trimmingCharacters(in: .whitespaces)
        let total = (totalStr == "*") ? nil : Int64(totalStr)
        return (start, end, total)
    }

    private static func parseGoogleErrorReason(from data: Data) -> String? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errorObj = json["error"] as? [String: Any] else {
            return nil
        }
        if let errors = errorObj["errors"] as? [[String: Any]],
           let first = errors.first,
           let reason = first["reason"] as? String {
            return reason
        }
        return errorObj["status"] as? String
    }
}
