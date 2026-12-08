import SwiftUI
import UIKit

final class OrientationAwareHostingController<Content: View>: UIHostingController<Content> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return OrientationLockManager.shared.supportedInterfaceOrientations
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        OrientationLockManager.shared.attach(windowScene: windowScene)

        let window = UIWindow(windowScene: windowScene)
        let rootViewController = OrientationAwareHostingController(rootView: DiagnosticsDashboardView())
        window.rootViewController = rootViewController
        self.window = window
        window.makeKeyAndVisible()

        DiagnosticLogger.shared.log(.info, category: "Lifecycle", "Scene connected and window visible")
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        DiagnosticLogger.shared.log(.info, category: "Lifecycle", "Scene will enter foreground")
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        SystemMetricsMonitor.shared.start()
        SystemMetricsMonitor.shared.refreshNow()
        let footprintMB = Double(SystemMetricsMonitor.currentPhysFootprintBytes()) / (1024.0 * 1024.0)
        SessionMarker.shared.markForegroundActive(currentFootprintMB: footprintMB)
        DiagnosticLogger.shared.log(.info, category: "Lifecycle", "Scene became active")
    }

    func sceneWillResignActive(_ scene: UIScene) {
        DiagnosticLogger.shared.log(.info, category: "Lifecycle", "Scene will resign active")
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        let footprintMB = Double(SystemMetricsMonitor.currentPhysFootprintBytes()) / (1024.0 * 1024.0)
        SessionMarker.shared.markBackgrounded(currentFootprintMB: footprintMB)
        SystemMetricsMonitor.shared.stop()
        DiagnosticLogger.shared.log(
            .info,
            category: "Lifecycle",
            String(format: "Scene entered background | phys_footprint=%.1f MB", footprintMB)
        )
        DiagnosticLogger.shared.flushSync()
    }
}
