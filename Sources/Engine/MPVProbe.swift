import Foundation
import Libmpv

struct MPVOptionProbeResult: Identifiable, Equatable {
    let id: String
    let optionName: String
    let optionValue: String
    let statusCode: Int32
    let errorMessage: String
    let isAccepted: Bool
}

struct MPVProbeReport: Equatable {
    let succeeded: Bool
    let errorSummary: String?
    let clientAPIVersion: String
    let mpvVersion: String
    let ffmpegVersion: String
    let libassVersion: String?
    let voResults: [MPVOptionProbeResult]
    let extraOptionResults: [MPVOptionProbeResult]
    let discoveredVOsFromHelp: [String]
    let forwardedLogCount: Int
    let probedAt: Date
    let durationMs: Int
}

/// M0 foundation probe: the ONLY file allowed to `import Libmpv`.
/// Always executes mpv_create / mpv_initialize / mpv_terminate_destroy on a background serial queue.
final class MPVProbe {
    static let shared = MPVProbe()

    private let probeQueue = DispatchQueue(label: "com.rafi.drivestream.mpv.probe", qos: .userInitiated)

    private init() {}

    func run(completion: @escaping (MPVProbeReport) -> Void) {
        probeQueue.async {
            let report = self.executeProbeOnBackgroundQueue()
            DispatchQueue.main.async {
                completion(report)
            }
        }
    }

    private func executeProbeOnBackgroundQueue() -> MPVProbeReport {
        precondition(!Thread.isMainThread, "MPVProbe must never run on the main thread")

        let startTime = Date()
        let rawAPIVersion = mpv_client_api_version()
        let apiMajor = rawAPIVersion >> 16
        let apiMinor = rawAPIVersion & 0xFFFF
        let apiVersionString = "\(apiMajor).\(apiMinor)"

        DiagnosticLogger.shared.log(.info, category: "MPVProbe", "Starting M0 libmpv probe (client API \(apiVersionString))")

        guard let handle = mpv_create() else {
            let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)
            DiagnosticLogger.shared.log(.error, category: "MPVProbe", "mpv_create() returned nil")
            return MPVProbeReport(
                succeeded: false,
                errorSummary: "mpv_create() mengembalikan nil",
                clientAPIVersion: apiVersionString,
                mpvVersion: "-",
                ffmpegVersion: "-",
                libassVersion: nil,
                voResults: [],
                extraOptionResults: [],
                discoveredVOsFromHelp: [],
                forwardedLogCount: 0,
                probedAt: Date(),
                durationMs: durationMs
            )
        }

        // Always terminate and destroy mpv handle on this background queue.
        defer {
            mpv_terminate_destroy(handle)
            DiagnosticLogger.shared.log(.info, category: "MPVProbe", "mpv_terminate_destroy() completed cleanly on background queue")
        }

        // Forward mpv internal logs to DiagnosticLogger.
        let logReqStatus = mpv_request_log_messages(handle, "v")
        if logReqStatus < 0 {
            DiagnosticLogger.shared.log(
                .warning,
                category: "MPVProbe",
                "mpv_request_log_messages failed: \(Self.errorString(logReqStatus))"
            )
        }

        var forwardedLogCount = 0
        var helpLines: [String] = []

        // Probe target VO options for M0.5 readiness (PRD §5).
        let voCandidates = ["gpu-next", "gpu", "libmpv"]
        let voResults: [MPVOptionProbeResult] = voCandidates.map { candidate in
            let code = mpv_set_option_string(handle, "vo", candidate)
            let msg = Self.errorString(code)
            let accepted = code >= 0
            DiagnosticLogger.shared.log(
                accepted ? .info : .warning,
                category: "MPVProbe",
                "Probe option vo=\(candidate) -> status=\(code) (\(msg))"
            )
            return MPVOptionProbeResult(
                id: "vo=\(candidate)",
                optionName: "vo",
                optionValue: candidate,
                statusCode: code,
                errorMessage: msg,
                isAccepted: accepted
            )
        }

        // Probe M0.5 MoltenVK & VideoToolbox options.
        let extraSpecs: [(String, String)] = [
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("hwdec", "videotoolbox,videotoolbox-copy")
        ]
        let extraResults: [MPVOptionProbeResult] = extraSpecs.map { key, value in
            let code = mpv_set_option_string(handle, key, value)
            let msg = Self.errorString(code)
            let accepted = code >= 0
            DiagnosticLogger.shared.log(
                accepted ? .info : .warning,
                category: "MPVProbe",
                "Probe option \(key)=\(value) -> status=\(code) (\(msg))"
            )
            return MPVOptionProbeResult(
                id: "\(key)=\(value)",
                optionName: key,
                optionValue: value,
                statusCode: code,
                errorMessage: msg,
                isAccepted: accepted
            )
        }

