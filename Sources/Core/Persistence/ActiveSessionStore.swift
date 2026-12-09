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
        let key = "\(accountId)::\(fileId)"
        cacheLock.lock()
        watchRecordsCache.removeValue(forKey: key)
        let snapshotMap = watchRecordsCache
        let sortedList = sortedWatchRecordsLocked()
        cacheLock.unlock()

        publishWatchRecords(sortedList)

        queue.async {
            if let data = try? self.encoder.encode(snapshotMap) {
                try? data.write(to: self.watchRecordsURL, options: .atomic)
            }
        }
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
        guard let data = try? Data(contentsOf: activeSessionURL) else { return nil }
        return try? decoder.decode(ActivePlayerSession.self, from: data)
    }

    private func loadWatchRecordsFromDisk() -> [String: WatchRecord] {
        guard let data = try? Data(contentsOf: watchRecordsURL) else { return [:] }
        return (try? decoder.decode([String: WatchRecord].self, from: data)) ?? [:]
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
