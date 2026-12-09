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

/// UIView hosting SafeCAMetalLayer as its backing layer for mpv `wid` rendering (PRD §5).
/// Explicitly recalculates `drawableSize` on every bounds/window/rotation change and notifies MPVEngine.
final class MetalLayerView: UIView {
    private static let counterLock = NSLock()
    private static var _liveCount: Int = 0

    static var liveInstanceCount: Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return _liveCount
    }

    var onDrawableSizeChanged: ((CGSize, Bool) -> Void)?

    private var lastAppliedBounds: CGSize = .zero
    private var lastAppliedDrawableSize: CGSize = .zero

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
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        metalLayer.contentsGravity = .resizeAspect
        metalLayer.framebufferOnly = true
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.backgroundColor = UIColor.black.cgColor

        syncDrawableSize(reason: "init")
        DiagnosticLogger.shared.log(.info, category: "MetalLayerView", "init (live=\(count), scale=\(scale))")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncDrawableSize(reason: "didMoveToWindow")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncDrawableSize(reason: "layoutSubviews")
    }

    /// Explicitly updates `contentsScale` and `drawableSize` in physical pixels inside a non-animated CATransaction.
    func syncDrawableSize(reason: String, forceNotify: Bool = false, immediate: Bool = false) {
        guard bounds.width.isFinite,
              bounds.height.isFinite,
              bounds.width > 1.0,
              bounds.height > 1.0 else {
            return
        }

        let scale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        let targetDrawable = CGSize(
            width: floor(bounds.width * scale),
            height: floor(bounds.height * scale)
        )
        guard targetDrawable.width > 1.0, targetDrawable.height > 1.0 else {
            return
        }

        let boundsChanged = (lastAppliedBounds != bounds.size)
        let drawableChanged = (lastAppliedDrawableSize != targetDrawable) || (metalLayer.drawableSize != targetDrawable)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = targetDrawable
        CATransaction.commit()

        if boundsChanged || drawableChanged {
            lastAppliedBounds = bounds.size
            lastAppliedDrawableSize = targetDrawable
            DiagnosticLogger.shared.log(
                .info,
                category: "MetalLayerView",
                String(
                    format: "Resize [%@] bounds=%.1fx%.1f scale=%.3f drawableSize=%.0fx%.0f (actual=%.0fx%.0f)",
                    reason,
                    bounds.width,
                    bounds.height,
                    scale,
                    targetDrawable.width,
                    targetDrawable.height,
                    metalLayer.drawableSize.width,
                    metalLayer.drawableSize.height
                )
            )
            onDrawableSizeChanged?(targetDrawable, immediate)
        } else if forceNotify {
            onDrawableSizeChanged?(targetDrawable, immediate)
        }
    }
}
