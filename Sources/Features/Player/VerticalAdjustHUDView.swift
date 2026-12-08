import UIKit

/// Slim VLC-style vertical edge indicator for Brightness (left edge) and Volume (right edge).
/// Displays icon on top + slim 4 pt vertical track (~148 pt tall) filled white bottom-to-top.
final class VerticalAdjustHUDView: UIView {
    enum Kind {
        case brightness
        case volume
    }

    private let kind: Kind
    private let iconView = UIImageView()
    private let trackView = UIView()
    private let fillView = UIView()
    private var fillHeightConstraint: NSLayoutConstraint?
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

        let stack = UIStackView(arrangedSubviews: [iconView, trackView])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        addSubview(stack)

        let fillHeight = fillView.heightAnchor.constraint(equalToConstant: 0)
        fillHeightConstraint = fillHeight

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            trackView.widthAnchor.constraint(equalToConstant: trackWidth),
            trackView.heightAnchor.constraint(equalToConstant: trackHeight),

            fillView.leadingAnchor.constraint(equalTo: trackView.leadingAnchor),
            fillView.trailingAnchor.constraint(equalTo: trackView.trailingAnchor),
            fillView.bottomAnchor.constraint(equalTo: trackView.bottomAnchor),
            fillHeight,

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
        fillHeightConstraint?.constant = CGFloat(clamped) * trackHeight
    }
}
