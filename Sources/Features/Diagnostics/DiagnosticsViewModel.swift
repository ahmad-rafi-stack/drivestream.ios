import Combine
import Foundation
import Security
import UIKit

enum KeychainStatusKind: Equatable {
    case idle
    case success
    case notFound
    case error
}

final class DiagnosticsViewModel: ObservableObject {
    static let keychainTestAccount = "m0.persistence.probe"

    @Published private(set) var isProbingMPV: Bool = false
    @Published private(set) var mpvReport: MPVProbeReport?

    @Published private(set) var keychainLastAction: String = "Belum diuji"
    @Published private(set) var keychainStoredValue: String?
    @Published private(set) var keychainLastStatus: OSStatus?
    @Published private(set) var keychainLastStatusMessage: String = "-"
    @Published private(set) var keychainLastTimestamp: Date?

    @Published private(set) var logSummary: DiagnosticLogSummary = DiagnosticLogger.shared.summary()
    @Published private(set) var recentLogs: [String] = []
    @Published var exportErrorMessage: String?

    private var hasPerformedInitialLoad = false

    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    func onAppear() {
        guard !hasPerformedInitialLoad else {
            refreshLogPreview()
            return
        }
        hasPerformedInitialLoad = true
        runMPVProbe()
        readKeychainTestItem()
        refreshLogPreview()
    }

    func runMPVProbe() {
        guard !isProbingMPV else { return }
        isProbingMPV = true
        MPVProbe.shared.run { [weak self] report in
            guard let self = self else { return }
            self.isProbingMPV = false
            self.mpvReport = report
            self.refreshLogPreview()
        }
    }

    func writeKeychainTestItem() {
        let nowString = timeFormatter.string(from: Date())
        let shortId = String(UUID().uuidString.prefix(8))
        let payload = "M0-OK|\(shortId)|\(nowString)"

        let result = KeychainStore.shared.writeString(payload, account: Self.keychainTestAccount)
        keychainLastAction = "Tulis"
        keychainLastStatus = result.status
        keychainLastStatusMessage = result.statusMessage
        keychainLastTimestamp = result.timestamp
        if result.isSuccess {
            keychainStoredValue = payload
        }
        refreshLogPreview()
    }

    func readKeychainTestItem() {
        let result = KeychainStore.shared.readString(account: Self.keychainTestAccount)
        keychainLastAction = "Baca"
        keychainLastStatus = result.status
        keychainLastStatusMessage = result.statusMessage
        keychainLastTimestamp = result.timestamp
        keychainStoredValue = result.value
        refreshLogPreview()
    }

    func deleteKeychainTestItem() {
        let result = KeychainStore.shared.delete(account: Self.keychainTestAccount)
        keychainLastAction = "Hapus"
        keychainLastStatus = result.status
        keychainLastStatusMessage = result.statusMessage
        keychainLastTimestamp = result.timestamp
        if result.isSuccess || result.status == errSecItemNotFound {
            keychainStoredValue = nil
        }
        refreshLogPreview()
    }

    func refreshLogPreview() {
        logSummary = DiagnosticLogger.shared.summary()
        recentLogs = DiagnosticLogger.shared.recentLines(limit: 25)
    }

    func exportLogsViaShareSheet() {
        DiagnosticLogger.shared.log(.info, category: "Diagnostics", "User requested log export via Share Sheet")
        guard let fileURL = DiagnosticLogger.shared.exportLogBundleURL() else {
            exportErrorMessage = "Gagal menyiapkan file ekspor log."
            return
        }
        refreshLogPreview()
        presentShareSheet(items: [fileURL])
    }

    var keychainStatusKind: KeychainStatusKind {
        guard let status = keychainLastStatus else { return .idle }
        if status == errSecSuccess {
            return .success
        }
        if status == errSecItemNotFound {
            return .notFound
        }
        return .error
    }

    func formatTimestamp(_ date: Date?) -> String {
        guard let date = date else { return "-" }
        return timeFormatter.string(from: date)
    }

    private func presentShareSheet(items: [Any]) {
        guard let presenter = Self.topViewController() else {
            exportErrorMessage = "Tidak menemukan view controller aktif untuk Share Sheet."
            return
        }
        let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        presenter.present(activityVC, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first

        var current = keyWindow?.rootViewController
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }
}
