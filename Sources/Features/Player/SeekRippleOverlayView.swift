import UIKit

/// Translucent YouTube-style double-tap seek feedback overlay (left `-Xd` / right `+Xd`).
final class SeekRippleOverlayView: UIView {
    enum Side {
        case left
        case right
    }

    private let iconView = UIImageView()
    private let deltaLabel = UILabel()
    private let stackView = UIStackView()
    private var hideWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isUserInteractionEnabled = false
        backgroundColor = UIColor.white.withAlphaComponent(0.18)
        alpha = 0
        clipsToBounds = true

        iconView.tintColor = .white
        iconView.contentMode = .scaleAspectFit
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold)

        deltaLabel.textColor = .white
        deltaLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .bold)
        deltaLabel.textAlignment = .center

        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.axis = .vertical
        stackView.alignment = .center
        stackView.spacing = 6
        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(deltaLabel)
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.centerXAnchor.constraint(equalTo: centerXAnchor),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) * 0.32
    }

    func show(side: Side, totalSeconds: Int) {
        hideWorkItem?.cancel()

        switch side {
        case .left:
            iconView.image = UIImage(systemName: "gobackward.10")
            deltaLabel.text = AppPreferences.formatSignedSeekDelta(Double(-abs(totalSeconds)))
            layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        case .right:
            iconView.image = UIImage(systemName: "goforward.10")
            deltaLabel.text = AppPreferences.formatSignedSeekDelta(Double(abs(totalSeconds)))
            layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        }

        UIView.animate(
            withDuration: 0.14,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseOut]
        ) {
            self.alpha = 1.0
        }

        let work = DispatchWorkItem { [weak self] in
            UIView.animate(
                withDuration: 0.22,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseIn]
            ) {
                self?.alpha = 0.0
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
    }
}
