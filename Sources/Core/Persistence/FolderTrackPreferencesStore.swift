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

        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? decoder.decode([String: FolderTrackPreferences].self, from: data) {
            prefsByFolder = decoded
        }
    }

    func preferences(for folderId: String?) -> FolderTrackPreferences? {
        guard let folderId = folderId, !folderId.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return prefsByFolder[folderId]
    }

    func saveTrackSelection(folderId: String?, kind: TrackKind, track: MediaTrack?) {
        guard let folderId = folderId, !folderId.isEmpty else { return }
        guard kind == .audio || kind == .subtitle else { return }

        let pref = track.map { TrackPreference.from(track: $0) } ?? TrackPreference.disabled

        lock.lock()
        var current = prefsByFolder[folderId] ?? FolderTrackPreferences(audio: nil, subtitle: nil, updatedAt: Date())
        if kind == .audio {
            current.audio = pref
        } else {
            current.subtitle = pref
        }
        current.updatedAt = Date()
        prefsByFolder[folderId] = current
        let snapshot = prefsByFolder
        lock.unlock()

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
