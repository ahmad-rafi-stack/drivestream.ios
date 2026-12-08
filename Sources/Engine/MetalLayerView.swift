import QuartzCore
import UIKit

/// CAMetalLayer subclass that ignores degenerate drawableSize <= 1x1 during rotation/layout transitions (PRD §5).
final class SafeCAMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get {
            return super.drawableSize
        }
        set {
            guard newValue.width.isFinite,
                  newValue.height.isFinite,
                  newValue.width > 1.0,
                  newValue.height > 1.0 else {
                return
            }
            super.drawableSize = newValue
        }
    }
}

/// UIView hosting SafeCAMetalLayer for mpv `wid` rendering (PRD §5).
/// Retained by MPVEngine for the entire lifetime of the mpv handle.
final class MetalLayerView: UIView {
    private static let counterLock = NSLock()
    private static var _liveCount: Int = 0

    static var liveInstanceCount: Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return _liveCount
    }

    override class var layerClass: AnyClass {
        return SafeCAMetalLayer.self
    }

    var metalLayer: CAMetalLayer {
        return layer as! CAMetalLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        Self.counterLock.lock()
        Self._liveCount = max(0, Self._liveCount - 1)
        let remaining = Self._liveCount
        Self.counterLock.unlock()
        DiagnosticLogger.shared.log(.info, category: "MetalLayerView", "deinit (live=\(remaining))")
    }

    private func commonInit() {
        Self.counterLock.lock()
        Self._liveCount += 1
        let count = Self._liveCount
        Self.counterLock.unlock()

        isUserInteractionEnabled = false
        backgroundColor = .black
        clipsToBounds = true

        let scale = UIScreen.main.nativeScale
        metalLayer.contentsScale = scale
        metalLayer.framebufferOnly = true
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.backgroundColor = UIColor.black.cgColor
        if bounds.width > 1.0 && bounds.height > 1.0 {
            metalLayer.frame = bounds
            metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        }

        DiagnosticLogger.shared.log(.info, category: "MetalLayerView", "init (live=\(count), scale=\(scale))")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        metalLayer.contentsScale = scale

        guard bounds.width > 1.0, bounds.height > 1.0 else {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        metalLayer.drawableSize = CGSize(
            width: floor(bounds.width * scale),
            height: floor(bounds.height * scale)
        )
        CATransaction.commit()
    }
}
