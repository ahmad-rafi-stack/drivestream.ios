import Foundation
import Security

struct KeychainResult<Value> {
    let value: Value?
    let status: OSStatus
    let statusMessage: String
    let timestamp: Date

    var isSuccess: Bool {
        return status == errSecSuccess
    }
}

final class KeychainStore {
    static let shared = KeychainStore()

    let service: String
    let accessGroup: String?

    init(service: String = "com.rafi.drivestream", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    func write(data: Data, account: String) -> KeychainResult<Void> {
        let now = Date()
        var query = baseQuery(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        var status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updateQuery = baseQuery(account: account)
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            status = SecItemUpdate(updateQuery as CFDictionary, attributesToUpdate as CFDictionary)
        }

        let message = Self.describeStatus(status)
        DiagnosticLogger.shared.log(
            status == errSecSuccess ? .info : .error,
            category: "Keychain",
            "WRITE account=\(account) bytes=\(data.count) OSStatus=\(status) (\(message))"
        )
        return KeychainResult(
            value: status == errSecSuccess ? () : nil,
            status: status,
            statusMessage: message,
            timestamp: now
        )
    }

    func writeString(_ string: String, account: String) -> KeychainResult<Void> {
        guard let data = string.data(using: .utf8) else {
            let status = errSecParam
            let message = Self.describeStatus(status)
            DiagnosticLogger.shared.log(
                .error,
                category: "Keychain",
                "WRITE account=\(account) failed UTF-8 encoding OSStatus=\(status)"
            )
            return KeychainResult(value: nil, status: status, statusMessage: message, timestamp: Date())
        }
        return write(data: data, account: account)
    }

    func readData(account: String) -> KeychainResult<Data> {
        let now = Date()
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        let message = Self.describeStatus(status)

        let data = (status == errSecSuccess) ? (item as? Data) : nil
        let logLevel: DiagnosticLogLevel = (status == errSecSuccess || status == errSecItemNotFound) ? .info : .error
        DiagnosticLogger.shared.log(
            logLevel,
            category: "Keychain",
            "READ account=\(account) bytes=\(data?.count ?? 0) OSStatus=\(status) (\(message))"
        )
        return KeychainResult(value: data, status: status, statusMessage: message, timestamp: now)
    }

    func readString(account: String) -> KeychainResult<String> {
        let dataResult = readData(account: account)
        guard dataResult.isSuccess, let data = dataResult.value else {
            return KeychainResult(
                value: nil,
                status: dataResult.status,
                statusMessage: dataResult.statusMessage,
                timestamp: dataResult.timestamp
            )
        }
        let decoded = String(data: data, encoding: .utf8)
        return KeychainResult(
            value: decoded,
            status: dataResult.status,
            statusMessage: dataResult.statusMessage,
            timestamp: dataResult.timestamp
        )
    }

    func delete(account: String) -> KeychainResult<Void> {
        let now = Date()
        let query = baseQuery(account: account)
        let status = SecItemDelete(query as CFDictionary)
        let message = Self.describeStatus(status)

        let logLevel: DiagnosticLogLevel = (status == errSecSuccess || status == errSecItemNotFound) ? .info : .error
        DiagnosticLogger.shared.log(
            logLevel,
            category: "Keychain",
            "DELETE account=\(account) OSStatus=\(status) (\(message))"
        )
        return KeychainResult(
            value: status == errSecSuccess ? () : nil,
            status: status,
            statusMessage: message,
            timestamp: now
        )
    }

    static func describeStatus(_ status: OSStatus) -> String {
        if status == errSecSuccess {
            return "errSecSuccess"
        }
        if status == errSecItemNotFound {
            return "errSecItemNotFound"
        }
        if let cfMessage = SecCopyErrorMessageString(status, nil) as String? {
            return cfMessage
        }
        return "OSStatus(\(status))"
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}
