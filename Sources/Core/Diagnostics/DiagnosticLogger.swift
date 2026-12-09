import Foundation

enum DiagnosticLogLevel: String {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

struct DiagnosticLogSummary: Equatable {
    let directoryPath: String
    let fileCount: Int
    let totalBytes: Int64
}

final class DiagnosticLogger {
    static let shared = DiagnosticLogger()

    private let queue = DispatchQueue(label: "com.rafi.drivestream.logger", qos: .utility)
    private let fileManager = FileManager.default
    private let maxFileSizeBytes: UInt64 = 128 * 1024 // 128 KiB per file
    private let maxBackupFiles: Int = 1               // active + 1 rotated = 2 files max (256 KiB cap)
    private let maxRecentLines: Int = 150
    private let maxExportLines: Int = 1500

    private let logsDirectoryURL: URL
    private let activeLogURL: URL
    private let timestampFormatter: ISO8601DateFormatter
    private let exportNameFormatter: DateFormatter

    private var recentBuffer: [String] = []

    private static let redactionRules: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            // Authorization headers (Bearer or generic scheme)
            ("(?i)(\\bauthorization\\s*[:=]\\s*(?:bearer\\s+)?)[^\\s,;\"'\\]\\}]+", "$1[REDACTED]"),
            // Standalone Bearer tokens
            ("(?i)(\\bbearer\\s+)[A-Za-z0-9._~+/\\-]+=*", "$1[REDACTED]"),
            // Sensitive URL query or form parameters (with or without leading ? / &; strict word boundaries so statusCode=/codec=/persistenceKey= are preserved)
            ("(?i)((?:^|[?&\\s,;\"'])\\b(?:access_token|refresh_token|id_token|token|key|code|code_verifier|client_secret)\\b\\s*=\\s*)[^&\\s,;\"'\\]\\}]+", "$1[REDACTED]"),
            // Sensitive JSON string fields
            ("(?i)(\"(?:access_token|refresh_token|id_token|client_secret|authorization|code_verifier|email|emailAddress)\"\\s*:\\s*\")[^\"]+(\")", "$1[REDACTED]$2"),
            // Google OAuth access & refresh token formats
            ("\\bya29\\.[A-Za-z0-9._\\-]+", "[REDACTED_TOKEN]"),
            ("\\b1//[A-Za-z0-9_\\-]+", "[REDACTED_TOKEN]"),
            // Email addresses (PII)
            ("\\b[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}\\b", "[REDACTED_EMAIL]")
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                return nil
            }
            return (regex, template)
        }
    }()

    private init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        logsDirectoryURL = appSupport.appendingPathComponent("Logs", isDirectory: true)
        activeLogURL = logsDirectoryURL.appendingPathComponent("drivestream.log")

        timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        exportNameFormatter = DateFormatter()
        exportNameFormatter.locale = Locale(identifier: "en_US_POSIX")
        exportNameFormatter.dateFormat = "yyyyMMdd-HHmmss"

        try? fileManager.createDirectory(at: logsDirectoryURL, withIntermediateDirectories: true)
        loadInitialTailFromDisk()
    }

    static func redact(_ input: String) -> String {
        var sanitized = input
        for rule in redactionRules {
            let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
            sanitized = rule.regex.stringByReplacingMatches(
                in: sanitized,
                options: [],
                range: range,
                withTemplate: rule.template
            )
        }
        return sanitized
    }

    func log(_ level: DiagnosticLogLevel, category: String, _ message: String) {
        guard level != .debug else { return }
        let sanitized = Self.redact(message)
        let timestamp = timestampFormatter.string(from: Date())
        let singleLine = sanitized.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let formatted = "[\(timestamp)] [\(level.rawValue)] [\(category)] \(singleLine)"

        queue.async { [weak self] in
            self?.appendFormattedLineLocked(formatted)
        }
    }

    func logMPV(prefix: String, level: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let mappedLevel: DiagnosticLogLevel
        switch level.lowercased() {
        case "fatal", "error":
            mappedLevel = .error
        case "warn":
            mappedLevel = .warning
        case "info", "status":
            mappedLevel = .info
        default:
            mappedLevel = .debug
        }
        log(mappedLevel, category: "MPV/\(prefix)", trimmed)
    }

    func recentLines(limit: Int = 60) -> [String] {
        return queue.sync {
            let clamped = max(0, min(limit, recentBuffer.count))
            return Array(recentBuffer.suffix(clamped))
        }
    }

    func summary() -> DiagnosticLogSummary {
        return queue.sync {
            let urls = allLogFilesOrderedOldestFirstLocked()
            var total: Int64 = 0
            for url in urls {
                if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? NSNumber {
                    total += size.int64Value
                }
            }
            return DiagnosticLogSummary(
                directoryPath: logsDirectoryURL.path,
                fileCount: urls.count,
                totalBytes: total
            )
        }
    }

    func exportLogBundleURL() -> URL? {
        return queue.sync {
            let stamp = exportNameFormatter.string(from: Date())
            let exportURL = fileManager.temporaryDirectory
                .appendingPathComponent("DriveStream-Logs-\(stamp).txt")

            var output = Data()
            let header = "=== DriveStream Diagnostic Log Export (\(timestampFormatter.string(from: Date()))) ===\n\n"
            if let headerData = header.data(using: .utf8) {
                output.append(headerData)
            }

            let files = allLogFilesOrderedOldestFirstLocked()
            var collectedLines: [String] = []
            for url in files {
                if let content = try? String(contentsOf: url, encoding: .utf8) {
                    let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
                    collectedLines.append(contentsOf: lines)
                }
            }

            if collectedLines.isEmpty {
                if let emptyData = "(No log entries recorded yet.)\n".data(using: .utf8) {
                    output.append(emptyData)
                }
            } else {
                let tailLines: ArraySlice<String>
                if collectedLines.count > maxExportLines {
                    let skipped = collectedLines.count - maxExportLines
                    let note = "... (\(skipped) older log line(s) omitted; showing latest \(maxExportLines) lines) ...\n\n"
                    if let noteData = note.data(using: .utf8) {
                        output.append(noteData)
                    }
                    tailLines = collectedLines.suffix(maxExportLines)
                } else {
                    tailLines = collectedLines[...]
                }
                let joined = tailLines.joined(separator: "\n") + "\n"
                if let bodyData = joined.data(using: .utf8) {
                    output.append(bodyData)
                }
            }

            do {
                try output.write(to: exportURL, options: .atomic)
                return exportURL
            } catch {
                return nil
            }
        }
    }

    func flushSync() {
        queue.sync {}
    }

    // MARK: - Private Queue-Locked Helpers

    private func loadInitialTailFromDisk() {
        guard let content = try? String(contentsOf: activeLogURL, encoding: .utf8) else { return }
        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        recentBuffer = Array(lines.suffix(maxRecentLines))
    }

    private func appendFormattedLineLocked(_ line: String) {
        recentBuffer.append(line)
        if recentBuffer.count > maxRecentLines {
            recentBuffer.removeFirst(recentBuffer.count - maxRecentLines)
        }

        rotateIfNeededLocked()

        guard let data = (line + "\n").data(using: .utf8) else { return }
        if !fileManager.fileExists(atPath: activeLogURL.path) {
            fileManager.createFile(atPath: activeLogURL.path, contents: data)
            return
        }

        if let handle = try? FileHandle(forWritingTo: activeLogURL) {
            defer {
                try? handle.close()
            }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    private func rotateIfNeededLocked() {
        guard let attrs = try? fileManager.attributesOfItem(atPath: activeLogURL.path),
              let size = attrs[.size] as? NSNumber,
              size.uint64Value >= maxFileSizeBytes else {
            return
        }

        // Shift older backups: drivestream.1.log -> drivestream.2.log, etc.
        for index in stride(from: maxBackupFiles, through: 1, by: -1) {
            let dest = rotatedURL(index: index)
            if fileManager.fileExists(atPath: dest.path) {
                try? fileManager.removeItem(at: dest)
            }
            let src = index == 1 ? activeLogURL : rotatedURL(index: index - 1)
            if fileManager.fileExists(atPath: src.path) {
                try? fileManager.moveItem(at: src, to: dest)
            }
        }
    }

    private func rotatedURL(index: Int) -> URL {
        return logsDirectoryURL.appendingPathComponent("drivestream.\(index).log")
    }

    private func allLogFilesOrderedOldestFirstLocked() -> [URL] {
        var result: [URL] = []
        for index in stride(from: maxBackupFiles, through: 1, by: -1) {
            let url = rotatedURL(index: index)
            if fileManager.fileExists(atPath: url.path) {
                result.append(url)
            }
        }
        if fileManager.fileExists(atPath: activeLogURL.path) {
            result.append(activeLogURL)
        }
        return result
    }
}
