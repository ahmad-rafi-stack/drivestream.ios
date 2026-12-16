import Combine
import UIKit

enum OrientationMode: Equatable {
    case free
    case landscape
    case pinned(UIInterfaceOrientation)

    var persistenceKey: String {
        switch self {
        case .free:
            return "free"
        case .landscape:
            return "landscape"
        case .pinned(let side):
            return "pinned:\(side.rawValue)"
        }
    }
}

/// Manages 3 orientation lock modes (`free`, `landscape`, `pinned(side)`) consistently on iOS 15 & iOS 16+ (PRD §9).
/// Reads active side strictly from `windowScene.interfaceOrientation` and guarantees non-empty orientation masks.
final class OrientationLockManager: ObservableObject {
    static let shared = OrientationLockManager()

    @Published private(set) var mode: OrientationMode = .free
    private weak var windowScene: UIWindowScene?

    private init() {}

    func attach(windowScene: UIWindowScene) {
        self.windowScene = windowScene
    }

    var currentInterfaceOrientation: UIInterfaceOrientation {
        if let scene = windowScene {
            return scene.interfaceOrientation
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first?.interfaceOrientation ?? .portrait
    }

    var currentLandscapeSide: UIInterfaceOrientation {
        let current = currentInterfaceOrientation
        if current == .landscapeLeft || current == .landscapeRight {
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
            case .portrait:
                return .portrait
            case .landscapeLeft:
                return .landscapeLeft
            case .landscapeRight:
                return .landscapeRight
            default:
                return .landscape
            }
        }
    }

    /// Freezes the screen to whichever orientation is currently active (used by Screen Lock so lying down never flips 180°).
    func pinCurrentOrientation(viewController: UIViewController? = nil, forceDeviceRotation: Bool = true) {
        let current = currentInterfaceOrientation
        let side: UIInterfaceOrientation
        switch current {
        case .portrait, .landscapeLeft, .landscapeRight:
            side = current
        default:
            side = .landscapeRight
        }
        applyMode(.pinned(side), forceDeviceRotation: forceDeviceRotation, viewController: viewController)
    }

    /// Toggles between Landscape lock and Portrait/Free mode (works even when Control Center Portrait Lock is ON).
    @discardableResult
    func toggleLandscapeRotation(viewController: UIViewController? = nil) -> OrientationMode {
        let current = currentInterfaceOrientation
        let isCurrentlyLandscape = (current == .landscapeLeft || current == .landscapeRight)
        if mode == .free && !isCurrentlyLandscape {
            applyMode(.landscape, viewController: viewController)
            return .landscape
        } else if mode == .landscape || isCurrentlyLandscape {
            applyMode(.free, forcePortraitOnFree: true, viewController: viewController)
            return .free
        } else {
            applyMode(.landscape, viewController: viewController)
            return .landscape
        }
    }

    func applyMode(
        _ newMode: OrientationMode,
        forcePortraitOnFree: Bool = false,
        forceDeviceRotation: Bool = true,
        viewController: UIViewController? = nil
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.applyMode(
                    newMode,
                    forcePortraitOnFree: forcePortraitOnFree,
                    forceDeviceRotation: forceDeviceRotation,
                    viewController: viewController
                )
            }
            return
        }

        mode = newMode
        let targetMask = supportedInterfaceOrientations

        if #available(iOS 16.0, *) {
            viewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if forceDeviceRotation {
                let requestMask: UIInterfaceOrientationMask
                if newMode == .free && forcePortraitOnFree {
                    requestMask = .portrait
                } else {
                    requestMask = targetMask
                }
                let activeScene = windowScene ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
                if let scene = activeScene {
                    let preferences = UIWindowScene.GeometryPreferences.iOS(
                        interfaceOrientations: requestMask
                    )
                    scene.requestGeometryUpdate(preferences) { error in
                        DiagnosticLogger.shared.log(
                            .warning,
                            category: "Orientation",
                            "requestGeometryUpdate failed: \(error.localizedDescription)"
                        )
                    }
                }
            }
        } else if forceDeviceRotation {
            if let deviceOrientation = targetDeviceOrientation(for: newMode, forcePortraitOnFree: forcePortraitOnFree) {
                UIDevice.current.setValue(deviceOrientation.rawValue, forKey: "orientation")
            }
            UIViewController.attemptRotationToDeviceOrientation()
        }

        DiagnosticLogger.shared.log(
            .info,
            category: "Orientation",
            "Applied orientation mode=\(newMode.persistenceKey) forceRotate=\(forceDeviceRotation) (activeInterface=\(currentInterfaceOrientation.rawValue))"
        )
    }

    /// PRD §9: Reset to free orientation ONLY when the presenting player VC is actually being dismissed.
    func resetToFreeIfDismissing(_ viewController: UIViewController) {
        guard viewController.isBeingDismissed else { return }
        applyMode(.free, forcePortraitOnFree: false, viewController: viewController)
    }

    private func targetDeviceOrientation(for mode: OrientationMode, forcePortraitOnFree: Bool) -> UIDeviceOrientation? {
        switch mode {
        case .free:
            return forcePortraitOnFree ? .portrait : nil
        case .landscape:
            let side = currentLandscapeSide
            // UIInterfaceOrientation.landscapeRight maps to UIDeviceOrientation.landscapeLeft and vice versa
            return side == .landscapeLeft ? .landscapeRight : .landscapeLeft
        case .pinned(let side):
            switch side {
            case .portrait:
                return .portrait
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
