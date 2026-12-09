import UIKit

/// YouTube-style video scrubber control (PRD §9 & §16 M3):
/// - Minimum 44 pt vertical touch area with slim 3 pt visual track (expands to 6 pt while dragging)
/// - Supports direct tap anywhere on the track as well as smooth 60fps dragging with floating time capsule
/// - Paused Throttled Keyframe Preview: coalesces preview seeks every ~0.35s while paused (0 audio stutter), commits 1 exact seek on release
/// - Anti-jumpback state machine: locks thumb to `lockedSeekTarget` on release until playback catches up (or 3.5s timeout)
final class CustomScrubberControl: UIControl {
    var onScrubBegan: (() -> Void)?
    var onPreviewChanged: ((Double, CGFloat) -> Void)?
    var onPreviewSeekRequested: ((Double) -> Void)?
    var onScrubEnded: ((Double) -> Void)?
    var onScrubCancelled: (() -> Void)?

    private(set) var duration: Double = 0
    private(set) var currentTime: Double = 0
    private(set) var isScrubbing: Bool = false

    private var preScrubTime: Double = 0
    private var lockedSeekTarget: Double?
    private var lockReleaseWorkItem: DispatchWorkItem?
    private var lastPreviewSeekSentAt: TimeInterval = 0
    private var pendingPreviewSeekTarget: Double?
    private var previewSeekTimer: Timer?
    private let previewSeekInterval: TimeInterval = 0.35

    private let trackBackgroundLayer = CALayer()
    private let progressLayer = CALayer()
    private let thumbLayer = CALayer()

    private let idleTrackHeight: CGFloat = 3.0
    private let activeTrackHeight: CGFloat = 6.0
    private let idleThumbDiameter: CGFloat = 12.0
    private let activeThumbDiameter: CGFloat = 16.0

    override var intrinsicContentSize: CGSize {
        return CGSize(width: UIView.noIntrinsicMetric, height: 44.0)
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
        previewSeekTimer?.invalidate()
        lockReleaseWorkItem?.cancel()
    }

    private func commonInit() {
        backgroundColor = .clear
        isExclusiveTouch = true

        trackBackgroundLayer.backgroundColor = UIColor.white.withAlphaComponent(0.32).cgColor
        progressLayer.backgroundColor = UIColor.systemRed.cgColor
        thumbLayer.backgroundColor = UIColor.white.cgColor
        thumbLayer.shadowColor = UIColor.black.cgColor
        thumbLayer.shadowOpacity = 0.45
        thumbLayer.shadowRadius = 2.5
        thumbLayer.shadowOffset = CGSize(width: 0, height: 1)

        layer.addSublayer(trackBackgroundLayer)
        layer.addSublayer(progressLayer)
        layer.addSublayer(thumbLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateLayerFrames(animated: false)
    }

    // MARK: - External State Updates

    func update(position: Double, duration: Double) {
        if duration.isFinite && duration > 0 {
            self.duration = duration
        }

        // Anti-jumpback: while dragging or waiting for a recent seek to settle, ignore stale time-pos updates
        guard !isScrubbing else { return }

        if let locked = lockedSeekTarget {
            if abs(position - locked) <= 2.2 {
                lockedSeekTarget = nil
                lockReleaseWorkItem?.cancel()
                lockReleaseWorkItem = nil
            } else {
                return
            }
        }

        if position.isFinite && position >= 0 {
            self.currentTime = self.duration > 0 ? min(position, self.duration) : position
            updateLayerFrames(animated: false)
        }
    }

    func lockToTarget(_ target: Double) {
        let clamped = clampTime(target)
        currentTime = clamped
        lockedSeekTarget = clamped
        scheduleLockReleaseTimeout()
        updateLayerFrames(animated: false)
    }

    func releaseSeekLock() {
        guard !isScrubbing else { return }
        lockReleaseWorkItem?.cancel()
        lockReleaseWorkItem = nil
        lockedSeekTarget = nil
    }

    func cancelActiveScrub() {
        guard isScrubbing else { return }
        previewSeekTimer?.invalidate()
        previewSeekTimer = nil
        pendingPreviewSeekTarget = nil
        isScrubbing = false
        lockedSeekTarget = nil
        lockReleaseWorkItem?.cancel()
        lockReleaseWorkItem = nil
        currentTime = preScrubTime
        updateLayerFrames(animated: true)
        onScrubCancelled?()
    }

    func reset() {
        previewSeekTimer?.invalidate()
        previewSeekTimer = nil
        pendingPreviewSeekTarget = nil
        lockReleaseWorkItem?.cancel()
        lockReleaseWorkItem = nil
        lockedSeekTarget = nil
        isScrubbing = false
        preScrubTime = 0
        duration = 0
        currentTime = 0
        updateLayerFrames(animated: false)
    }

    // MARK: - Touch Tracking (Supports Direct Tap & 60fps Drag)

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard duration > 0 else { return false }
        preScrubTime = currentTime
        isScrubbing = true
        lockedSeekTarget = nil
        lockReleaseWorkItem?.cancel()
        lockReleaseWorkItem = nil
        onScrubBegan?()

        let target = timeForTouch(touch)
        currentTime = target
        updateLayerFrames(animated: true)
        onPreviewChanged?(target, thumbCenterX(for: target))
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard duration > 0 else { return false }
        let target = timeForTouch(touch)
        currentTime = target
        updateLayerFrames(animated: false)
        onPreviewChanged?(target, thumbCenterX(for: target))
        dispatchThrottledPreviewSeek(target)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        guard isScrubbing else { return }
        previewSeekTimer?.invalidate()
        previewSeekTimer = nil
        pendingPreviewSeekTarget = nil

        let finalTarget = touch.map { timeForTouch($0) } ?? currentTime
        currentTime = finalTarget
        lockedSeekTarget = finalTarget
        isScrubbing = false

        onPreviewChanged?(finalTarget, thumbCenterX(for: finalTarget))
        onScrubEnded?(finalTarget)
        scheduleLockReleaseTimeout()
        updateLayerFrames(animated: true)
    }

