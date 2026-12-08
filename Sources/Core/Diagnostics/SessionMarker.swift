import Combine
import Foundation

enum SessionLifecycleState: String, Codable {
    case activeForeground
    case backgrounded
    case cleanExit
}

enum PreviousSessionOutcome: Equatable {
    case firstLaunch
    case cleanExit
    case terminatedInBackground
    case abnormalForeground

    var title: String {
        switch self {
        case .firstLaunch:
            return "Sesi Pertama (Normal)"
        case .cleanExit:
            return "Keluar Normal"
        case .terminatedInBackground:
            return "Dihentikan saat Background (Force Quit / Jetsam)"
        case .abnormalForeground:
            return "Berhenti Abnormal saat Aktif (Crash / Jetsam)"
        }
    }

    var isAbnormal: Bool {
        switch self {
        case .firstLaunch, .cleanExit:
            return false
        case .terminatedInBackground, .abnormalForeground:
            return true
        }
    }
}

struct SessionSnapshot: Codable, Equatable {
    let sessionId: String
    let state: SessionLifecycleState
    let startedAt: Date
    let updatedAt: Date
    let lastFootprintMB: Double
}

final class SessionMarker: ObservableObject {
    static let shared = SessionMarker()

    @Published private(set) var previousSession: SessionSnapshot?
    @Published private(set) var previousOutcome: PreviousSessionOutcome = .firstLaunch
    @Published private(set) var currentSession: SessionSnapshot?

    private let fileManager = FileManager.default
    private let markerURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Diagnostics", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        markerURL = dir.appendingPathComponent("session_marker.json")

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    func markLaunch(currentFootprintMB: Double) {
        let previous = loadSnapshot()
        let outcome: PreviousSessionOutcome

        if let prev = previous {
            switch prev.state {
            case .cleanExit:
                outcome = .cleanExit
            case .backgrounded:
                outcome = .terminatedInBackground
            case .activeForeground:
                outcome = .abnormalForeground
            }
        } else {
            outcome = .firstLaunch
        }

        let now = Date()
        let next = SessionSnapshot(
            sessionId: UUID().uuidString,
            state: .activeForeground,
            startedAt: now,
            updatedAt: now,
            lastFootprintMB: currentFootprintMB
        )

        saveSnapshot(next)
        publish(previous: previous, outcome: outcome, current: next)

        let level: DiagnosticLogLevel = outcome.isAbnormal ? .warning : .info
        if let prev = previous {
            DiagnosticLogger.shared.log(
                level,
                category: "Session",
                String(
                    format: "Previous session outcome: %@ (prevState=%@, lastFootprint=%.1f MB)",
                    outcome.title,
                    prev.state.rawValue,
                    prev.lastFootprintMB
                )
            )
        } else {
            DiagnosticLogger.shared.log(.info, category: "Session", "Previous session outcome: \(outcome.title)")
        }
    }

    func markForegroundActive(currentFootprintMB: Double) {
        updateCurrentState(.activeForeground, footprintMB: currentFootprintMB)
    }

    func markBackgrounded(currentFootprintMB: Double) {
        updateCurrentState(.backgrounded, footprintMB: currentFootprintMB)
    }

    func markCleanExit(currentFootprintMB: Double) {
        updateCurrentState(.cleanExit, footprintMB: currentFootprintMB)
    }

    private func updateCurrentState(_ state: SessionLifecycleState, footprintMB: Double) {
        let existing = currentSession ?? loadSnapshot()
        let startedAt = existing?.startedAt ?? Date()
        let sessionId = existing?.sessionId ?? UUID().uuidString
        let updated = SessionSnapshot(
            sessionId: sessionId,
            state: state,
            startedAt: startedAt,
            updatedAt: Date(),
            lastFootprintMB: footprintMB
        )
        saveSnapshot(updated)
        publish(previous: previousSession, outcome: previousOutcome, current: updated)
    }

    private func loadSnapshot() -> SessionSnapshot? {
        guard let data = try? Data(contentsOf: markerURL) else { return nil }
        return try? decoder.decode(SessionSnapshot.self, from: data)
    }

    private func saveSnapshot(_ snapshot: SessionSnapshot) {
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: markerURL, options: .atomic)
    }

    private func publish(
        previous: SessionSnapshot?,
        outcome: PreviousSessionOutcome,
        current: SessionSnapshot?
    ) {
        let apply = {
            self.previousSession = previous
            self.previousOutcome = outcome
            self.currentSession = current
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}
