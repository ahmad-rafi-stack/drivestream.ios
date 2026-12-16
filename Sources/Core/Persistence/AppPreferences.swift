import Combine
import Foundation

final class AppPreferences: ObservableObject {
    static let shared = AppPreferences()

    private let defaults = UserDefaults.standard
    private let brightnessVolKey = "prefs.enableBrightnessVolumeGestures"
    private let autoReopenJetsamKey = "prefs.autoReopenPlayerAfterJetsam"
    private let playerHUDKey = "prefs.showPlayerDiagnosticsHUD"
    private let autoSkipOPEDKey = "prefs.autoSkipOpeningEnding"
    private let showManualSkipOPKey = "prefs.showManualSkipOPButton"
    private let manualSkipOPSecondsKey = "prefs.manualSkipOPSeconds"

    static let supportedManualSkipDurations: [Int] = [80, 85, 90]

    @Published var enableBrightnessVolumeGestures: Bool {
        didSet { defaults.set(enableBrightnessVolumeGestures, forKey: brightnessVolKey) }
    }

    @Published var autoReopenPlayerAfterJetsam: Bool {
        didSet { defaults.set(autoReopenPlayerAfterJetsam, forKey: autoReopenJetsamKey) }
    }

    @Published var showPlayerDiagnosticsHUD: Bool {
        didSet { defaults.set(showPlayerDiagnosticsHUD, forKey: playerHUDKey) }
    }

    @Published var autoSkipOpeningEnding: Bool {
        didSet { defaults.set(autoSkipOpeningEnding, forKey: autoSkipOPEDKey) }
    }

    @Published var showManualSkipOPButton: Bool {
        didSet { defaults.set(showManualSkipOPButton, forKey: showManualSkipOPKey) }
    }

    @Published var manualSkipOPSeconds: Int {
        didSet {
            let valid = Self.supportedManualSkipDurations.contains(manualSkipOPSeconds) ? manualSkipOPSeconds : 85
            if manualSkipOPSeconds != valid {
                manualSkipOPSeconds = valid
                return
            }
            defaults.set(valid, forKey: manualSkipOPSecondsKey)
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
        self.autoSkipOpeningEnding = defaults.bool(forKey: autoSkipOPEDKey)
        if defaults.object(forKey: showManualSkipOPKey) == nil {
            self.showManualSkipOPButton = true
        } else {
            self.showManualSkipOPButton = defaults.bool(forKey: showManualSkipOPKey)
        }
        let savedSkipSec = defaults.integer(forKey: manualSkipOPSecondsKey)
        self.manualSkipOPSeconds = Self.supportedManualSkipDurations.contains(savedSkipSec) ? savedSkipSec : 85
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

    static func formatByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }
}
