import Combine
import UIKit

enum OrientationMode: Equatable {
    case free
    case landscape
    case pinned(UIInterfaceOrientation)
}

final class OrientationLockManager: ObservableObject {
    static let shared = OrientationLockManager()

    @Published private(set) var mode: OrientationMode = .free
    private weak var windowScene: UIWindowScene?

    private init() {}

    func attach(windowScene: UIWindowScene) {
        self.windowScene = windowScene
    }

    var currentLandscapeSide: UIInterfaceOrientation {
        if let current = windowScene?.interfaceOrientation,
           current == .landscapeLeft || current == .landscapeRight {
            return current
        }
        return .landscapeRight
    }

    /// Always returns a non-empty mask so AppDelegate and UIViewController never have an empty intersection.
    var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        switch mode {
        case .free:
            return .allButUpsideDown
        case .landscape:
            return .landscape
        case .pinned(let side):
            switch side {
            case .landscapeLeft:
                return .landscapeLeft
            case .landscapeRight:
                return .landscapeRight
            default:
                return .landscape
            }
        }
    }

    func applyMode(_ newMode: OrientationMode, viewController: UIViewController? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.applyMode(newMode, viewController: viewController)
            }
            return
        }

        mode = newMode
        let targetMask = supportedInterfaceOrientations

        if #available(iOS 16.0, *) {
            viewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if let scene = windowScene {
                let preferences = UIWindowScene.GeometryPreferences.iOS(
                    interfaceOrientations: targetMask
                )
                scene.requestGeometryUpdate(preferences) { error in
                    DiagnosticLogger.shared.log(
                        .warning,
                        category: "Orientation",
                        "requestGeometryUpdate failed: \(error.localizedDescription)"
                    )
                }
            }
        } else {
            if let deviceOrientation = targetDeviceOrientation(for: newMode) {
                UIDevice.current.setValue(deviceOrientation.rawValue, forKey: "orientation")
            }
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    /// PRD §9: Reset to free orientation only when the presenting player VC is actually being dismissed.
    func resetToFreeIfDismissing(_ viewController: UIViewController) {
        guard viewController.isBeingDismissed else { return }
        applyMode(.free, viewController: viewController)
    }

    private func targetDeviceOrientation(for mode: OrientationMode) -> UIDeviceOrientation? {
        switch mode {
        case .free:
            return nil
        case .landscape:
            return currentLandscapeSide == .landscapeLeft ? .landscapeRight : .landscapeLeft
        case .pinned(let side):
            switch side {
            case .landscapeLeft:
                return .landscapeRight
            case .landscapeRight:
                return .landscapeLeft
            default:
                return .landscapeLeft
            }
        }
    }
}
