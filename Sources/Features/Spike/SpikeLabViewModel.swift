import Combine
import Foundation
import UIKit
import UniformTypeIdentifiers

enum SpikeDriveAuthMode: String, CaseIterable, Identifiable {
    case oauthAccount = "Akun OAuth"
    case manualToken = "Token Manual"

    var id: String { rawValue }
}

final class SpikeLabViewModel: NSObject, ObservableObject, UIDocumentPickerDelegate {
    @Published var selectedRenderer: RendererOption {
        didSet {
            SpikeConfigStore.shared.selectedRendererRaw = selectedRenderer.rawValue
        }
    }

    @Published var driveAuthMode: SpikeDriveAuthMode = AccountStore.shared.activeAccount != nil ? .oauthAccount : .manualToken

    @Published var driveFileId: String {
        didSet {
            SpikeConfigStore.shared.driveFileId = driveFileId
        }
    }

    @Published var driveFileName: String {
        didSet {
            SpikeConfigStore.shared.driveFileName = driveFileName
        }
    }

    @Published var accessToken: String = ""
    @Published var simulateCorruptOnStart: Bool = false
    @Published var lastLocalFileName: String? = nil
    @Published var alertMessage: String? = nil

    @Published private(set) var liveVCCount: Int = 0
    @Published private(set) var liveEngineCount: Int = 0
    @Published private(set) var liveMetalCount: Int = 0

    override init() {
        let savedRenderer = RendererOption(rawValue: SpikeConfigStore.shared.selectedRendererRaw) ?? .gpuNext
        self.selectedRenderer = savedRenderer
        self.driveFileId = SpikeConfigStore.shared.driveFileId
        self.driveFileName = SpikeConfigStore.shared.driveFileName
        self.accessToken = SpikeConfigStore.shared.loadAccessToken()
        self.lastLocalFileName = SpikeConfigStore.shared.lastLocalFileName.map { SpikePlayerViewController.decodeDisplayName($0) }
        super.init()
        refreshInstanceCounters()
    }

    func saveAccessToken() {
        SpikeConfigStore.shared.saveAccessToken(accessToken)
    }

    func refreshInstanceCounters() {
        liveVCCount = SpikePlayerViewController.liveInstanceCount
        liveEngineCount = MPVEngine.liveInstanceCount
        liveMetalCount = MetalLayerView.liveInstanceCount
    }

    // MARK: - 0.5A Local File Picker

    func openLocalFilePicker() {
        guard let presenter = Self.topViewController() else {
            alertMessage = "Tidak menemukan view controller aktif untuk membuka Files."
            return
        }

        var types: [UTType] = [.movie, .video, .audiovisualContent, .data]
        if let mkvType = UTType(filenameExtension: "mkv") {
            types.insert(mkvType, at: 0)
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        presenter.present(picker, animated: true)
    }

    func replayLastLocalFile() {
        guard let bookmark = SpikeConfigStore.shared.lastLocalBookmarkData else {
            alertMessage = "Belum ada file lokal terakhir yang tersimpan."
            return
        }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            alertMessage = "Bookmark file lokal tidak dapat diakses lagi. Pilih ulang lewat Files."
            return
        }
        let savedRecord = ActiveSessionStore.shared.loadWatchRecord(accountId: "local", fileId: url.path)
        let startAt = savedRecord?.position ?? 0
        presentLocalPlayer(url: url, bookmarkData: bookmark, startAt: startAt)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let didAccess = url.startAccessingSecurityScopedResource()
        let bookmarkData = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        if didAccess {
            url.stopAccessingSecurityScopedResource()
        }

        let displayName = SpikePlayerViewController.decodeDisplayName(url.lastPathComponent)
        SpikeConfigStore.shared.lastLocalFileName = displayName
        if let bookmarkData = bookmarkData {
            SpikeConfigStore.shared.lastLocalBookmarkData = bookmarkData
        }
        lastLocalFileName = displayName

        let savedRecord = ActiveSessionStore.shared.loadWatchRecord(accountId: "local", fileId: url.path)
        let startAt = savedRecord?.position ?? 0
        presentLocalPlayer(url: url, bookmarkData: bookmarkData, startAt: startAt)
    }

    // MARK: - 0.5B Google Drive Spike (OAuth Active Account or Manual Token)

    func playGoogleDriveSpike(
        startAt: Double = 0,
        overrideFileId: String? = nil,
        overrideFileName: String? = nil,
        overrideRenderer: RendererOption? = nil,
        overrideAccountId: String? = nil
    ) {
        let trimmedFileId = (overrideFileId ?? driveFileId).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFileId.isEmpty else {
            alertMessage = "Masukkan Google Drive File ID terlebih dahulu."
            return
        }

        let displayName: String
        if let name = overrideFileName, !name.isEmpty {
            displayName = name
        } else if !driveFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            displayName = driveFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            displayName = "Drive (\(trimmedFileId.prefix(10))...)"
        }

