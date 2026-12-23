import Combine
import Foundation

enum PersistedSourceKind: String, Codable {
    case localFile
    case googleDrive
}

struct WatchRecord: Codable, Equatable, Identifiable {
    let accountId: String
    let fileId: String
    let parentFolderId: String?
    let fileName: String
    let position: Double
    let duration: Double
    let isWatched: Bool
    let lastPlayedAt: Date

    var id: String { "\(accountId)::\(fileId)" }

    var progressFraction: Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return max(0, min(1, position / duration))
    }
}

struct ActivePlayerSession: Codable, Equatable {
    let sourceKind: PersistedSourceKind
    let accountId: String
    let fileId: String
    let parentFolderId: String?
    let fileName: String
    let localBookmarkData: Data?
    let renderer: String
    let position: Double
    let duration: Double
    let audioTrackPref: String?
    let subTrackPref: String?
    let orientationMode: String
    let isScreenLocked: Bool
    let updatedAt: Date
}

final class ActiveSessionStore: ObservableObject {
    static let shared = ActiveSessionStore()

    @Published private(set) var activeSession: ActivePlayerSession?
    @Published private(set) var watchRecords: [WatchRecord] = []

    private let queue = DispatchQueue(label: "com.rafi.drivestream.persistence", qos: .utility)
    private let cacheLock = NSLock()
    private var watchRecordsCache: [String: WatchRecord] = [:]
    private var watchRecordsHadCorruptLoad = false
    private let fileManager = FileManager.default
    private let activeSessionURL: URL
    private let watchRecordsURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Persistence", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

