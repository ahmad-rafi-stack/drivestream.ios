import Combine
import Foundation

struct HiddenFolderRecord: Codable, Equatable, Identifiable {
    let accountId: String
    let folderId: String
    let folderName: String
    let hiddenAt: Date

    var id: String { "\(accountId)::\(folderId)" }
}

/// Locally hides non-media Drive folders per account without modifying Google Drive.
final class HiddenFoldersStore: ObservableObject {
    static let shared = HiddenFoldersStore()

    @Published private(set) var hiddenFolders: [HiddenFolderRecord] = []

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.rafi.drivestream.hiddenfolders", qos: .utility)
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var hiddenFoldersBacking: [HiddenFolderRecord] = []
    private var hiddenIdSet: Set<String> = []
    private var hadCorruptLoad = false

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Persistence", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("hidden_folders.json")

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if fm.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try decoder.decode([HiddenFolderRecord].self, from: data)
                hiddenFoldersBacking = decoded
                hiddenIdSet = Set(decoded.map { $0.id })
                hiddenFolders = decoded
            } catch {
                hadCorruptLoad = true
                JSONPersistenceGuard.backupCorruptFile(
                    at: fileURL,
                    category: "HiddenFolders",
                    reason: error.localizedDescription
                )
            }
        }
    }

    func isHidden(accountId: String, folderId: String) -> Bool {
        let key = "\(accountId)::\(folderId)"
        lock.lock()
        defer { lock.unlock() }
        return hiddenIdSet.contains(key)
    }

    func hiddenFolders(for accountId: String) -> [HiddenFolderRecord] {
        lock.lock()
        let list = hiddenFoldersBacking.filter { $0.accountId == accountId }
        lock.unlock()
        return list.sorted { $0.folderName.localizedStandardCompare($1.folderName) == .orderedAscending }
    }

    func hideFolder(accountId: String, folderId: String, name: String) {
        let key = "\(accountId)::\(folderId)"
        lock.lock()
        guard !hiddenIdSet.contains(key) else {
            lock.unlock()
            return
        }
        let record = HiddenFolderRecord(
            accountId: accountId,
            folderId: folderId,
            folderName: name,
            hiddenAt: Date()
        )
        var updated = hiddenFoldersBacking
        updated.append(record)
        hiddenFoldersBacking = updated
        hiddenIdSet.insert(key)
        hadCorruptLoad = false
        lock.unlock()

        persistAndPublish(updated)
        DiagnosticLogger.shared.log(.info, category: "HiddenFolders", "Hid folder '\(name)' (\(folderId))")
    }

    func unhideFolder(accountId: String, folderId: String) {
        let key = "\(accountId)::\(folderId)"
        lock.lock()
        guard hiddenIdSet.remove(key) != nil else {
            lock.unlock()
            return
        }
        let updated = hiddenFoldersBacking.filter { $0.id != key }
        hiddenFoldersBacking = updated
        let skipEmptyOverwrite = hadCorruptLoad && updated.isEmpty
        lock.unlock()

        if !skipEmptyOverwrite {
            persistAndPublish(updated)
        } else {
            publishOnMain(updated)
        }
        DiagnosticLogger.shared.log(.info, category: "HiddenFolders", "Unhid folder \(folderId)")
    }

    func removeAll(forAccountId accountId: String) {
        lock.lock()
        let removedCount = hiddenFoldersBacking.filter { $0.accountId == accountId }.count
        guard removedCount > 0 else {
            lock.unlock()
            return
        }
        let updated = hiddenFoldersBacking.filter { $0.accountId != accountId }
        hiddenFoldersBacking = updated
        hiddenIdSet = Set(updated.map { $0.id })
        lock.unlock()

        persistAndPublish(updated)
        DiagnosticLogger.shared.log(.info, category: "HiddenFolders", "Removed \(removedCount) hidden folder(s) for account \(accountId)")
    }

    private func persistAndPublish(_ updated: [HiddenFolderRecord]) {
        queue.async { [encoder, fileURL] in
            if let data = try? encoder.encode(updated) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
        publishOnMain(updated)
    }

    private func publishOnMain(_ updated: [HiddenFolderRecord]) {
        if Thread.isMainThread {
            hiddenFolders = updated
        } else {
            DispatchQueue.main.async {
                self.hiddenFolders = updated
            }
        }
    }
}