        let useOAuth: Bool
        if let explicitAcc = overrideAccountId, explicitAcc != "spike-manual" {
            useOAuth = true
        } else {
            useOAuth = (driveAuthMode == .oauthAccount)
        }

        if useOAuth {
            let targetAccount: DriveAccount?
            if let explicitAcc = overrideAccountId, explicitAcc != "spike-manual" {
                targetAccount = AccountStore.shared.account(for: explicitAcc) ?? AccountStore.shared.activeAccount
            } else {
                targetAccount = AccountStore.shared.activeAccount
            }

            guard let account = targetAccount else {
                alertMessage = "Belum ada akun Google Drive aktif. Login dulu di tab Akun atau ganti ke mode Token Manual."
                return
            }
            guard !account.needsReauth else {
                alertMessage = "Akun \(account.email) perlu login ulang di tab Akun."
                return
            }

            let oauthProvider = AccountDriveTokenProvider(accountId: account.accountId)
            let ref = MediaRef(
                source: .drive(accountId: account.accountId, fileId: trimmedFileId),
                fileName: displayName
            )
            let playerVC = SpikePlayerViewController(
                item: ref,
                renderer: overrideRenderer ?? selectedRenderer,
                startAt: startAt,
                securityScopedURL: nil,
                driveTokenProvider: oauthProvider,
                spikeTokenProvider: nil
            ) { [weak self] in
                self?.schedulePostDismissCounterCheck()
            }
            presentPlayer(playerVC)
            return
        }

        let trimmedToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            alertMessage = "Masukkan Access Token Google Drive terlebih dahulu."
            return
        }

        saveAccessToken()

        let provider = ManualSpikeTokenProvider(initialToken: trimmedToken)
        if simulateCorruptOnStart {
            provider.setSimulateCorruptToken(true)
        }

        let ref = MediaRef(
            source: .drive(accountId: "spike-manual", fileId: trimmedFileId),
            fileName: displayName
        )
        let playerVC = SpikePlayerViewController(
            item: ref,
            renderer: overrideRenderer ?? selectedRenderer,
            startAt: startAt,
            securityScopedURL: nil,
            driveTokenProvider: provider,
            spikeTokenProvider: provider
        ) { [weak self] in
            self?.schedulePostDismissCounterCheck()
        }
        presentPlayer(playerVC)
    }

    // MARK: - Cold-Start / Jetsam Session Recovery (§6)

    func resumeActiveSession(_ session: ActivePlayerSession) {
        let renderer = RendererOption(rawValue: session.renderer) ?? selectedRenderer
        DiagnosticLogger.shared.log(
            .info,
            category: "SpikeRecovery",
            String(format: "Resuming cold-start session file=%@ at %.2fs (%@)", session.fileName, session.position, session.sourceKind.rawValue)
        )

        switch session.sourceKind {
        case .localFile:
            if let bookmark = session.localBookmarkData {
                var isStale = false
                if let url = try? URL(
                    resolvingBookmarkData: bookmark,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ) {
                    presentLocalPlayer(url: url, bookmarkData: bookmark, startAt: session.position, overrideRenderer: renderer)
                    return
                }
            }
            let fallbackURL = URL(fileURLWithPath: session.fileId)
            presentLocalPlayer(url: fallbackURL, bookmarkData: session.localBookmarkData, startAt: session.position, overrideRenderer: renderer)

        case .googleDrive:
            driveFileId = session.fileId
            driveFileName = session.fileName
            playGoogleDriveSpike(
                startAt: session.position,
                overrideFileId: session.fileId,
                overrideFileName: session.fileName,
                overrideRenderer: renderer,
                overrideAccountId: session.accountId
            )
        }
    }

    func dismissActiveSessionBanner() {
        ActiveSessionStore.shared.clearActiveSession(sync: false)
    }

    // MARK: - Presentation Helpers

    private func presentLocalPlayer(
        url: URL,
        bookmarkData: Data?,
        startAt: Double,
        overrideRenderer: RendererOption? = nil
    ) {
        let ref = MediaRef(
            source: .localFile(url),
            fileName: SpikePlayerViewController.decodeDisplayName(url.lastPathComponent),
            localBookmarkData: bookmarkData
        )
        let playerVC = SpikePlayerViewController(
            item: ref,
            renderer: overrideRenderer ?? selectedRenderer,
            startAt: startAt,
            securityScopedURL: url,
            spikeTokenProvider: nil
        ) { [weak self] in
            self?.schedulePostDismissCounterCheck()
        }
        presentPlayer(playerVC)
    }

    private func presentPlayer(_ vc: SpikePlayerViewController) {
        guard let presenter = Self.topViewController() else {
            alertMessage = "Tidak menemukan view controller aktif untuk menampilkan player."
            return
        }
        presenter.present(vc, animated: true) { [weak self] in
            self?.refreshInstanceCounters()
        }
    }

    private func schedulePostDismissCounterCheck() {
        refreshInstanceCounters()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.refreshInstanceCounters()
            ActiveSessionStore.shared.reloadActiveSession()
        }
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
