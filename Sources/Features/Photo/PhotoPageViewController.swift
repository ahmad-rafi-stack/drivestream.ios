import UIKit

/// Single zoomable photo page (1x–4x pinch zoom + double-tap zoom/reset) inside PhotoPagerViewController (PRD §11).
final class PhotoPageViewController: UIViewController, UIScrollViewDelegate {
    let pageIndex: Int
    let item: DriveItem
    let accountId: String
    var onSingleTap: (() -> Void)?

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let errorStack = UIStackView()
    private let errorLabel = UILabel()
    private let retryButton = UIButton(type: .system)

    private var loadTask: Task<Void, Never>?
    private var loadedImage: UIImage?

    var isAtMinimumZoom: Bool {
        return scrollView.zoomScale <= 1.02
    }

    init(pageIndex: Int, item: DriveItem, accountId: String) {
        self.pageIndex = pageIndex
        self.item = item
        self.accountId = accountId
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        setupScrollView()
        setupStatusViews()
        setupGestures()
        startLoadingImage()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if loadedImage == nil && loadTask == nil {
            startLoadingImage()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        loadTask?.cancel()
        loadTask = nil
        if scrollView.zoomScale != 1.0 {
            scrollView.setZoomScale(1.0, animated: false)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        updateImageLayoutForCurrentBounds()
    }

    // MARK: - Setup

    private func setupScrollView() {
        scrollView.frame = view.bounds
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        scrollView.addSubview(imageView)
    }

    private func setupStatusViews() {
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = .white
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)

        errorStack.translatesAutoresizingMaskIntoConstraints = false
        errorStack.axis = .vertical
        errorStack.alignment = .center
        errorStack.spacing = 10
        errorStack.isHidden = true
        view.addSubview(errorStack)

        errorLabel.textColor = .lightGray
        errorLabel.font = .systemFont(ofSize: 14)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 3

        retryButton.setTitle("Coba lagi", for: .normal)
        retryButton.setTitleColor(.white, for: .normal)
        retryButton.backgroundColor = .systemBlue
        retryButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        retryButton.layer.cornerRadius = 8
        retryButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        retryButton.addTarget(self, action: #selector(handleRetryTapped), for: .touchUpInside)

        errorStack.addArrangedSubview(errorLabel)
        errorStack.addArrangedSubview(retryButton)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            errorStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            errorStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24)
        ])
    }

    private func setupGestures() {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)
    }

    // MARK: - Image Loading

    private func startLoadingImage() {
        loadTask?.cancel()
        errorStack.isHidden = true

        if let cached = DriveImagePipeline.shared.cachedFullImage(for: item) {
            applyLoadedImage(cached)
            return
        }

        // Show cached thumbnail immediately as low-res preview while full 2048px photo loads
        if let thumb = DriveImagePipeline.shared.cachedThumbnail(for: item) {
            imageView.image = thumb
            updateImageLayoutForCurrentBounds()
        }

        spinner.startAnimating()
        let currentItem = item
        let accId = accountId

        loadTask = Task { [weak self] in
            do {
                let fullImage = try await DriveImagePipeline.shared.loadFullImage(for: currentItem, accountId: accId)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.applyLoadedImage(fullImage)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.spinner.stopAnimating()
                    self?.errorLabel.text = error.localizedDescription
                    self?.errorStack.isHidden = false
                }
            }
        }
    }

    private func applyLoadedImage(_ image: UIImage) {
        spinner.stopAnimating()
        errorStack.isHidden = true
        loadedImage = image
        imageView.image = image
        scrollView.setZoomScale(1.0, animated: false)
        updateImageLayoutForCurrentBounds()
    }

    // MARK: - Zoom & Layout Math

    private func updateImageLayoutForCurrentBounds() {
        let boundsSize = scrollView.bounds.size
        guard boundsSize.width > 1, boundsSize.height > 1 else { return }

        guard let img = imageView.image, img.size.width > 0, img.size.height > 0 else {
            imageView.frame = CGRect(origin: .zero, size: boundsSize)
            scrollView.contentSize = boundsSize
            return
        }

        if scrollView.zoomScale <= 1.01 {
            let widthRatio = boundsSize.width / img.size.width
            let heightRatio = boundsSize.height / img.size.height
            let fitScale = min(widthRatio, heightRatio)
            let fittedSize = CGSize(
                width: floor(img.size.width * fitScale),
                height: floor(img.size.height * fitScale)
            )
            imageView.frame = CGRect(origin: .zero, size: fittedSize)
            scrollView.contentSize = fittedSize
        }
        centerImageInScrollView()
    }

    private func centerImageInScrollView() {
        let boundsSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let offsetX = max((boundsSize.width - contentSize.width) * 0.5, 0)
        let offsetY = max((boundsSize.height - contentSize.height) * 0.5, 0)
        scrollView.contentInset = UIEdgeInsets(top: offsetY, left: offsetX, bottom: offsetY, right: offsetX)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageInScrollView()
    }

    // MARK: - Actions

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let targetScale: CGFloat = 2.5
            let width = scrollView.bounds.width / targetScale
            let height = scrollView.bounds.height / targetScale
            let rect = CGRect(
                x: point.x - width * 0.5,
                y: point.y - height * 0.5,
                width: width,
                height: height
            )
            scrollView.zoom(to: rect, animated: true)
        }
    }

    @objc private func handleRetryTapped() {
        startLoadingImage()
    }
}
