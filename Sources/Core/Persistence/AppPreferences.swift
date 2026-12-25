import Combine
import Foundation

final class AppPreferences: ObservableObject {
    static let shared = AppPreferences()

    private let defaults = UserDefaults.standard
    private let brightnessVolKey = "prefs.enableBrightnessVolumeGestures"
    private let autoReopenJetsamKey = "prefs.autoReopenPlayerAfterJetsam"
    private let playerHUDKey = "prefs.showPlayerDiagnosticsHUD"
    private let subtitleStyleKey = "prefs.subtitleStyle"

    @Published var enableBrightnessVolumeGestures: Bool {
        didSet { defaults.set(enableBrightnessVolumeGestures, forKey: brightnessVolKey) }
    }

    @Published var autoReopenPlayerAfterJetsam: Bool {
        didSet { defaults.set(autoReopenPlayerAfterJetsam, forKey: autoReopenJetsamKey) }
    }

    @Published var showPlayerDiagnosticsHUD: Bool {
        didSet { defaults.set(showPlayerDiagnosticsHUD, forKey: playerHUDKey) }
    }

    @Published var subtitleStyle: SubtitleStyleSettings {
        didSet {
            if let data = try? JSONEncoder().encode(subtitleStyle) {
                defaults.set(data, forKey: subtitleStyleKey)
            }
        }
    }

    private init() {
        if defaults.object(forKey: brightnessVolKey) == nil {
            self.enableBrightnessVolumeGestures = true
        } else {
            self.enableBrightnessVolumeGestures = defaults.bool(forKey: brightnessVolKey)
        }
        self.autoReopenPlayerAfterJetsam = defaults.bool(forKey: autoReopenJetsamKey)
        self.showPlayerDiagnosticsHUD = defaults.bool(forKey: playerHUDKey)
        if let data = defaults.data(forKey: subtitleStyleKey),
           let decoded = try? JSONDecoder().decode(SubtitleStyleSettings.self, from: data) {
            self.subtitleStyle = decoded
        } else {
            self.subtitleStyle = .default
        }
    }

    static func decodeDisplayName(_ name: String) -> String {
        let firstPass = name.removingPercentEncoding ?? name
        if firstPass.contains("%"), let secondPass = firstPass.removingPercentEncoding {
            return secondPass
        }
        return firstPass
    }

    static func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatSignedSeekDelta(_ deltaSeconds: Double) -> String {
        guard deltaSeconds.isFinite else { return "+00:00" }
        let total = Int(deltaSeconds.rounded())
        let sign = total < 0 ? "-" : "+"
        let absSec = abs(total)
        let h = absSec / 3600
        let m = (absSec % 3600) / 60
        let s = absSec % 60
        if h > 0 {
            return String(format: "%@%d:%02d:%02d", sign, h, m, s)
        }
        return String(format: "%@%02d:%02d", sign, m, s)
    }

    static func formatRemainingTime(position: Double, duration: Double) -> String {
        guard duration.isFinite, duration > 0 else { return "" }
        let remaining = max(0, duration - max(0, position))
        let mins = Int(ceil(remaining / 60.0))
        if mins >= 60 {
            let h = mins / 60
            let m = mins % 60
            return m > 0 ? "Sisa \(h) jam \(m) mnt" : "Sisa \(h) jam"
        }
        if mins <= 1 {
            return "Sisa < 1 mnt"
        }
        return "Sisa \(mins) mnt"
    }

    private static let byteFormatterLock = NSLock()
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func formatByteCount(_ bytes: Int64) -> String {
        byteFormatterLock.lock()
        defer { byteFormatterLock.unlock() }
        return byteFormatter.string(fromByteCount: max(0, bytes))
    }
}
