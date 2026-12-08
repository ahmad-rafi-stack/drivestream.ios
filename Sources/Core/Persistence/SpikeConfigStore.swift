import Foundation

final class SpikeConfigStore {
    static let shared = SpikeConfigStore()

    private let defaults = UserDefaults.standard
    private let fileIdKey = "m05.spike.driveFileId"
    private let fileNameKey = "m05.spike.driveFileName"
    private let rendererKey = "m05.spike.renderer"
    private let lastLocalPathKey = "m05.spike.lastLocalName"
    private let lastLocalBookmarkKey = "m05.spike.lastLocalBookmark"
    private let tokenAccount = "m05.spike.accessToken"

    private init() {}

    var driveFileId: String {
        get { defaults.string(forKey: fileIdKey) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: fileIdKey) }
    }

    var driveFileName: String {
        get { defaults.string(forKey: fileNameKey) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: fileNameKey) }
    }

    var selectedRendererRaw: String {
        get { defaults.string(forKey: rendererKey) ?? "gpu-next" }
        set { defaults.set(newValue, forKey: rendererKey) }
    }

    var lastLocalFileName: String? {
        get { defaults.string(forKey: lastLocalPathKey) }
        set { defaults.set(newValue, forKey: lastLocalPathKey) }
    }

    var lastLocalBookmarkData: Data? {
        get { defaults.data(forKey: lastLocalBookmarkKey) }
        set { defaults.set(newValue, forKey: lastLocalBookmarkKey) }
    }

    func loadAccessToken() -> String {
        let result = KeychainStore.shared.readString(account: tokenAccount)
        return result.value ?? ""
    }

    func saveAccessToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            _ = KeychainStore.shared.delete(account: tokenAccount)
        } else {
            _ = KeychainStore.shared.writeString(trimmed, account: tokenAccount)
        }
    }
}
