import UIKit

/// Slim VLC-style vertical edge indicator for Brightness (left edge) and Volume (right edge).
/// Displays icon on top + slim 4 pt vertical track (~148 pt tall) filled white bottom-to-top,
/// plus an amber `#F59E0B` boost overlay and percentage badge when volume is in 101%–200%.
final class VerticalAdjustHUDView: UIView {
    enum Kind {
        case brightness
        case volume
    }

    private static let boostAmberColor = UIColor(
        red: 245.0 / 255.0,
        green: 158.0 / 255.0,
        blue: 11.0 / 255.0,
        alpha: 1.0
    )

    private let kind: Kind
    private let iconView = UIImageView()
    private let trackView = UIView()
    private let fillView = UIView()
    private let boostFillView = UIView()
    private let percentLabel = UILabel()
    private var fillHeightConstraint: NSLayoutConstraint?
    private var boostFillHeightConstraint: NSLayoutConstraint?
    private var hideWorkItem: DispatchWorkItem?

    private let trackHeight: CGFloat = 148.0
    private let trackWidth: CGFloat = 4.0

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        commonInit()
    }

    required init?(coder: NSCoder) {
        self.kind = .brightness
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        hideWorkItem?.cancel()
    }

    private func commonInit() {
        isUserInteractionEnabled = false
        backgroundColor = UIColor.black.withAlphaComponent(0.55)
        layer.cornerRadius = 15
        alpha = 0

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.tintColor = .white
        iconView.contentMode = .scaleAspectFit

        trackView.translatesAutoresizingMaskIntoConstraints = false
        trackView.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        trackView.layer.cornerRadius = trackWidth * 0.5
        trackView.clipsToBounds = true

        fillView.translatesAutoresizingMaskIntoConstraints = false
        fillView.backgroundColor = .white
        fillView.layer.cornerRadius = trackWidth * 0.5
        trackView.addSubview(fillView)

        boostFillView.translatesAutoresizingMaskIntoConstraints = false
        boostFillView.backgroundColor = Self.boostAmberColor
        boostFillView.layer.cornerRadius = trackWidth * 0.5
        boostFillView.isHidden = true
        trackView.addSubview(boostFillView)

        percentLabel.translatesAutoresizingMaskIntoConstraints = false
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        percentLabel.textColor = Self.boostAmberColor
        percentLabel.textAlignment = .center
        percentLabel.isHidden = true

        let stack = UIStackView(arrangedSubviews: [iconView, trackView, percentLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        addSubview(stack)

        let fillHeight = fillView.heightAnchor.constraint(equalToConstant: 0)
        fillHeightConstraint = fillHeight
        let boostFillHeight = boostFillView.heightAnchor.constraint(equalToConstant: 0)
        boostFillHeightConstraint = boostFillHeight

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            trackView.widthAnchor.constraint(equalToConstant: trackWidth),
            trackView.heightAnchor.constraint(equalToConstant: trackHeight),

            fillView.leadingAnchor.constraint(equalTo: trackView.leadingAnchor),
            fillView.trailingAnchor.constraint(equalTo: trackView.trailingAnchor),
            fillView.bottomAnchor.constraint(equalTo: trackView.bottomAnchor),
            fillHeight,

            boostFillView.leadingAnchor.constraint(equalTo: trackView.leadingAnchor),
            boostFillView.trailingAnchor.constraint(equalTo: trackView.trailingAnchor),
            boostFillView.bottomAnchor.constraint(equalTo: trackView.bottomAnchor),
            boostFillHeight,

            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7)
        ])

        updateVisuals(for: 0.5)
    }

    func show(value: Float) {
        hideWorkItem?.cancel()
        updateVisuals(for: value)

        UIView.animate(
            withDuration: 0.12,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseOut]
        ) {
            self.alpha = 1.0
        }
    }

    func scheduleFadeOut(after delay: TimeInterval = 0.6) {
        hideWorkItem?.cancel()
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
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateVisuals(for value: Float) {
        let maxRange: Float = (kind == .volume) ? 2.0 : 1.0
        let clamped = max(0, min(maxRange, value))
        let pct = Int((clamped * 100.0).rounded())
        let isBoosted = (kind == .volume && pct > 100)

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

        iconView.tintColor = isBoosted ? Self.boostAmberColor : .white
        iconView.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        )

        if isBoosted {
            fillHeightConstraint?.constant = trackHeight
            let boostFraction = max(0.01, min(1.0, CGFloat(clamped - 1.0)))
            boostFillHeightConstraint?.constant = boostFraction * trackHeight
            boostFillView.isHidden = false
            percentLabel.textColor = Self.boostAmberColor
            percentLabel.text = "\(min(200, max(101, pct)))%"
            percentLabel.isHidden = false
        } else {
            fillHeightConstraint?.constant = CGFloat(min(1.0, clamped)) * trackHeight
            boostFillHeightConstraint?.constant = 0
            boostFillView.isHidden = true
            percentLabel.isHidden = true
        }
    }
}
