import Foundation

struct TrackPreference: Codable, Equatable {
    let language: String?
    let title: String?
    let isDisabled: Bool

    static var disabled: TrackPreference {
        return TrackPreference(language: nil, title: nil, isDisabled: true)
    }

    static func from(track: MediaTrack) -> TrackPreference {
        return TrackPreference(
            language: Self.normalize(track.language),
            title: Self.normalize(track.title),
            isDisabled: false
        )
    }

    static func normalize(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

struct FolderTrackPreferences: Codable, Equatable {
    var audio: TrackPreference?
    var subtitle: TrackPreference?
    var updatedAt: Date
}

/// Persists per-folder audio & subtitle track preferences by language + title (never track ID) per PRD §8.
final class FolderTrackPreferencesStore {
    static let shared = FolderTrackPreferencesStore()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.rafi.drivestream.trackprefs", qos: .utility)
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var prefsByFolder: [String: FolderTrackPreferences] = [:]
    private var hadCorruptLoad = false

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Persistence", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("folder_track_prefs.json")

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if fm.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                prefsByFolder = try decoder.decode([String: FolderTrackPreferences].self, from: data)
            } catch {
                hadCorruptLoad = true
                JSONPersistenceGuard.backupCorruptFile(
                    at: fileURL,
                    category: "TrackPrefs",
                    reason: error.localizedDescription
                )
            }
        }
    }

    func preferences(accountId: String, folderId: String?) -> FolderTrackPreferences? {
        guard !accountId.isEmpty, let folderId = folderId, !folderId.isEmpty else { return nil }
        let scopedKey = Self.scopedKey(accountId: accountId, folderId: folderId)
        lock.lock()
        if let existing = prefsByFolder[scopedKey] {
            lock.unlock()
            return existing
        }
        // Lazy migration for legacy unscoped `folderId` keys from v0.5.x
        if let legacy = prefsByFolder.removeValue(forKey: folderId) {
            prefsByFolder[scopedKey] = legacy
            let snapshot = prefsByFolder
            lock.unlock()
            persistAsync(snapshot)
            return legacy
        }
        lock.unlock()
        return nil
    }

    func saveTrackSelection(accountId: String, folderId: String?, kind: TrackKind, track: MediaTrack?) {
        guard !accountId.isEmpty, let folderId = folderId, !folderId.isEmpty else { return }
        guard kind == .audio || kind == .subtitle else { return }

        let scopedKey = Self.scopedKey(accountId: accountId, folderId: folderId)
        let pref = track.map { TrackPreference.from(track: $0) } ?? TrackPreference.disabled

        lock.lock()
        var current = prefsByFolder[scopedKey]
            ?? prefsByFolder.removeValue(forKey: folderId)
            ?? FolderTrackPreferences(audio: nil, subtitle: nil, updatedAt: Date())
        if kind == .audio {
            current.audio = pref
        } else {
            current.subtitle = pref
        }
        current.updatedAt = Date()
        prefsByFolder[scopedKey] = current
        prefsByFolder.removeValue(forKey: folderId)
        hadCorruptLoad = false
        let snapshot = prefsByFolder
        lock.unlock()

        persistAsync(snapshot)
    }

    func renameFolderKey(accountId: String, fromFolderId: String, toFolderId: String) {
        guard !accountId.isEmpty,
              !fromFolderId.isEmpty,
              !toFolderId.isEmpty,
              fromFolderId != toFolderId else {
            return
        }
        let oldKey = Self.scopedKey(accountId: accountId, folderId: fromFolderId)
        let newKey = Self.scopedKey(accountId: accountId, folderId: toFolderId)

        lock.lock()
        guard let existing = prefsByFolder.removeValue(forKey: oldKey) else {
            lock.unlock()
            return
        }
        if let targetExisting = prefsByFolder[newKey], targetExisting.updatedAt > existing.updatedAt {
            // Preserve newer preferences already saved for the destination folder
        } else {
            prefsByFolder[newKey] = existing
        }
        let snapshot = prefsByFolder
        lock.unlock()

        persistAsync(snapshot)
    }

    func removeAll(forAccountId accountId: String) {
        guard !accountId.isEmpty else { return }
        let prefix = "\(accountId)::"
        lock.lock()
        let keysToRemove = prefsByFolder.keys.filter { $0.hasPrefix(prefix) }
        guard !keysToRemove.isEmpty else {
            lock.unlock()
            return
        }
        for key in keysToRemove {
            prefsByFolder.removeValue(forKey: key)
        }
        let snapshot = prefsByFolder
        lock.unlock()

        persistAsync(snapshot)
        DiagnosticLogger.shared.log(
            .info,
            category: "TrackPrefs",
            "Removed \(keysToRemove.count) folder track pref(s) for account \(accountId)"
        )
    }

    private static func scopedKey(accountId: String, folderId: String) -> String {
        return "\(accountId)::\(folderId)"
    }

    private func persistAsync(_ snapshot: [String: FolderTrackPreferences]) {
        queue.async { [encoder, fileURL] in
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    /// Matches a stored TrackPreference against a new video's track list by language + title.
    static func bestMatch(for pref: TrackPreference, in tracks: [MediaTrack]) -> MediaTrack? {
        guard !pref.isDisabled else { return nil }

        // 1. Exact match on both language & title
        if let lang = pref.language, let title = pref.title {
            if let exact = tracks.first(where: {
                TrackPreference.normalize($0.language) == lang && TrackPreference.normalize($0.title) == title
            }) {
                return exact
            }
        }

        // 2. Match on title alone
        if let title = pref.title {
            if let byTitle = tracks.first(where: { TrackPreference.normalize($0.title) == title }) {
                return byTitle
            }
        }

        // 3. Match on language alone
        if let lang = pref.language {
            if let byLang = tracks.first(where: { TrackPreference.normalize($0.language) == lang }) {
                return byLang
            }
        }

        return nil
    }
}
