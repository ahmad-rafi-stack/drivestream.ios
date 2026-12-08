import UIKit

/// Full-screen horizontal UIPageViewController photo viewer (PRD §11).
/// - Keeps at most 3 pages alive simultaneously
/// - Prefetches ±1 page and cancels distant prefetch requests
/// - Single-tap toggles top bar; swipe-down at 1x zoom dismisses
final class PhotoPagerViewController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
    private let items: [DriveItem]
    private let accountId: String
    private var currentIndex: Int

    private let pageViewController: UIPageViewController
    private let topBar = UIView()
    private let titleLabel = UILabel()
    private let indexLabel = UILabel()
    private var topBarVisible = true

    private var prefetchTasks: [Int: Task<Void, Never>] = [:]
    private lazy var dismissPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))

    init(items: [DriveItem], startIndex: Int, accountId: String) {
        self.items = items
        self.accountId = accountId
        self.currentIndex = max(0, min(startIndex, max(0, items.count - 1)))
        self.pageViewController = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 16]
        )
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        cancelAllPrefetches()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return .allButUpsideDown
    }

    override var prefersStatusBarHidden: Bool {
        return !topBarVisible
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        setupPageViewController()
        setupTopBar()
        setupDismissGesture()

        if !items.isEmpty {
            let initialPage = makePage(at: currentIndex)
            pageViewController.setViewControllers([initialPage], direction: .forward, animated: false)
            updateHeader()
            updatePrefetchWindow(center: currentIndex)
        }
    }

    // MARK: - Setup

    private func setupPageViewController() {
        pageViewController.dataSource = self
        pageViewController.delegate = self

        addChild(pageViewController)
        pageViewController.view.translatesAutoresizingMaskIntoConstraints = false
        pageViewController.view.backgroundColor = .clear
        view.addSubview(pageViewController.view)
        NSLayoutConstraint.activate([
            pageViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
            pageViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            pageViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        pageViewController.didMove(toParent: self)
    }

    private func setupTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        view.addSubview(topBar)

        let closeBtn = UIButton(type: .system)
        closeBtn.setTitle("Tutup", for: .normal)
        closeBtn.setTitleColor(.white, for: .normal)
        closeBtn.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        closeBtn.contentEdgeInsets = UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        closeBtn.addTarget(self, action: #selector(handleCloseTapped), for: .touchUpInside)

        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        indexLabel.textColor = .lightGray
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        indexLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = UIStackView(arrangedSubviews: [closeBtn, titleLabel, indexLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 10
        stack.alignment = .center
        topBar.addSubview(stack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            stack.topAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.trailingAnchor, constant: -14)
        ])
    }

    private func setupDismissGesture() {
        dismissPanGesture.delegate = self
        view.addGestureRecognizer(dismissPanGesture)
    }

    private func makePage(at index: Int) -> PhotoPageViewController {
        let page = PhotoPageViewController(pageIndex: index, item: items[index], accountId: accountId)
        page.onSingleTap = { [weak self] in
            self?.toggleTopBar()
        }
        return page
    }

    private func updateHeader() {
        guard currentIndex >= 0 && currentIndex < items.count else { return }
        titleLabel.text = items[currentIndex].name
        indexLabel.text = "\(currentIndex + 1) / \(items.count)"
    }

    private func toggleTopBar() {
        topBarVisible.toggle()
        UIView.animate(withDuration: 0.2) {
            self.topBar.alpha = self.topBarVisible ? 1.0 : 0.0
        }
        setNeedsStatusBarAppearanceUpdate()
    }

    // MARK: - Prefetch ±1 & Cancellation

    private func updatePrefetchWindow(center: Int) {
        let validRange = max(0, center - 1)...min(items.count - 1, center + 1)

        // Cancel distant prefetches
        for (idx, task) in prefetchTasks where !validRange.contains(idx) {
            task.cancel()
            prefetchTasks.removeValue(forKey: idx)
        }

        // Prefetch immediate neighbors (±1)
        for idx in validRange where idx != center {
            if prefetchTasks[idx] != nil { continue }
            let item = items[idx]
            if DriveImagePipeline.shared.cachedFullImage(for: item) != nil { continue }
            let accId = accountId
            prefetchTasks[idx] = Task { [weak self] in
                _ = try? await DriveImagePipeline.shared.loadFullImage(for: item, accountId: accId)
                await MainActor.run {
                    self?.prefetchTasks.removeValue(forKey: idx)
                }
            }
        }
    }

    private func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }

    // MARK: - UIPageViewControllerDataSource & Delegate

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPageViewController else { return nil }
        let prev = page.pageIndex - 1
        guard prev >= 0 else { return nil }
        return makePage(at: prev)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPageViewController else { return nil }
        let next = page.pageIndex + 1
        guard next < items.count else { return nil }
        return makePage(at: next)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        guard completed,
              let visible = pageViewController.viewControllers?.first as? PhotoPageViewController else {
            return
        }
        currentIndex = visible.pageIndex
        updateHeader()
        updatePrefetchWindow(center: currentIndex)
    }

    // MARK: - Swipe-Down to Dismiss at 1x Zoom

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPanGesture else { return true }
        guard let currentPage = pageViewController.viewControllers?.first as? PhotoPageViewController,
              currentPage.isAtMinimumZoom else {
            return false
        }
        let velocity = dismissPanGesture.velocity(in: view)
        return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.2
    }

    @objc private func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)

        switch gesture.state {
        case .changed:
            let dy = max(0, translation.y)
            let progress = min(1.0, dy / 300.0)
            pageViewController.view.transform = CGAffineTransform(translationX: 0, y: dy)
            view.backgroundColor = UIColor.black.withAlphaComponent(1.0 - progress * 0.65)
            topBar.alpha = topBarVisible ? (1.0 - progress) : 0.0

        case .ended, .cancelled:
            if translation.y > 100 || velocity.y > 600 {
                cancelAllPrefetches()
                dismiss(animated: true)
            } else {
                UIView.animate(withDuration: 0.22) {
                    self.pageViewController.view.transform = .identity
                    self.view.backgroundColor = .black
                    self.topBar.alpha = self.topBarVisible ? 1.0 : 0.0
                }
            }

        default:
            break
        }
    }

    @objc private func handleCloseTapped() {
        cancelAllPrefetches()
        dismiss(animated: true)
    }
}