    override func cancelTracking(with event: UIEvent?) {
        cancelActiveScrub()
    }

    // MARK: - Preview Seek Throttling & Lock Timeout

    private func dispatchThrottledPreviewSeek(_ target: Double) {
        let now = CACurrentMediaTime()
        if now - lastPreviewSeekSentAt >= previewSeekInterval {
            lastPreviewSeekSentAt = now
            pendingPreviewSeekTarget = nil
            onPreviewSeekRequested?(target)
        } else {
            pendingPreviewSeekTarget = target
            if previewSeekTimer == nil {
                let remaining = max(0.05, previewSeekInterval - (now - lastPreviewSeekSentAt))
                previewSeekTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
                    guard let self = self else { return }
                    self.previewSeekTimer = nil
                    if self.isScrubbing, let latest = self.pendingPreviewSeekTarget {
                        self.pendingPreviewSeekTarget = nil
                        self.lastPreviewSeekSentAt = CACurrentMediaTime()
                        self.onPreviewSeekRequested?(latest)
                    }
                }
            }
        }
    }

    private func scheduleLockReleaseTimeout() {
        lockReleaseWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.lockedSeekTarget = nil
        }
        lockReleaseWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }

    // MARK: - Geometry & Rendering

    private func timeForTouch(_ touch: UITouch) -> Double {
        let horizontalPadding: CGFloat = 8.0
        let usableWidth = max(1.0, bounds.width - horizontalPadding * 2)
        let x = touch.location(in: self).x - horizontalPadding
        let fraction = max(0.0, min(1.0, Double(x / usableWidth)))
        return clampTime(fraction * duration)
    }

    private func clampTime(_ value: Double) -> Double {
        guard duration > 0 else { return 0 }
        return max(0, min(duration, value))
    }

    private func thumbCenterX(for time: Double) -> CGFloat {
        let horizontalPadding: CGFloat = 8.0
        let trackWidth = max(1.0, bounds.width - horizontalPadding * 2)
        let progress: CGFloat
        if duration > 0 {
            progress = CGFloat(max(0.0, min(1.0, time / duration)))
        } else {
            progress = 0
        }
        return horizontalPadding + trackWidth * progress
    }

    private func updateLayerFrames(animated: Bool) {
        let horizontalPadding: CGFloat = 8.0
        let trackWidth = max(1.0, bounds.width - horizontalPadding * 2)
        let midY = bounds.midY
        let trackHeight = isScrubbing ? activeTrackHeight : idleTrackHeight
        let thumbSize = isScrubbing ? activeThumbDiameter : idleThumbDiameter

        let progress: CGFloat
        if duration > 0 {
            progress = CGFloat(max(0.0, min(1.0, currentTime / duration)))
        } else {
            progress = 0
        }

        let filledWidth = trackWidth * progress
        let thumbCenterX = horizontalPadding + filledWidth

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.12)

        trackBackgroundLayer.frame = CGRect(
            x: horizontalPadding,
            y: midY - trackHeight * 0.5,
            width: trackWidth,
            height: trackHeight
        )
        trackBackgroundLayer.cornerRadius = trackHeight * 0.5

        progressLayer.frame = CGRect(
            x: horizontalPadding,
            y: midY - trackHeight * 0.5,
            width: filledWidth,
            height: trackHeight
        )
        progressLayer.cornerRadius = trackHeight * 0.5

        thumbLayer.frame = CGRect(
            x: thumbCenterX - thumbSize * 0.5,
            y: midY - thumbSize * 0.5,
            width: thumbSize,
            height: thumbSize
        )
        thumbLayer.cornerRadius = thumbSize * 0.5

        CATransaction.commit()
    }
}
