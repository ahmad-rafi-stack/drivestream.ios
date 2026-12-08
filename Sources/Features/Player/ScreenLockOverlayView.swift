import UIKit

/// Anti-leak full-screen Screen Lock overlay (PRD §9 & M4).
/// - Sits above `gestureSurface` and `hudContainer` when locked so 0 gestures leak through.
/// - Tap anywhere reveals a single translucent lock button for 2.5 seconds.
/// - Press & hold the lock button for 0.7 seconds (animated circular ring) to unlock.
final class ScreenLockOverlayView: UIView {
    var onUnlocked: (() -> Void)?

    private let unlockControl = LockHoldControl()
    private var autoHideWorkItem: DispatchWorkItem?
    private var isButtonVisible = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        autoHideWorkItem?.cancel()
    }

    private func commonInit() {
        backgroundColor = .clear
        isHidden = true
        isUserInteractionEnabled = true

        unlockControl.translatesAutoresizingMaskIntoConstraints = false
        unlockControl.alpha = 0
        unlockControl.onHoldStarted = { [weak self] in
            self?.autoHideWorkItem?.cancel()
        }
        unlockControl.onHoldCancelled = { [weak self] in
            self?.scheduleAutoHide()
        }
        unlockControl.onHoldCompleted = { [weak self] in
            self?.autoHideWorkItem?.cancel()
            self?.onUnlocked?()
        }
        addSubview(unlockControl)

        NSLayoutConstraint.activate([
            unlockControl.centerXAnchor.constraint(equalTo: centerXAnchor),
            unlockControl.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -36)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleOverlayTap))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    func activateLockOverlay() {
        isHidden = false
        revealUnlockButtonBriefly()
    }

    func deactivateLockOverlay() {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        unlockControl.resetProgress()
        unlockControl.alpha = 0
        isButtonVisible = false
        isHidden = true
    }

    func revealUnlockButtonBriefly() {
        isButtonVisible = true
        UIView.animate(
            withDuration: 0.18,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]
        ) {
            self.unlockControl.alpha = 1.0
        }
        scheduleAutoHide()
    }

    private func scheduleAutoHide() {
        autoHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.isButtonVisible = false
            UIView.animate(
                withDuration: 0.22,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseIn]
            ) {
                self.unlockControl.alpha = 0.0
            }
        }
        autoHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    @objc private func handleOverlayTap() {
        revealUnlockButtonBriefly()
    }
}

/// Translucent pill button with circular CAShapeLayer progress ring for 0.7s press-and-hold unlock.
private final class LockHoldControl: UIView {
    private static let holdDuration: TimeInterval = 0.70

    var onHoldStarted: (() -> Void)?
    var onHoldCancelled: (() -> Void)?
    var onHoldCompleted: (() -> Void)?

    private let ringContainer = UIView()
    private let trackLayer = CAShapeLayer()
    private let progressLayer = CAShapeLayer()
    private let iconView = UIImageView()
    private let hintLabel = UILabel()

    private var unlockWorkItem: DispatchWorkItem?
    private var isHolding = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        unlockWorkItem?.cancel()
    }

    private func commonInit() {
        backgroundColor = UIColor.black.withAlphaComponent(0.68)
        layer.cornerRadius = 26
        clipsToBounds = false
        isUserInteractionEnabled = true

        ringContainer.translatesAutoresizingMaskIntoConstraints = false
        ringContainer.isUserInteractionEnabled = false

        trackLayer.fillColor = UIColor.clear.cgColor
        trackLayer.strokeColor = UIColor.white.withAlphaComponent(0.25).cgColor
        trackLayer.lineWidth = 3.0
        ringContainer.layer.addSublayer(trackLayer)

        progressLayer.fillColor = UIColor.clear.cgColor
        progressLayer.strokeColor = UIColor.white.cgColor
        progressLayer.lineWidth = 3.0
        progressLayer.lineCap = .round
        progressLayer.strokeEnd = 0
        ringContainer.layer.addSublayer(progressLayer)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.tintColor = .white
        iconView.contentMode = .scaleAspectFit
        iconView.image = UIImage(
            systemName: "lock.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .bold)
        )
        ringContainer.addSubview(iconView)

        hintLabel.text = "Tahan untuk buka"
        hintLabel.textColor = .white
        hintLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        hintLabel.isUserInteractionEnabled = false

        let stack = UIStackView(arrangedSubviews: [ringContainer, hintLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 10
        stack.alignment = .center
        stack.isUserInteractionEnabled = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            ringContainer.widthAnchor.constraint(equalToConstant: 36),
            ringContainer.heightAnchor.constraint(equalToConstant: 36),
            iconView.centerXAnchor.constraint(equalTo: ringContainer.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: ringContainer.centerYAnchor),

            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16)
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: ringContainer.bounds.midX, y: ringContainer.bounds.midY)
        let radius = max(1, min(ringContainer.bounds.width, ringContainer.bounds.height) * 0.5 - 2.0)
        let circlePath = UIBezierPath(
            arcCenter: center,
            radius: radius,
            startAngle: -.pi / 2,
            endAngle: .pi * 1.5,
            clockwise: true
        )
        trackLayer.path = circlePath.cgPath
        progressLayer.path = circlePath.cgPath
    }

    func resetProgress() {
        isHolding = false
        unlockWorkItem?.cancel()
        unlockWorkItem = nil
        progressLayer.removeAnimation(forKey: "unlockProgress")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressLayer.strokeEnd = 0
        CATransaction.commit()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !isHolding else { return }
        isHolding = true
        onHoldStarted?()

        progressLayer.removeAnimation(forKey: "unlockProgress")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressLayer.strokeEnd = 1.0
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: "strokeEnd")
        anim.fromValue = 0.0
        anim.toValue = 1.0
        anim.duration = Self.holdDuration
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        progressLayer.add(anim, forKey: "unlockProgress")

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isHolding else { return }
            self.isHolding = false
            self.onHoldCompleted?()
        }
        unlockWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDuration, execute: work)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelHoldIfIncomplete()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelHoldIfIncomplete()
    }

    private func cancelHoldIfIncomplete() {
        guard isHolding else { return }
        resetProgress()
        onHoldCancelled?()
    }
}
