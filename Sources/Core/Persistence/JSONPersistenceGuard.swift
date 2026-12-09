import Foundation

/// Protects JSON persistence stores against silent data loss when a file on disk is corrupted.
/// - Copies unreadable/malformed files to `<stem>.corrupt.<timestamp>.json` (keeps at most 2 backups)
/// - Logs `.error` diagnostics
/// - Provides `LossyDecodable` for per-entry tolerant decoding (e.g. `WatchRecord` maps)
enum JSONPersistenceGuard {
    private static let maxBackupsPerFile = 2

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    static func backupCorruptFile(at url: URL, category: String, reason: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }

        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let stamp = stampFormatter.string(from: Date())
        var backupURL = dir.appendingPathComponent("\(stem).corrupt.\(stamp).json")
        if fm.fileExists(atPath: backupURL.path) {
            let suffix = String(UUID().uuidString.prefix(4))
            backupURL = dir.appendingPathComponent("\(stem).corrupt.\(stamp)-\(suffix).json")
        }

        do {
            try fm.copyItem(at: url, to: backupURL)
            DiagnosticLogger.shared.log(
                .error,
                category: category,
                "Corrupt JSON '\(url.lastPathComponent)' backed up to '\(backupURL.lastPathComponent)': \(reason)"
            )
            pruneOldBackups(in: dir, stem: stem, fileManager: fm)
        } catch {
            DiagnosticLogger.shared.log(
                .error,
                category: category,
                "Corrupt JSON '\(url.lastPathComponent)' (\(reason)); backup failed: \(error.localizedDescription)"
            )
        }
    }

    private static func pruneOldBackups(in dir: URL, stem: String, fileManager: FileManager) {
        let prefix = "\(stem).corrupt."
        guard let urls = try? fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }

        let matching = urls.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
        guard matching.count > maxBackupsPerFile else { return }

        let sortedOldestFirst = matching.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }

        let toRemove = sortedOldestFirst.prefix(matching.count - maxBackupsPerFile)
        for oldURL in toRemove {
            try? fileManager.removeItem(at: oldURL)
        }
    }
}

struct LossyDecodable<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) {
        do {
            value = try T(from: decoder)
        } catch {
            value = nil
        }
    }
}