        activeSessionURL = dir.appendingPathComponent("active_session.json")
        watchRecordsURL = dir.appendingPathComponent("watch_records.json")

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let loaded = loadActiveSessionFromDisk()
        activeSession = loaded
        watchRecordsCache = loadWatchRecordsFromDisk()
        watchRecords = sortedWatchRecordsLocked()
    }

    func reloadActiveSession() {
        let loaded = queue.sync { loadActiveSessionFromDisk() }
        publishActiveSession(loaded)
    }

    func saveActiveSession(_ session: ActivePlayerSession, sync: Bool = false) {
        let work = {
            if let data = try? self.encoder.encode(session) {
                try? data.write(to: self.activeSessionURL, options: .atomic)
            }
            self.publishActiveSession(session)
        }
        if sync {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    func clearActiveSession(sync: Bool = false) {
        let work = {
            if self.fileManager.fileExists(atPath: self.activeSessionURL.path) {
                try? self.fileManager.removeItem(at: self.activeSessionURL)
            }
            self.publishActiveSession(nil)
        }
        if sync {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    func saveWatchRecord(
        accountId: String,
        fileId: String,
        parentFolderId: String?,
        fileName: String,
        position: Double,
        duration: Double,
        sync: Bool = false
    ) {
        guard position.isFinite, position >= 0 else { return }
        let isWatched = duration.isFinite && duration > 10.0 && (position / duration) >= 0.90
        let record = WatchRecord(
            accountId: accountId,
            fileId: fileId,
            parentFolderId: parentFolderId,
            fileName: fileName,
            position: position,
            duration: duration.isFinite && duration > 0 ? duration : 0,
            isWatched: isWatched,
            lastPlayedAt: Date()
        )
        let key = "\(accountId)::\(fileId)"

        cacheLock.lock()
        watchRecordsCache[key] = record
        watchRecordsHadCorruptLoad = false
        let snapshotMap = watchRecordsCache
        let sortedList = sortedWatchRecordsLocked()
        cacheLock.unlock()

        publishWatchRecords(sortedList)

        let work = {
            if let data = try? self.encoder.encode(snapshotMap) {
                try? data.write(to: self.watchRecordsURL, options: .atomic)
            }
        }
        if sync {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    func deleteWatchRecord(accountId: String, fileId: String) {
        _ = deleteWatchRecords(ids: ["\(accountId)::\(fileId)"])
    }

    @discardableResult
    func deleteWatchRecords(ids: Set<String>) -> [(accountId: String, fileId: String)] {
        guard !ids.isEmpty else { return [] }
        cacheLock.lock()
        var removedPairs: [(accountId: String, fileId: String)] = []
        removedPairs.reserveCapacity(ids.count)
        for key in ids {
            if let removed = watchRecordsCache.removeValue(forKey: key) {
                removedPairs.append((accountId: removed.accountId, fileId: removed.fileId))
            }
        }
        guard !removedPairs.isEmpty else {
            cacheLock.unlock()
            return []
        }
        let skipEmptyOverwrite = watchRecordsHadCorruptLoad && watchRecordsCache.isEmpty
        let snapshotMap = watchRecordsCache
        let sortedList = sortedWatchRecordsLocked()
        cacheLock.unlock()

        publishWatchRecords(sortedList)
        guard !skipEmptyOverwrite else { return removedPairs }

        queue.async {
            if let data = try? self.encoder.encode(snapshotMap) {
                try? data.write(to: self.watchRecordsURL, options: .atomic)
            }
        }
        return removedPairs
    }

    func watchRecords(for accountId: String) -> [WatchRecord] {
        cacheLock.lock()
        let filtered = watchRecordsCache.values
            .filter { $0.accountId == accountId }
            .sorted { $0.lastPlayedAt > $1.lastPlayedAt }
        cacheLock.unlock()
        return filtered
    }

    func loadWatchRecord(accountId: String, fileId: String) -> WatchRecord? {
        let key = "\(accountId)::\(fileId)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return watchRecordsCache[key]
    }

    func updateWatchRecordFileName(accountId: String, fileId: String, newFileName: String) {
        let trimmed = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = "\(accountId)::\(fileId)"

        cacheLock.lock()
        guard let existing = watchRecordsCache[key], existing.fileName != trimmed else {
            cacheLock.unlock()
            return
        }
        watchRecordsCache[key] = WatchRecord(
            accountId: existing.accountId,
            fileId: existing.fileId,
            parentFolderId: existing.parentFolderId,
            fileName: trimmed,
            position: existing.position,
            duration: existing.duration,
            isWatched: existing.isWatched,
            lastPlayedAt: existing.lastPlayedAt
        )
        let snapshotMap = watchRecordsCache
        let sortedList = sortedWatchRecordsLocked()
        cacheLock.unlock()

        publishWatchRecords(sortedList)

        queue.async {
            if let data = try? self.encoder.encode(snapshotMap) {
                try? data.write(to: self.watchRecordsURL, options: .atomic)
            }
            if let session = self.loadActiveSessionFromDisk(),
               session.accountId == accountId,
               session.fileId == fileId,
               session.fileName != trimmed {
                let updatedSession = ActivePlayerSession(
                    sourceKind: session.sourceKind,
                    accountId: session.accountId,
                    fileId: session.fileId,
                    parentFolderId: session.parentFolderId,
                    fileName: trimmed,
                    localBookmarkData: session.localBookmarkData,
                    renderer: session.renderer,
                    position: session.position,
                    duration: session.duration,
                    audioTrackPref: session.audioTrackPref,
                    subTrackPref: session.subTrackPref,
                    orientationMode: session.orientationMode,
                    isScreenLocked: session.isScreenLocked,
                    updatedAt: session.updatedAt
                )
                if let data = try? self.encoder.encode(updatedSession) {
                    try? data.write(to: self.activeSessionURL, options: .atomic)
                }
                self.publishActiveSession(updatedSession)
            }
        }
    }

    func removeAllData(forAccountId accountId: String, sync: Bool = false) {
        cacheLock.lock()
        let keysToRemove = watchRecordsCache.compactMap { $0.value.accountId == accountId ? $0.key : nil }
        for key in keysToRemove {
            watchRecordsCache.removeValue(forKey: key)
        }
        let snapshotMap = watchRecordsCache
        let sortedList = sortedWatchRecordsLocked()
        cacheLock.unlock()

        publishWatchRecords(sortedList)

        let work = {
            if !keysToRemove.isEmpty, let data = try? self.encoder.encode(snapshotMap) {
                try? data.write(to: self.watchRecordsURL, options: .atomic)
            }
            if let existingSession = self.loadActiveSessionFromDisk(), existingSession.accountId == accountId {
                if self.fileManager.fileExists(atPath: self.activeSessionURL.path) {
                    try? self.fileManager.removeItem(at: self.activeSessionURL)
                }
                self.publishActiveSession(nil)
            } else {
                DispatchQueue.main.async {
                    if self.activeSession?.accountId == accountId {
                        self.activeSession = nil
                    }
                }
            }
        }
        if sync {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
        DiagnosticLogger.shared.log(
            .info,
            category: "Persistence",
            "Removed \(keysToRemove.count) watch record(s) and active session for account \(accountId)"
        )
    }

    private func loadActiveSessionFromDisk() -> ActivePlayerSession? {
        guard fileManager.fileExists(atPath: activeSessionURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: activeSessionURL)
            return try decoder.decode(ActivePlayerSession.self, from: data)
        } catch {
            JSONPersistenceGuard.backupCorruptFile(
                at: activeSessionURL,
                category: "Persistence",
                reason: error.localizedDescription
            )
            return nil
        }
    }

    private func loadWatchRecordsFromDisk() -> [String: WatchRecord] {
        guard fileManager.fileExists(atPath: watchRecordsURL.path) else { return [:] }
        do {
            let data = try Data(contentsOf: watchRecordsURL)
            let lossyMap = try decoder.decode([String: LossyDecodable<WatchRecord>].self, from: data)
            var valid: [String: WatchRecord] = [:]
            var skippedCount = 0
            for (key, wrapped) in lossyMap {
                if let record = wrapped.value {
                    valid[key] = record
                } else {
                    skippedCount += 1
                }
            }
            if skippedCount > 0 {
                JSONPersistenceGuard.backupCorruptFile(
                    at: watchRecordsURL,
                    category: "Persistence",
                    reason: "Skipped \(skippedCount) corrupt watch record entry(ies); preserved \(valid.count) valid"
                )
                if valid.isEmpty {
                    watchRecordsHadCorruptLoad = true
                }
            }
            return valid
        } catch {
            watchRecordsHadCorruptLoad = true
            JSONPersistenceGuard.backupCorruptFile(
                at: watchRecordsURL,
                category: "Persistence",
                reason: error.localizedDescription
            )
            return [:]
        }
    }

    private func sortedWatchRecordsLocked() -> [WatchRecord] {
        return watchRecordsCache.values.sorted { $0.lastPlayedAt > $1.lastPlayedAt }
    }

    private func publishWatchRecords(_ list: [WatchRecord]) {
        if Thread.isMainThread {
            watchRecords = list
        } else {
            DispatchQueue.main.async {
                self.watchRecords = list
            }
        }
    }

    private func publishActiveSession(_ session: ActivePlayerSession?) {
        if Thread.isMainThread {
            activeSession = session
        } else {
            DispatchQueue.main.async {
                self.activeSession = session
            }
        }
    }
}
