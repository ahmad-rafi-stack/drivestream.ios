import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let footprintMB = Double(SystemMetricsMonitor.currentPhysFootprintBytes()) / (1024.0 * 1024.0)
        SessionMarker.shared.markLaunch(currentFootprintMB: footprintMB)
        SystemMetricsMonitor.shared.refreshNow()
        ClipRecorderManager.cleanupOrphanedTempClips()

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let device = UIDevice.current
        DiagnosticLogger.shared.log(
            .info,
            category: "Lifecycle",
            "App launched v\(version) (\(build)) | \(device.model) | \(device.systemName) \(device.systemVersion) | RAM \(SystemMetricsMonitor.formatMB(ProcessInfo.processInfo.physicalMemory))"
        )
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        return OrientationLockManager.shared.supportedInterfaceOrientations
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        SystemMetricsMonitor.shared.refreshNow()
        let footprint = SystemMetricsMonitor.formatMB(SystemMetricsMonitor.currentPhysFootprintBytes())
        let available = SystemMetricsMonitor.formatMB(SystemMetricsMonitor.currentAvailableMemoryBytes())
        DiagnosticLogger.shared.log(
            .warning,
            category: "Memory",
            "Received memory warning | phys_footprint=\(footprint) available=\(available)"
        )
    }

    func applicationWillTerminate(_ application: UIApplication) {
        let footprintMB = Double(SystemMetricsMonitor.currentPhysFootprintBytes()) / (1024.0 * 1024.0)
        SessionMarker.shared.markCleanExit(currentFootprintMB: footprintMB)
        DiagnosticLogger.shared.log(.info, category: "Lifecycle", "App will terminate cleanly")
        DiagnosticLogger.shared.flushSync()
    }
}
