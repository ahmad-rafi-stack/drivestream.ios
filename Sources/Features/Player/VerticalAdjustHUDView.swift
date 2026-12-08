import UIKit

/// Minimalist capsule HUD for left-side Brightness and right-side Volume vertical swipe gestures.
final class VerticalAdjustHUDView: UIView {
    enum Kind {
        case brightness
        case volume
    }

    private let iconView = UIImageView()
    private let progressBackground = UIView()
    private let progressFill = UIView()
    private let percentLabel = UILabel()
    private var progressFillWidthConstraint: NSLayoutConstraint?
    private var hideWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        hideWorkItem?.cancel()
    }

    private func commonInit() {
        isUserInteractionEnabled = false
        backgroundColor = UIColor.black.withAlphaComponent(0.75)
        layer.cornerRadius = 18
        alpha = 0

        iconView.tintColor = .white
        iconView.contentMode = .scaleAspectFit
        iconView.translatesAutoresizingMaskIntoConstraints = false

        progressBackground.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        progressBackground.layer.cornerRadius = 2.5
        progressBackground.clipsToBounds = true
        progressBackground.translatesAutoresizingMaskIntoConstraints = false

        progressFill.backgroundColor = .white
        progressFill.layer.cornerRadius = 2.5
        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressBackground.addSubview(progressFill)

        percentLabel.textColor = .white
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        percentLabel.textAlignment = .right
        percentLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView(arrangedSubviews: [iconView, progressBackground, percentLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 10
        stack.alignment = .center
        addSubview(stack)

        let widthConstraint = progressFill.widthAnchor.constraint(equalToConstant: 0)
        progressFillWidthConstraint = widthConstraint

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),

            progressBackground.widthAnchor.constraint(equalToConstant: 110),
            progressBackground.heightAnchor.constraint(equalToConstant: 5),

            progressFill.leadingAnchor.constraint(equalTo: progressBackground.leadingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressBackground.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressBackground.bottomAnchor),
            widthConstraint,

            percentLabel.widthAnchor.constraint(equalToConstant: 38),

            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
    }

    func show(kind: Kind, value: Float) {
        hideWorkItem?.cancel()
        let clamped = max(0, min(1, value))
        let pct = Int((clamped * 100).rounded())

        let symbolName: String
        switch kind {
        case .brightness:
            symbolName = clamped < 0.35 ? "sun.min.fill" : "sun.max.fill"
        case .volume:
            if pct == 0 {
                symbolName = "speaker.slash.fill"
            } else if pct < 40 {
                symbolName = "speaker.wave.1.fill"
            } else if pct < 75 {
                symbolName = "speaker.wave.2.fill"
            } else {
                symbolName = "speaker.wave.3.fill"
            }
        }
        iconView.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        )
        percentLabel.text = "\(pct)%"
        progressFillWidthConstraint?.constant = CGFloat(clamped) * 110.0

        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.alpha = 1.0
        }
    }

    func scheduleFadeOut(after delay: TimeInterval = 0.6) {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
                self?.alpha = 0.0
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
