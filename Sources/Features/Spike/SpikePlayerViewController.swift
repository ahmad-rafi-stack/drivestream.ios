import UIKit

/// Minimal full-screen UIKit player for M0.5 Spike testing (0.5A Local & 0.5B Drive).
/// Supports free rotation (30x test), track switching, live telemetry HUD, and 401 token test controls.
final class SpikePlayerViewController: UIViewController {
    private static let counterLock = NSLock()
    private static var _liveCount: Int = 0

    static var liveInstanceCount: Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return _liveCount
    }

    private let item: MediaRef
    private let renderer: RendererOption
    private let startAt: Double
    private let securityScopedURL: URL?
    private let driveTokenProvider: DriveTokenProvider?
    private let spikeTokenProvider: ManualSpikeTokenProvider?
    private let onDismissed: (() -> Void)?

    private var didStartSecurityScope = false
    private var engine: MPVEngine!
    private var videoContainerView = UIView()
    private var currentMetalView: MetalLayerView!

    private var controlsContainer = UIView()
    private var topBar = UIView()
    private var driveTestBar = UIStackView()
    private var bottomBar = UIView()

    private var titleLabel = UILabel()
    private var playPauseButton = UIButton(type: .system)
    private var seekSlider = UISlider()
    private var timeLabel = UILabel()
    private var corruptTokenButton = UIButton(type: .system)
    private var statusPillStack = UIStackView()
    private var statusLabel = UILabel()
    private var retryButton = UIButton(type: .system)

    private var hudContainer = UIView()
    private var hudLabel = UILabel()

    private var controlsVisible = true
    private var hudVisible = true
    private var isUserScrubbing = false
    private var isPaused = false
    private var currentPosition: Double = 0
    private var currentDuration: Double = 0
    private var latestTelemetry = PlayerTelemetry()

    private var hudTimer: Timer?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var hasShutDown = false

    init(
        item: MediaRef,
        renderer: RendererOption,
        startAt: Double = 0,
        securityScopedURL: URL? = nil,
        driveTokenProvider: DriveTokenProvider? = nil,
        spikeTokenProvider: ManualSpikeTokenProvider? = nil,
        onDismissed: (() -> Void)? = nil
    ) {
        self.item = item
        self.renderer = renderer
        self.startAt = startAt
        self.securityScopedURL = securityScopedURL
        self.driveTokenProvider = driveTokenProvider ?? spikeTokenProvider
        self.spikeTokenProvider = spikeTokenProvider
        self.onDismissed = onDismissed
        super.init(nibName: nil, bundle: nil)

        modalPresentationStyle = .fullScreen
        modalPresentationCapturesStatusBarAppearance = true

        Self.counterLock.lock()
        Self._liveCount += 1
        let live = Self._liveCount
        Self.counterLock.unlock()
        DiagnosticLogger.shared.log(
            .info,
            category: "SpikePlayerVC",
            "init file=\(item.fileName) renderer=\(renderer.rawValue) start=\(String(format: "%.1f", startAt))s (liveVC=\(live))"
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopHUDTimer()
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        lifecycleObservers.removeAll()

        if didStartSecurityScope, let url = securityScopedURL {
            url.stopAccessingSecurityScopedResource()
            didStartSecurityScope = false
        }

        Self.counterLock.lock()
        Self._liveCount = max(0, Self._liveCount - 1)
        let remaining = Self._liveCount
        Self.counterLock.unlock()
        DiagnosticLogger.shared.log(
            .info,
            category: "SpikePlayerVC",
            "deinit (liveVC=\(remaining), liveEngine=\(MPVEngine.liveInstanceCount), liveMetal=\(MetalLayerView.liveInstanceCount))"
        )
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return .allButUpsideDown
    }

    override var prefersStatusBarHidden: Bool {
        return !controlsVisible
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return !controlsVisible
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        if let url = securityScopedURL {
            didStartSecurityScope = url.startAccessingSecurityScopedResource()
            DiagnosticLogger.shared.log(
                .info,
                category: "SpikePlayerVC",
                "Security-scoped resource access=\(didStartSecurityScope) for \(url.lastPathComponent)"
            )
        }

        setupVideoContainer()
        setupControls()
        setupHUDOverlay()
        setupTapGesture()
        setupLifecycleObservers()

        let initialMetal = MetalLayerView(frame: view.bounds)
        attachMetalView(initialMetal)

        spikeTokenProvider?.setOnNeedsFreshToken { [weak self] in
            self?.updateStatusBanner("401: Token ditolak — ketuk 'Perbarui Token' untuk pulih tanpa reload", showRetry: false)
            self?.updateCorruptButtonAppearance()
        }

        engine = MPVEngine(
            renderer: renderer,
            metalLayerView: initialMetal,
            tokenProvider: driveTokenProvider
        ) { [weak self] recreatedMetalView in
            self?.attachMetalView(recreatedMetalView)
        }

        engine.onEvent = { [weak self] event in
            self?.handleEngineEvent(event)
        }

        startHUDTimer()
        engine.load(item, startAt: startAt, paused: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
        if isBeingDismissed {
            OrientationLockManager.shared.resetToFreeIfDismissing(self)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        currentMetalView?.syncDrawableSize(reason: "viewDidLayoutSubviews")
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.view.layoutIfNeeded()
            self?.currentMetalView?.syncDrawableSize(reason: "viewWillTransition.alongside")
        }, completion: { [weak self] _ in
            self?.view.layoutIfNeeded()
            self?.currentMetalView?.syncDrawableSize(reason: "viewWillTransition.completion")
        })
    }

    // MARK: - View Setup

    private func setupVideoContainer() {
        videoContainerView.translatesAutoresizingMaskIntoConstraints = false
        videoContainerView.backgroundColor = .black
        videoContainerView.isUserInteractionEnabled = false
        view.addSubview(videoContainerView)
        NSLayoutConstraint.activate([
            videoContainerView.topAnchor.constraint(equalTo: view.topAnchor),
            videoContainerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            videoContainerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            videoContainerView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    private func attachMetalView(_ metalView: MetalLayerView) {
        currentMetalView?.onDrawableSizeChanged = nil
        currentMetalView?.removeFromSuperview()
        currentMetalView = metalView
        metalView.translatesAutoresizingMaskIntoConstraints = false
        metalView.onDrawableSizeChanged = { [weak self] newSize in
            self?.engine?.notifyDrawableSizeChanged(newSize)
        }
        videoContainerView.addSubview(metalView)
        NSLayoutConstraint.activate([
            metalView.topAnchor.constraint(equalTo: videoContainerView.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: videoContainerView.bottomAnchor),
            metalView.leadingAnchor.constraint(equalTo: videoContainerView.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: videoContainerView.trailingAnchor)
        ])
        view.layoutIfNeeded()
        metalView.syncDrawableSize(reason: "attachMetalView")
    }

    private func setupTapGesture() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    private func setupControls() {
        controlsContainer.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.backgroundColor = .clear
        view.addSubview(controlsContainer)
        NSLayoutConstraint.activate([
            controlsContainer.topAnchor.constraint(equalTo: view.topAnchor),
            controlsContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            controlsContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controlsContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        // Top Bar
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        controlsContainer.addSubview(topBar)

        let closeBtn = makeBarButton(title: "Tutup", action: #selector(handleCloseTapped))
        let audioBtn = makeBarButton(title: "Audio", action: #selector(handleAudioTracksTapped))
        let subBtn = makeBarButton(title: "Sub", action: #selector(handleSubTracksTapped))
        let hudBtn = makeBarButton(title: "HUD", action: #selector(handleToggleHUDTapped))

        titleLabel.text = Self.decodeDisplayName(item.fileName)
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let topStack = UIStackView(arrangedSubviews: [closeBtn, titleLabel, audioBtn, subBtn, hudBtn])
        topStack.translatesAutoresizingMaskIntoConstraints = false
        topStack.axis = .horizontal
        topStack.spacing = 10
        topStack.alignment = .center
        topBar.addSubview(topStack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: controlsContainer.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: controlsContainer.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: controlsContainer.trailingAnchor),

            topStack.topAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.topAnchor, constant: 6),
            topStack.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -8),
            topStack.leadingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            topStack.trailingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.trailingAnchor, constant: -12)
        ])

        // 0.5B Drive 401 test bar (visible only when playing from Drive)
        driveTestBar.translatesAutoresizingMaskIntoConstraints = false
        driveTestBar.axis = .horizontal
        driveTestBar.spacing = 8
        driveTestBar.distribution = .fillEqually
        driveTestBar.isHidden = (spikeTokenProvider == nil)
        controlsContainer.addSubview(driveTestBar)

        corruptTokenButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        corruptTokenButton.layer.cornerRadius = 8
        corruptTokenButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        corruptTokenButton.addTarget(self, action: #selector(handleToggleCorruptToken), for: .touchUpInside)
        updateCorruptButtonAppearance()

        let updateTokenBtn = UIButton(type: .system)
        updateTokenBtn.setTitle("Perbarui Token", for: .normal)
        updateTokenBtn.setTitleColor(.white, for: .normal)
        updateTokenBtn.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.85)
        updateTokenBtn.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        updateTokenBtn.layer.cornerRadius = 8
        updateTokenBtn.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        updateTokenBtn.addTarget(self, action: #selector(handleUpdateTokenTapped), for: .touchUpInside)

        driveTestBar.addArrangedSubview(corruptTokenButton)
        driveTestBar.addArrangedSubview(updateTokenBtn)

        NSLayoutConstraint.activate([
            driveTestBar.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            driveTestBar.trailingAnchor.constraint(equalTo: controlsContainer.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            driveTestBar.widthAnchor.constraint(lessThanOrEqualToConstant: 320)
        ])

        // Status / Retry center pill
        statusPillStack.translatesAutoresizingMaskIntoConstraints = false
        statusPillStack.axis = .vertical
        statusPillStack.alignment = .center
        statusPillStack.spacing = 8
        statusPillStack.isHidden = true
        view.addSubview(statusPillStack)

        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 3
        statusLabel.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        statusLabel.layer.cornerRadius = 8
        statusLabel.clipsToBounds = true

        retryButton.setTitle("  Coba lagi  ", for: .normal)
        retryButton.setTitleColor(.white, for: .normal)
        retryButton.backgroundColor = .systemBlue
        retryButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        retryButton.layer.cornerRadius = 8
        retryButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        retryButton.isHidden = true
        retryButton.addTarget(self, action: #selector(handleRetryTapped), for: .touchUpInside)

        statusPillStack.addArrangedSubview(statusLabel)
        statusPillStack.addArrangedSubview(retryButton)

        NSLayoutConstraint.activate([
            statusPillStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusPillStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusPillStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            statusPillStack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20)
        ])

        // Bottom Bar
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        controlsContainer.addSubview(bottomBar)

        let back10Btn = makeBarButton(title: "-10d", action: #selector(handleSkipBack))
        playPauseButton = makeBarButton(title: "Pause", action: #selector(handlePlayPauseTapped))
        let fwd10Btn = makeBarButton(title: "+10d", action: #selector(handleSkipForward))

        timeLabel.text = "00:00 / 00:00"
        timeLabel.textColor = .white
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        seekSlider.minimumValue = 0
        seekSlider.maximumValue = 1
        seekSlider.value = 0
        seekSlider.minimumTrackTintColor = .systemBlue
        seekSlider.addTarget(self, action: #selector(handleSliderTouchDown), for: .touchDown)
        seekSlider.addTarget(self, action: #selector(handleSliderValueChanged), for: .valueChanged)
        seekSlider.addTarget(self, action: #selector(handleSliderTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let transportRow = UIStackView(arrangedSubviews: [back10Btn, playPauseButton, fwd10Btn, UIView(), timeLabel])
        transportRow.axis = .horizontal
        transportRow.spacing = 12
        transportRow.alignment = .center

        let bottomStack = UIStackView(arrangedSubviews: [seekSlider, transportRow])
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        bottomStack.axis = .vertical
        bottomStack.spacing = 6
        bottomBar.addSubview(bottomStack)

        NSLayoutConstraint.activate([
            bottomBar.bottomAnchor.constraint(equalTo: controlsContainer.bottomAnchor),
            bottomBar.leadingAnchor.constraint(equalTo: controlsContainer.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: controlsContainer.trailingAnchor),

            bottomStack.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 8),
            bottomStack.bottomAnchor.constraint(equalTo: bottomBar.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            bottomStack.leadingAnchor.constraint(equalTo: bottomBar.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            bottomStack.trailingAnchor.constraint(equalTo: bottomBar.safeAreaLayoutGuide.trailingAnchor, constant: -14)
        ])
    }

    private func setupHUDOverlay() {
        hudContainer.translatesAutoresizingMaskIntoConstraints = false
        hudContainer.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        hudContainer.layer.cornerRadius = 8
        hudContainer.isUserInteractionEnabled = false
        view.addSubview(hudContainer)

        hudLabel.translatesAutoresizingMaskIntoConstraints = false
        hudLabel.textColor = UIColor(red: 0.85, green: 1.0, blue: 0.85, alpha: 1.0)
        hudLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        hudLabel.numberOfLines = 0
        hudContainer.addSubview(hudLabel)

        NSLayoutConstraint.activate([
            hudContainer.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            hudContainer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 10),
            hudContainer.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.72),

            hudLabel.topAnchor.constraint(equalTo: hudContainer.topAnchor, constant: 6),
            hudLabel.bottomAnchor.constraint(equalTo: hudContainer.bottomAnchor, constant: -6),
            hudLabel.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor, constant: 8),
            hudLabel.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor, constant: -8)
        ])
        refreshHUDText()
    }

    private func makeBarButton(title: String, action: Selector) -> UIButton {
        let btn = UIButton(type: .system)
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        btn.contentEdgeInsets = UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        btn.addTarget(self, action: action, for: .touchUpInside)
        return btn
    }

    // MARK: - Lifecycle Forwarding (§6)

    private func setupLifecycleObservers() {
        let nc = NotificationCenter.default
        lifecycleObservers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.engine?.handleWillResignActive()
            },
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.engine?.handleDidEnterBackground()
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.engine?.handleWillEnterForeground()
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.engine?.handleDidBecomeActive()
            }
        ]
    }

    // MARK: - Engine Events & Telemetry

    private func handleEngineEvent(_ event: PlayerEvent) {
        switch event {
        case .stateChanged(let state):
            latestTelemetry.state = state
            if state == .ready {
                updateStatusBanner(nil, showRetry: false)
            } else if state == .failed {
                updateStatusBanner(latestTelemetry.statusMessage ?? "Pemutaran gagal", showRetry: true)
            }
            refreshHUDText()

        case .timeChanged(let pos, let dur):
            currentPosition = pos
            currentDuration = dur
            if !isUserScrubbing {
                updateTimeAndSlider(position: pos, duration: dur)
            }

        case .pauseChanged(let paused):
            isPaused = paused
            playPauseButton.setTitle(paused ? "Play" : "Pause", for: .normal)

        case .telemetryUpdated(let tel):
            latestTelemetry = tel
            refreshHUDText()

        case .statusMessage(let msg):
            let showRetry = (latestTelemetry.state == .failed)
            updateStatusBanner(msg, showRetry: showRetry)
            refreshHUDText()

        case .error(let msg):
            updateStatusBanner(msg, showRetry: true)
            refreshHUDText()

        case .fileLoaded, .playbackRestart, .tracksChanged, .ended:
            refreshHUDText()
        }
    }

    private func updateStatusBanner(_ message: String?, showRetry: Bool) {
        if let msg = message, !msg.isEmpty {
            statusLabel.text = "  \(msg)  "
            statusPillStack.isHidden = false
            retryButton.isHidden = !showRetry
        } else {
            statusPillStack.isHidden = !showRetry
            retryButton.isHidden = !showRetry
        }
    }

    private func updateTimeAndSlider(position: Double, duration: Double) {
        let safeDur = max(0, duration)
        let safePos = max(0, min(position, safeDur > 0 ? safeDur : position))
        timeLabel.text = "\(Self.formatClock(safePos)) / \(Self.formatClock(safeDur))"
        if safeDur > 0 {
            seekSlider.maximumValue = Float(safeDur)
            seekSlider.value = Float(safePos)
        } else {
            seekSlider.maximumValue = 1
            seekSlider.value = 0
        }
    }

    private func startHUDTimer() {
        stopHUDTimer()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshHUDText()
        }
        RunLoop.main.add(timer, forMode: .common)
        hudTimer = timer
    }

    private func stopHUDTimer() {
        hudTimer?.invalidate()
        hudTimer = nil
    }

    private func refreshHUDText() {
        guard hudVisible else { return }
        let fp = SystemMetricsMonitor.formatMB(SystemMetricsMonitor.currentPhysFootprintBytes())
        let avail = SystemMetricsMonitor.formatMB(SystemMetricsMonitor.currentAvailableMemoryBytes())
        let thermal = SystemMetricsMonitor.thermalStateLabel(for: ProcessInfo.processInfo.thermalState)

        let tel = latestTelemetry
        let lines: [String] = [
            "RAM: \(fp) | Avail: \(avail) | \(thermal)",
            "VO: \(tel.vo) | HWDec: \(tel.hwdecCurrent) | State: \(tel.state.rawValue)",
            String(format: "Drops: %lld/%lld | Cache: %.1fs | HTTP: %d", tel.frameDropCount, tel.decoderFrameDropCount, tel.demuxerCacheDuration, tel.activeHTTPRequests),
            "Audio: \(tel.audioSessionCategory) / \(tel.audioSessionMode)",
            "Pos: \(Self.formatClock(currentPosition)) / \(Self.formatClock(currentDuration)) | Live VC:\(Self.liveInstanceCount) Eng:\(MPVEngine.liveInstanceCount) Mtl:\(MetalLayerView.liveInstanceCount)"
        ]
        hudLabel.text = lines.joined(separator: "\n")
    }

    // MARK: - Actions

    @objc private func handleBackgroundTap() {
        controlsVisible.toggle()
        controlsContainer.isHidden = !controlsVisible
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    @objc private func handleCloseTapped() {
        guard !hasShutDown else { return }
        hasShutDown = true
        stopHUDTimer()
        engine?.shutdown()
        dismiss(animated: true) { [weak self] in
            self?.onDismissed?()
        }
    }

    @objc private func handlePlayPauseTapped() {
        engine?.setPaused(!isPaused)
    }

    @objc private func handleSkipBack() {
        let target = max(0, currentPosition - 10.0)
        engine?.seek(to: target, exact: true)
    }

    @objc private func handleSkipForward() {
        let target = currentDuration > 0 ? min(currentDuration, currentPosition + 10.0) : currentPosition + 10.0
        engine?.seek(to: target, exact: true)
    }

    @objc private func handleSliderTouchDown() {
        isUserScrubbing = true
        engine?.setScrubbing(true)
    }

    @objc private func handleSliderValueChanged() {
        let pos = Double(seekSlider.value)
        timeLabel.text = "\(Self.formatClock(pos)) / \(Self.formatClock(currentDuration))"
    }

    @objc private func handleSliderTouchUp() {
        let target = Double(seekSlider.value)
        engine?.seek(to: target, exact: true)
        engine?.setScrubbing(false)
        isUserScrubbing = false
    }

    @objc private func handleToggleHUDTapped() {
        hudVisible.toggle()
        hudContainer.isHidden = !hudVisible
        if hudVisible {
            refreshHUDText()
        }
    }

    @objc private func handleAudioTracksTapped() {
        presentTrackPicker(kind: .audio, title: "Pilih Track Audio")
    }

    @objc private func handleSubTracksTapped() {
        presentTrackPicker(kind: .subtitle, title: "Pilih Subtitle")
    }

    @objc private func handleRetryTapped() {
        updateStatusBanner("Mencoba ulang...", showRetry: false)
        engine?.retryCurrentItem()
    }

    @objc private func handleToggleCorruptToken() {
        guard let provider = spikeTokenProvider else { return }
        let next = !provider.isSimulatingCorruptToken
        provider.setSimulateCorruptToken(next)
        updateCorruptButtonAppearance()
        if next {
            updateStatusBanner("Simulasi 401 aktif (request Range berikutnya akan kena 401)", showRetry: false)
        } else {
            updateStatusBanner(nil, showRetry: false)
        }
    }

    @objc private func handleUpdateTokenTapped() {
        guard let provider = spikeTokenProvider else { return }
        let alert = UIAlertController(
            title: "Perbarui Access Token (0.5B)",
            message: "Tempel token baru atau pulihkan token asli untuk menguji recovery 401 tanpa reload.",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "ya29...."
            tf.autocorrectionType = .no
            tf.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "Pulihkan Token Asli", style: .default) { [weak self] _ in
            provider.setSimulateCorruptToken(false)
            self?.updateCorruptButtonAppearance()
            self?.updateStatusBanner(nil, showRetry: false)
        })
        alert.addAction(UIAlertAction(title: "Simpan Token Baru", style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text ?? ""
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                provider.updateRealToken(text)
                self?.updateCorruptButtonAppearance()
                self?.updateStatusBanner(nil, showRetry: false)
            }
        })
        alert.addAction(UIAlertAction(title: "Batal", style: .cancel))
        present(alert, animated: true)
    }

    private func updateCorruptButtonAppearance() {
        let isCorrupt = spikeTokenProvider?.isSimulatingCorruptToken ?? false
        corruptTokenButton.setTitle(isCorrupt ? "401 Aktif (Pulihkan)" : "Rusak Token (401)", for: .normal)
        corruptTokenButton.setTitleColor(.white, for: .normal)
        corruptTokenButton.backgroundColor = isCorrupt
            ? UIColor.systemRed.withAlphaComponent(0.9)
            : UIColor.systemOrange.withAlphaComponent(0.85)
    }

    private func presentTrackPicker(kind: TrackKind, title: String) {
        let all = engine?.tracks() ?? []
        let filtered = all.filter { $0.kind == kind }

        let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        let noneSelected = !filtered.contains(where: { $0.isSelected })
        sheet.addAction(UIAlertAction(title: noneSelected ? "✓ Mati" : "Mati", style: .default) { [weak self] _ in
            self?.engine?.select(nil, kind: kind)
        })

        for track in filtered {
            let prefix = track.isSelected ? "✓ " : ""
            sheet.addAction(UIAlertAction(title: prefix + track.displayTitle, style: .default) { [weak self] _ in
                self?.engine?.select(track, kind: kind)
            })
        }
        sheet.addAction(UIAlertAction(title: "Batal", style: .cancel))

        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }

    static func decodeDisplayName(_ name: String) -> String {
        let firstPass = name.removingPercentEncoding ?? name
        if firstPass.contains("%"), let secondPass = firstPass.removingPercentEncoding {
            return secondPass
        }
        return firstPass
    }

    static func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

extension SpikePlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let touchedView = touch.view {
            if touchedView is UIControl || touchedView.isDescendant(of: topBar) || touchedView.isDescendant(of: bottomBar) || touchedView.isDescendant(of: driveTestBar) || touchedView.isDescendant(of: statusPillStack) {
                return false
            }
        }
        return true
    }
}