        // Ask mpv to emit compiled-in VO list into log messages (optional diagnostic detail).
        _ = mpv_set_option_string(handle, "vo", "help")
        Self.drainLogEvents(handle: handle, forwardedCount: &forwardedLogCount, helpLines: &helpLines)

        // Configure safe headless options before mpv_initialize for M0 probe.
        _ = mpv_set_option_string(handle, "vo", "null")
        _ = mpv_set_option_string(handle, "ao", "null")
        _ = mpv_set_option_string(handle, "config", "no")
        _ = mpv_set_option_string(handle, "ytdl", "no")
        _ = mpv_set_option_string(handle, "load-scripts", "no")

        let initStatus = mpv_initialize(handle)
        Self.drainLogEvents(handle: handle, forwardedCount: &forwardedLogCount, helpLines: &helpLines)

        if initStatus < 0 {
            let initErr = Self.errorString(initStatus)
            let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)
            DiagnosticLogger.shared.log(
                .error,
                category: "MPVProbe",
                "mpv_initialize() failed: status=\(initStatus) (\(initErr))"
            )
            return MPVProbeReport(
                succeeded: false,
                errorSummary: "mpv_initialize gagal: \(initErr) (\(initStatus))",
                clientAPIVersion: apiVersionString,
                mpvVersion: Self.getPropertyString(handle, "mpv-version") ?? "-",
                ffmpegVersion: Self.getPropertyString(handle, "ffmpeg-version") ?? "-",
                libassVersion: Self.getPropertyString(handle, "libass-version"),
                voResults: voResults,
                extraOptionResults: extraResults,
                discoveredVOsFromHelp: Self.parseDiscoveredVOs(from: helpLines),
                forwardedLogCount: forwardedLogCount,
                probedAt: Date(),
                durationMs: durationMs
            )
        }

        let mpvVersion = Self.getPropertyString(handle, "mpv-version") ?? "Unknown"
        let ffmpegVersion = Self.getPropertyString(handle, "ffmpeg-version") ?? "Unknown"
        let libassVersion = Self.getPropertyString(handle, "libass-version")

        Self.drainLogEvents(handle: handle, forwardedCount: &forwardedLogCount, helpLines: &helpLines)

        let discoveredVOs = Self.parseDiscoveredVOs(from: helpLines)
        let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)

        DiagnosticLogger.shared.log(
            .info,
            category: "MPVProbe",
            "Probe succeeded in \(durationMs) ms | mpv=\(mpvVersion) | ffmpeg=\(ffmpegVersion) | logs=\(forwardedLogCount)"
        )

        return MPVProbeReport(
            succeeded: true,
            errorSummary: nil,
            clientAPIVersion: apiVersionString,
            mpvVersion: mpvVersion,
            ffmpegVersion: ffmpegVersion,
            libassVersion: libassVersion,
            voResults: voResults,
            extraOptionResults: extraResults,
            discoveredVOsFromHelp: discoveredVOs,
            forwardedLogCount: forwardedLogCount,
            probedAt: Date(),
            durationMs: durationMs
        )
    }

    private static func drainLogEvents(
        handle: OpaquePointer,
        forwardedCount: inout Int,
        helpLines: inout [String]
    ) {
        var safetyCounter = 0
        while safetyCounter < 512 {
            safetyCounter += 1
            guard let eventPtr = mpv_wait_event(handle, 0) else { break }
            let eventId = eventPtr.pointee.event_id
            if eventId == MPV_EVENT_NONE {
                break
            }
            if eventId == MPV_EVENT_LOG_MESSAGE, let rawData = eventPtr.pointee.data {
                let msg = rawData.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                let prefix = msg.prefix.map { String(cString: $0) } ?? "mpv"
                let level = msg.level.map { String(cString: $0) } ?? "info"
                let text = msg.text.map { String(cString: $0) } ?? ""
                DiagnosticLogger.shared.logMPV(prefix: prefix, level: level, text: text)
                forwardedCount += 1
                helpLines.append(text)
            }
        }
    }

    private static func parseDiscoveredVOs(from lines: [String]) -> [String] {
        var found: [String] = []
        var seen = Set<String>()
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.contains(":") else { continue }
            let parts = trimmed.split(separator: ":", maxSplits: 1)
            guard let first = parts.first else { continue }
            let token = first.trimmingCharacters(in: .whitespaces)
            // VO help entries look like "  gpu-next        : Video output based on libplacebo"
            if !token.isEmpty,
               !token.contains(" "),
               token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
               !seen.contains(token) {
                seen.insert(token)
                found.append(token)
            }
        }
        return found
    }

    private static func getPropertyString(_ handle: OpaquePointer, _ name: String) -> String? {
        guard let cStr = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(cStr) }
        return String(cString: cStr)
    }

    private static func errorString(_ code: CInt) -> String {
        if let cStr = mpv_error_string(code) {
            return String(cString: cStr)
        }
        return "mpv error \(code)"
    }
}
