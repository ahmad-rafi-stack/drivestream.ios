import AVFoundation
import MediaPlayer
import UIKit

/// Modern YouTube-style full-screen UIKit video player (PRD §5, §6, §7, §8, §9 & M3/M4).
/// Uses `PlayerEngine` (`MPVEngine` + `DriveByteSource`) without ever importing `Libmpv`.
final class VideoPlayerViewController: UIViewController {
    private static let speedOptions: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private var currentVideo: DriveItem
    private let accountId: String
    private let renderer: RendererOption
    private var initialStartAt: Double
    private var initialDuration: Double
    private let playlistLoader: FolderPlaylistLoader?

    private var engine: MPVEngine!
    private var currentMetalView: MetalLayerView!
    private var hasShutDown = false

    // View Hierarchy (strict sibling isolation: video -> poster -> gestureSurface -> feedback -> HUD -> lockOverlay)
    private let videoContainerView = UIView()
    private let posterImageView = UIImageView()
    private var posterFallbackTask: Task<Void, Never>?
    private let gestureSurface = UIView()
    private let leftRippleView = SeekRippleOverlayView()
    private let rightRippleView = SeekRippleOverlayView()
    private let horizontalSeekOverlay = UIView()
    private let horizontalSeekDeltaLabel = UILabel()
    private let horizontalSeekTimeLabel = UILabel()
    private let speed2xPill = UILabel()
    private let toastLabel = UILabel()
    private let brightnessEdgeBar = VerticalAdjustHUDView(kind: .brightness)
    private let volumeEdgeBar = VerticalAdjustHUDView(kind: .volume)

    // Floating chapter skip pill (independent of HUD for real OP/ED chapters) & manual +85s pill (follows HUD)
    private let chapterSkipPillButton = UIButton(type: .system)
    private let manualSkipOPButton = UIButton(type: .system)
    private var currentChapters: [MediaChapter] = []
    private var detectedSkipSegments: [SkipSegment] = []
    private var autoSkippedChapterIndices: Set<Int> = []
    private var activeChapterSkipSegment: SkipSegment?
    private var hasUsedManualSkipOPForCurrentVideo = false

    // Offscreen MPVolumeView so right-side volume swipe adjusts system volume silently without native HUD
    private let hiddenVolumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 100, height: 44))
    private var mpvFallbackVolume: Float = 1.0
    private var volumeBoostPercent: Double = 100.0
    private var suppressVolumeRestoreOneUntil: CFTimeInterval = 0
    private var outputVolumeObservation: NSKeyValueObservation?
    private var lastObservedSystemVolume: Float?
    private var lastGestureVolumeChangeAt: TimeInterval = 0

    // Optional Diagnostics HUD (toggled in Settings -> default OFF)
    private let diagHUDContainer = UIView()
    private let diagHUDLabel = UILabel()
    private var diagHUDTimer: Timer?
    private var latestTelemetry = PlayerTelemetry()

    private let hudContainer = PassthroughContainerView()
    private let topBar = UIView()
    private let topGradientLayer = CAGradientLayer()
    private let bottomBar = UIView()
    private let bottomGradientLayer = CAGradientLayer()

    private let lockOverlay = ScreenLockOverlayView()

    // Top bar controls
    private let backButton = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let rightControlsStack = UIStackView()
    private let audioButton = UIButton(type: .system)
    private let subtitleButton = UIButton(type: .system)
    private let recordButton = UIButton(type: .system)
    private let speedButton = UIButton(type: .system)
    private let fillButton = UIButton(type: .system)
    private let lockButton = UIButton(type: .system)

    // 720p Clip Recording state (Opsi 2A: 100% clean full-screen clip, single tap to stop after 0.8s grace)
    private let clipRecorder = ClipRecorderManager()
    private var isRecordingClip = false
    private var isStartingClipRecord = false
    private var clipRecordingStartedAt: CFTimeInterval = 0
    private var orientationModeBeforeRecording: OrientationMode?
    private var canvasTapGesture: UITapGestureRecognizer!

    // Center controls
    private let centerPlayButton = UIButton(type: .system)
    private let statusStack = UIStackView()
    private let statusLabel = UILabel()
    private let retryButton = UIButton(type: .system)

    // Bottom bar controls
    private let scrubber = CustomScrubberControl()
    private let scrubTimePill = UILabel()
    private var scrubTimePillCenterXConstraint: NSLayoutConstraint!
    private let timeLabel = UILabel()
    private let muteButton = UIButton(type: .system)
    private let prevButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let rotateButton = UIButton(type: .system)

    // Playback & Screen Lock state (persisted across background & Prev/Next episode switches)
    private var hudVisible = true
    private var hudAutoHideWorkItem: DispatchWorkItem?
    private var toastHideWorkItem: DispatchWorkItem?
    private var isPaused = false
    private var pendingPauseTarget: Bool?
    private var pendingPauseSetAt: TimeInterval = 0
    private var isMuted = false
    private var isFillMode = false
    private var playbackSpeed: Double = 1.0
    private var currentPosition: Double = 0
    private var currentDuration: Double = 0
    private var isEngineLoading = true
    private var activeEngineGeneration: Int = 0

    // Rotation fade mask state (prevents stale MoltenVK viewport corner glitch during Portrait <-> Landscape)
    private var rotationTransitionToken: Int = 0
    private var isRotationTransitionActive: Bool = false
    private var rotationAnimationFinished: Bool = true
    private var rotationReconfigCompleted: Bool = true
    private var rotationMaskTimeoutWorkItem: DispatchWorkItem?

    private var isScreenLocked = false
    private var orientationModeBeforeLock: OrientationMode = .free
    private var initialRestoreLocked: Bool = false
    private var initialRestoreOrientationKey: String?

    // Vertical Brightness/Volume gesture state
    private enum VerticalAdjustKind {
        case brightness
        case volume
    }
    private var activeVerticalAdjust: VerticalAdjustKind?
    private var verticalAdjustStartValue: Float = 0.5
    private var initialScreenBrightness: CGFloat?
    private var verticalAdjustPanGesture: UIPanGestureRecognizer!
    private var zoomPanGesture: UIPanGestureRecognizer!
    private var horizontalSeekPanGesture: UIPanGestureRecognizer!
    private var longPressGesture: UILongPressGestureRecognizer!
    private var pinchGesture: UIPinchGestureRecognizer!

    // Center horizontal swipe seek state (VLC-style delta + target time without opening bottom HUD)
    private var isHorizontalSeeking = false
    private var horizontalSeekStartPosition: Double = 0
    private var horizontalSeekTargetPosition: Double = 0
    private var lastHorizontalPreviewSentAt: CFTimeInterval = 0
    private var horizontalSeekPreviewWorkItem: DispatchWorkItem?

    // Per-folder track preferences state
    private var hasAppliedFolderTrackPrefs = false

    // Gesture state (30% left / 40% center / 30% right, <= 0.24s & <= 48pt double-tap, 0.60s accumulation)
    private var singleTapWorkItem: DispatchWorkItem?
    private var skipWindowWorkItem: DispatchWorkItem?
    private var skipCommitWorkItem: DispatchWorkItem?
    private var lastTapSide: TapZone?
    private var lastTapLocation: CGPoint = .zero
    private var lastTapTime: TimeInterval = 0
    private var accumulatedSkipSeconds: Int = 0
    private var skipBasePosition: Double = 0

    private var isHolding2x = false
    private var speedBefore2xHold: Double = 1.0

    private var zoomScale: CGFloat = 1.0
    private var pinchStartScale: CGFloat = 1.0
    private var pinchStartPan: CGPoint = .zero
    private var pinchStartLocation: CGPoint = .zero
    private var panOffsetX: CGFloat = 0.0
    private var panOffsetY: CGFloat = 0.0
    private var isPinching: Bool = false

    // External subtitles
    private var autoLoadedExternalSubIds: Set<String> = []
    private var inFlightExternalSubIds: Set<String> = []
    private var externalSubTask: Task<Void, Never>?
    private var manualSubTask: Task<Void, Never>?

    private var lifecycleObservers: [NSObjectProtocol] = []

    private enum TapZone {
        case left
        case center
        case right
    }

    init(
        video: DriveItem,
        accountId: String,
        renderer: RendererOption = .gpuNext,
        startAt: Double = 0,
        initialDuration: Double = 0,
        playlistLoader: FolderPlaylistLoader? = nil,
        restoreOrientationMode: String? = nil,
        restoreScreenLocked: Bool = false
    ) {
        self.currentVideo = video
        self.accountId = accountId
        self.renderer = renderer
        self.initialStartAt = max(0, startAt)
        self.initialDuration = (initialDuration.isFinite && initialDuration > 0) ? initialDuration : 0
        self.playlistLoader = playlistLoader
        self.initialRestoreOrientationKey = restoreOrientationMode
        self.initialRestoreLocked = restoreScreenLocked
        super.init(nibName: nil, bundle: nil)

        modalPresentationStyle = .fullScreen
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopObservingHardwareVolume()
        cancelTimersAndTasks()
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        lifecycleObservers.removeAll()
        DiagnosticLogger.shared.log(.info, category: "VideoPlayerVC", "deinit")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return OrientationLockManager.shared.supportedInterfaceOrientations
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return !hudVisible || isScreenLocked
    }

    /// PRD §9: Defer system edge gestures so player interactions & screen lock stay protected.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return .all
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.clipsToBounds = true

        // Grab 0ms scene/grid poster BEFORE clearing DriveImagePipeline memory cache for 3 GB RAM headroom.
        let initialPoster = ContinueThumbCache.shared.loadThumbnail(
            accountId: accountId,
            fileId: currentVideo.effectiveId
        ) ?? DriveImagePipeline.shared.cachedThumbnail(for: currentVideo, accountId: accountId)
        DriveImagePipeline.shared.clearMemoryCache(reason: "videoPlayerOpen")

        setupVideoContainer()
        setupPosterImageView()
        setupGestureSurface()
        setupFeedbackOverlays()
        setupDiagnosticsHUDIfEnabled()
        setupHUDOverlay()
        setupScreenLockOverlay()
        setupLifecycleObservers()

        // Keep MPVolumeView mounted offscreen so system volume slider is ready
        hiddenVolumeView.alpha = 0.01
        hiddenVolumeView.isUserInteractionEnabled = false
        view.addSubview(hiddenVolumeView)

        let initialMetal = MetalLayerView(frame: view.bounds)
        attachMetalView(initialMetal)

        let tokenProvider = AccountDriveTokenProvider(accountId: accountId)
        engine = MPVEngine(
            renderer: renderer,
            metalLayerView: initialMetal,
            tokenProvider: tokenProvider
        ) { [weak self] recreatedMetal in
            guard let self = self else { return }
            self.attachMetalView(recreatedMetal)
            self.resyncEnginePreferencesAfterRecreate()
        }

        engine.onEvent = { [weak self] event in
            self?.handleEngineEvent(event)
        }

        playlistLoader?.onPlaylistUpdated = { [weak self] in
            self?.updateEpisodeNavButtons()
            self?.autoDetectExternalSubtitlesForCurrentVideo()
        }
        playlistLoader?.loadRemainingPagesIfNeeded()

        loadVideo(
            currentVideo,
            startAt: initialStartAt,
            initialDuration: initialDuration,
            preloadedPoster: initialPoster
        )

        // Apply restored orientation/lock state when launched from cold-start jetsam recovery
        var restoredBaseOrientation: OrientationMode = .free
        if let restoredOrientation = initialRestoreOrientationKey {
            if restoredOrientation == "landscape" {
                restoredBaseOrientation = .landscape
                OrientationLockManager.shared.applyMode(.landscape, viewController: self)
            } else if restoredOrientation.hasPrefix("pinned:"),
                      let raw = Int(restoredOrientation.dropFirst("pinned:".count)),
                      let side = UIInterfaceOrientation(rawValue: raw) {
                restoredBaseOrientation = (side == .landscapeLeft || side == .landscapeRight) ? .landscape : .free
                OrientationLockManager.shared.applyMode(.pinned(side), viewController: self)
            }
        }
        if initialRestoreLocked {
            engageScreenLock()
            orientationModeBeforeLock = restoredBaseOrientation
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        startObservingHardwareVolume()
        if !isScreenLocked {
            scheduleHUDAutoHide()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
        // PRD §9: Reset orientation to free ONLY when actually being dismissed (not when sheets appear)
        if isBeingDismissed {
            restoreScreenBrightnessIfAdjusted()
            OrientationLockManager.shared.resetToFreeIfDismissing(self)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopObservingHardwareVolume()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        if isRecordingClip || isStartingClipRecord {
            stopClipRecording(reason: "memoryWarning", saveResult: true)
        }
        if posterImageView.isHidden || !isEngineLoading {
            posterImageView.image = nil
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topGradientLayer.frame = topBar.bounds
        bottomGradientLayer.frame = bottomBar.bounds
        CATransaction.commit()
        currentMetalView?.syncDrawableSize(reason: "VideoPlayerVC.viewDidLayoutSubviews")
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)

        let sizeChanged = abs(size.width - view.bounds.width) > 1.0 || abs(size.height - view.bounds.height) > 1.0
        var transitionToken: Int? = nil

        if sizeChanged && !hasShutDown {
            rotationTransitionToken &+= 1
            let token = rotationTransitionToken
            transitionToken = token
            isRotationTransitionActive = true
            rotationAnimationFinished = false
            rotationReconfigCompleted = false

            videoContainerView.layer.removeAllAnimations()
            UIView.animate(withDuration: 0.08, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                self.videoContainerView.alpha = 0
            }

            rotationMaskTimeoutWorkItem?.cancel()
            let timeoutWork = DispatchWorkItem { [weak self] in
                self?.finishRotationMaskIfReady(token: token, force: true)
            }
            rotationMaskTimeoutWorkItem = timeoutWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: timeoutWork)
        }

        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self = self else { return }
            self.view.layoutIfNeeded()
            if self.zoomScale > 1.01 {
                self.clampPan(for: size)
                self.applyVideoTransform(animated: false)
            }
            self.currentMetalView?.syncDrawableSize(
                reason: "VideoPlayerVC.viewWillTransition.alongside",
                immediate: true
            )
        }, completion: { [weak self] _ in
            guard let self = self else { return }
            self.view.layoutIfNeeded()
            self.currentMetalView?.syncDrawableSize(
                reason: "VideoPlayerVC.viewWillTransition.completion",
                forceNotify: true,
                immediate: true
            )
            if let token = transitionToken, self.rotationTransitionToken == token {
                self.rotationAnimationFinished = true
                self.finishRotationMaskIfReady(token: token, force: false)
            }
        })
    }

    private func finishRotationMaskIfReady(token: Int, force: Bool) {
        guard isRotationTransitionActive, rotationTransitionToken == token else { return }
        guard force || (rotationAnimationFinished && rotationReconfigCompleted) else { return }
        isRotationTransitionActive = false
        rotationMaskTimeoutWorkItem?.cancel()
        rotationMaskTimeoutWorkItem = nil
        UIView.animate(
            withDuration: 0.14,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseOut]
        ) {
            self.videoContainerView.alpha = 1.0
        }
    }

    private func resetRotationMaskImmediately() {
        rotationTransitionToken &+= 1
        isRotationTransitionActive = false
        rotationAnimationFinished = true
        rotationReconfigCompleted = true
        rotationMaskTimeoutWorkItem?.cancel()
        rotationMaskTimeoutWorkItem = nil
        videoContainerView.layer.removeAllAnimations()
        videoContainerView.alpha = 1.0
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

    private func setupPosterImageView() {
        posterImageView.translatesAutoresizingMaskIntoConstraints = false
        posterImageView.contentMode = .scaleAspectFit
        posterImageView.backgroundColor = .black
        posterImageView.clipsToBounds = true
        posterImageView.isUserInteractionEnabled = false
        posterImageView.alpha = 0
        posterImageView.isHidden = true
        view.addSubview(posterImageView)
        NSLayoutConstraint.activate([
            posterImageView.topAnchor.constraint(equalTo: view.topAnchor),
            posterImageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            posterImageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            posterImageView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    private func attachMetalView(_ metalView: MetalLayerView) {
        currentMetalView?.onDrawableSizeChanged = nil
        currentMetalView?.removeFromSuperview()
        currentMetalView = metalView
        metalView.translatesAutoresizingMaskIntoConstraints = false
        metalView.onDrawableSizeChanged = { [weak self] newSize, immediate in
            self?.engine?.notifyDrawableSizeChanged(newSize, immediate: immediate)
        }
        videoContainerView.addSubview(metalView)
        NSLayoutConstraint.activate([
            metalView.topAnchor.constraint(equalTo: videoContainerView.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: videoContainerView.bottomAnchor),
            metalView.leadingAnchor.constraint(equalTo: videoContainerView.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: videoContainerView.trailingAnchor)
        ])
        view.layoutIfNeeded()
        metalView.syncDrawableSize(reason: "VideoPlayerVC.attachMetalView")
    }

    private func setupGestureSurface() {
        gestureSurface.translatesAutoresizingMaskIntoConstraints = false
        gestureSurface.backgroundColor = .clear
        view.addSubview(gestureSurface)
        NSLayoutConstraint.activate([
            gestureSurface.topAnchor.constraint(equalTo: view.topAnchor),
            gestureSurface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            gestureSurface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            gestureSurface.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        // 1. Unified tap recognizer with strict 30%/40%/30% zones and <= 0.24s / <= 48pt double-tap check
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleCanvasTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = self
        canvasTapGesture = tap
        gestureSurface.addGestureRecognizer(tap)

        // 2. Right-side 40% long-press >= 0.35s for 2x speed hold (tight allowableMovement so vertical volume swipe never conflicts)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleRightLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 12
        longPress.delegate = self
        longPressGesture = longPress
        gestureSurface.addGestureRecognizer(longPress)

        // 3. Pinch-to-zoom (1x - 4x)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        pinchGesture = pinch
        gestureSurface.addGestureRecognizer(pinch)

        // 4. Pan while zoomed (> 1.01x) — supports 1 or 2 fingers seamlessly with incremental delta
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleZoomPan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        zoomPanGesture = pan
        gestureSurface.addGestureRecognizer(pan)

        // 5. Vertical swipe on left 35% (Brightness) & right 35% (Volume) when unzoomed (<= 1.01x)
        let verticalPan = UIPanGestureRecognizer(target: self, action: #selector(handleVerticalAdjustPan(_:)))
        verticalPan.minimumNumberOfTouches = 1
        verticalPan.maximumNumberOfTouches = 1
        verticalPan.delegate = self
        verticalAdjustPanGesture = verticalPan
        gestureSurface.addGestureRecognizer(verticalPan)

        // 6. Center horizontal swipe seek (VLC-style delta + target time without opening bottom HUD)
        let horizontalPan = UIPanGestureRecognizer(target: self, action: #selector(handleHorizontalSeekPan(_:)))
        horizontalPan.minimumNumberOfTouches = 1
        horizontalPan.maximumNumberOfTouches = 1
        horizontalPan.delegate = self
        horizontalSeekPanGesture = horizontalPan
        gestureSurface.addGestureRecognizer(horizontalPan)
    }

    private func setupFeedbackOverlays() {
        leftRippleView.translatesAutoresizingMaskIntoConstraints = false
        rightRippleView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(leftRippleView)
        view.addSubview(rightRippleView)

        NSLayoutConstraint.activate([
            leftRippleView.topAnchor.constraint(equalTo: view.topAnchor),
            leftRippleView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            leftRippleView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            leftRippleView.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.34),

            rightRippleView.topAnchor.constraint(equalTo: view.topAnchor),
            rightRippleView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            rightRippleView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rightRippleView.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.34)
        ])

        speed2xPill.translatesAutoresizingMaskIntoConstraints = false
        speed2xPill.text = "  2x ⏩  "
        speed2xPill.textColor = .white
        speed2xPill.font = .systemFont(ofSize: 14, weight: .bold)
        speed2xPill.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        speed2xPill.layer.cornerRadius = 14
        speed2xPill.clipsToBounds = true
        speed2xPill.alpha = 0
        speed2xPill.isUserInteractionEnabled = false
        view.addSubview(speed2xPill)

        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastLabel.textColor = .white
        toastLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        toastLabel.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        toastLabel.layer.cornerRadius = 12
        toastLabel.clipsToBounds = true
        toastLabel.textAlignment = .center
        toastLabel.alpha = 0
        toastLabel.isUserInteractionEnabled = false
        view.addSubview(toastLabel)

        horizontalSeekOverlay.translatesAutoresizingMaskIntoConstraints = false
        horizontalSeekOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        horizontalSeekOverlay.layer.cornerRadius = 14
        horizontalSeekOverlay.clipsToBounds = true
        horizontalSeekOverlay.alpha = 0
        horizontalSeekOverlay.isUserInteractionEnabled = false
        view.addSubview(horizontalSeekOverlay)

        horizontalSeekDeltaLabel.textColor = .white
        horizontalSeekDeltaLabel.font = .monospacedDigitSystemFont(ofSize: 22, weight: .bold)
        horizontalSeekDeltaLabel.textAlignment = .center

        horizontalSeekTimeLabel.textColor = UIColor.white.withAlphaComponent(0.82)
        horizontalSeekTimeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        horizontalSeekTimeLabel.textAlignment = .center

        let horizontalSeekStack = UIStackView(arrangedSubviews: [horizontalSeekDeltaLabel, horizontalSeekTimeLabel])
        horizontalSeekStack.translatesAutoresizingMaskIntoConstraints = false
        horizontalSeekStack.axis = .vertical
        horizontalSeekStack.alignment = .center
        horizontalSeekStack.spacing = 3
        horizontalSeekOverlay.addSubview(horizontalSeekStack)

        brightnessEdgeBar.translatesAutoresizingMaskIntoConstraints = false
        volumeEdgeBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(brightnessEdgeBar)
        view.addSubview(volumeEdgeBar)

        configureSkipPillButton(chapterSkipPillButton, action: #selector(handleChapterSkipPillTapped))
        view.addSubview(chapterSkipPillButton)

        NSLayoutConstraint.activate([
            speed2xPill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 14),
            speed2xPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            speed2xPill.heightAnchor.constraint(equalToConstant: 28),

            toastLabel.topAnchor.constraint(equalTo: speed2xPill.bottomAnchor, constant: 10),
            toastLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toastLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),

            horizontalSeekOverlay.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            horizontalSeekOverlay.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            horizontalSeekOverlay.widthAnchor.constraint(greaterThanOrEqualToConstant: 148),
            horizontalSeekStack.topAnchor.constraint(equalTo: horizontalSeekOverlay.topAnchor, constant: 10),
            horizontalSeekStack.bottomAnchor.constraint(equalTo: horizontalSeekOverlay.bottomAnchor, constant: -10),
            horizontalSeekStack.leadingAnchor.constraint(equalTo: horizontalSeekOverlay.leadingAnchor, constant: 18),
            horizontalSeekStack.trailingAnchor.constraint(equalTo: horizontalSeekOverlay.trailingAnchor, constant: -18),

            brightnessEdgeBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 22),
            brightnessEdgeBar.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            volumeEdgeBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -22),
            volumeEdgeBar.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            chapterSkipPillButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            chapterSkipPillButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -92),
            chapterSkipPillButton.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func setupDiagnosticsHUDIfEnabled() {
        guard AppPreferences.shared.showPlayerDiagnosticsHUD else { return }

        diagHUDContainer.translatesAutoresizingMaskIntoConstraints = false
        diagHUDContainer.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        diagHUDContainer.layer.cornerRadius = 8
        diagHUDContainer.isUserInteractionEnabled = false
        view.addSubview(diagHUDContainer)

        diagHUDLabel.translatesAutoresizingMaskIntoConstraints = false
        diagHUDLabel.textColor = UIColor(red: 0.85, green: 1.0, blue: 0.85, alpha: 1.0)
        diagHUDLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        diagHUDLabel.numberOfLines = 0
        diagHUDContainer.addSubview(diagHUDLabel)

        NSLayoutConstraint.activate([
            diagHUDContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            diagHUDContainer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            diagHUDContainer.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.72),

            diagHUDLabel.topAnchor.constraint(equalTo: diagHUDContainer.topAnchor, constant: 6),
            diagHUDLabel.bottomAnchor.constraint(equalTo: diagHUDContainer.bottomAnchor, constant: -6),
            diagHUDLabel.leadingAnchor.constraint(equalTo: diagHUDContainer.leadingAnchor, constant: 8),
            diagHUDLabel.trailingAnchor.constraint(equalTo: diagHUDContainer.trailingAnchor, constant: -8)
        ])

        refreshDiagnosticsHUDText()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshDiagnosticsHUDText()
        }
        RunLoop.main.add(timer, forMode: .common)
        diagHUDTimer = timer
    }

    private func refreshDiagnosticsHUDText() {
        guard AppPreferences.shared.showPlayerDiagnosticsHUD else { return }
        let fp = SystemMetricsMonitor.formatMB(SystemMetricsMonitor.currentPhysFootprintBytes())
        let avail = SystemMetricsMonitor.formatMB(SystemMetricsMonitor.currentAvailableMemoryBytes())
        let thermal = SystemMetricsMonitor.thermalStateLabel(for: ProcessInfo.processInfo.thermalState)
        let tel = latestTelemetry
        let lines = [
            "RAM: \(fp) | Avail: \(avail) | \(thermal)",
            "VO: \(tel.vo) | HWDec: \(tel.hwdecCurrent) | \(tel.state.rawValue)",
            String(format: "Drops: %lld/%lld | Cache: %.1fs | HTTP: %d", tel.frameDropCount, tel.decoderFrameDropCount, tel.demuxerCacheDuration, tel.activeHTTPRequests)
        ]
        diagHUDLabel.text = lines.joined(separator: "\n")
    }

    private func setupHUDOverlay() {
        hudContainer.translatesAutoresizingMaskIntoConstraints = false
        hudContainer.backgroundColor = .clear
        view.addSubview(hudContainer)
        NSLayoutConstraint.activate([
            hudContainer.topAnchor.constraint(equalTo: view.topAnchor),
            hudContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hudContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hudContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        setupTopBar()
        setupCenterControls()
        setupBottomBar()
    }

    private func setupScreenLockOverlay() {
        lockOverlay.translatesAutoresizingMaskIntoConstraints = false
        lockOverlay.onUnlocked = { [weak self] in
            self?.disengageScreenLock()
        }
        view.addSubview(lockOverlay)
        NSLayoutConstraint.activate([
            lockOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            lockOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            lockOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            lockOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    private func setupTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = .clear
        hudContainer.addSubview(topBar)

        topGradientLayer.colors = [
            UIColor.black.withAlphaComponent(0.78).cgColor,
            UIColor.black.withAlphaComponent(0.32).cgColor,
            UIColor.clear.cgColor
        ]
        topGradientLayer.locations = [0.0, 0.72, 1.0]
        topBar.layer.insertSublayer(topGradientLayer, at: 0)

        backButton.translatesAutoresizingMaskIntoConstraints = false
        configureIconButton(backButton, systemName: "chevron.left", pointSize: 19, action: #selector(handleCloseTapped))
        backButton.setContentHuggingPriority(.required, for: .horizontal)
        backButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Distinct `headphones` icon for Audio Track so it never confuses with bottom bar's Mute icon
        configureIconButton(audioButton, systemName: "headphones", pointSize: 16, action: #selector(handleAudioTapped))
        configureIconButton(subtitleButton, systemName: "captions.bubble", pointSize: 16, action: #selector(handleSubtitleTapped))
        configureIconButton(recordButton, systemName: "record.circle", pointSize: 16, action: #selector(handleRecordClipTapped))
        configureIconButton(fillButton, systemName: "arrow.up.left.and.arrow.down.right", pointSize: 15, action: #selector(handleFillToggleTapped))
        configureIconButton(lockButton, systemName: "lock.open", pointSize: 16, action: #selector(handleLockTapped))

        speedButton.setTitle("1x", for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        speedButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 6, bottom: 10, right: 6)
        speedButton.addTarget(self, action: #selector(handleSpeedTapped), for: .touchUpInside)

        // Tightly grouped trailing controls so there is never an awkward gap in Landscape or Portrait
        rightControlsStack.translatesAutoresizingMaskIntoConstraints = false
        rightControlsStack.axis = .horizontal
        rightControlsStack.spacing = 1
        rightControlsStack.alignment = .center
        rightControlsStack.setContentHuggingPriority(.required, for: .horizontal)
        rightControlsStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        [audioButton, subtitleButton, recordButton, speedButton, fillButton, lockButton].forEach {
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
            rightControlsStack.addArrangedSubview($0)
        }

        topBar.addSubview(backButton)
        topBar.addSubview(titleLabel)
        topBar.addSubview(rightControlsStack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: hudContainer.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor),

            backButton.topAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.topAnchor, constant: 4),
            backButton.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -14),
            backButton.leadingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.leadingAnchor, constant: 6),
            backButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            backButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            titleLabel.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: rightControlsStack.leadingAnchor, constant: -8),

            rightControlsStack.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            rightControlsStack.trailingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.trailingAnchor, constant: -8)
        ])
    }

    private func setupCenterControls() {
        centerPlayButton.translatesAutoresizingMaskIntoConstraints = false
        centerPlayButton.tintColor = .white
        centerPlayButton.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        centerPlayButton.layer.cornerRadius = 32
        centerPlayButton.setImage(
            UIImage(systemName: "pause.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .bold)),
            for: .normal
        )
        centerPlayButton.addTarget(self, action: #selector(handlePlayPauseTapped), for: .touchUpInside)
        hudContainer.addSubview(centerPlayButton)

        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusStack.axis = .vertical
        statusStack.alignment = .center
        statusStack.spacing = 8
        statusStack.isHidden = true
        view.addSubview(statusStack)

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
        retryButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        retryButton.isHidden = true
        retryButton.addTarget(self, action: #selector(handleRetryTapped), for: .touchUpInside)

        statusStack.addArrangedSubview(statusLabel)
        statusStack.addArrangedSubview(retryButton)

        NSLayoutConstraint.activate([
            centerPlayButton.centerXAnchor.constraint(equalTo: hudContainer.centerXAnchor),
            centerPlayButton.centerYAnchor.constraint(equalTo: hudContainer.centerYAnchor),
            centerPlayButton.widthAnchor.constraint(equalToConstant: 64),
            centerPlayButton.heightAnchor.constraint(equalToConstant: 64),

            statusStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusStack.topAnchor.constraint(equalTo: centerPlayButton.bottomAnchor, constant: 16),
            statusStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            statusStack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20)
        ])
    }

    private func setupBottomBar() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.backgroundColor = .clear
        hudContainer.addSubview(bottomBar)

        bottomGradientLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.38).cgColor,
            UIColor.black.withAlphaComponent(0.82).cgColor
        ]
        bottomGradientLayer.locations = [0.0, 0.35, 1.0]
        bottomBar.layer.insertSublayer(bottomGradientLayer, at: 0)

        scrubber.translatesAutoresizingMaskIntoConstraints = false
        scrubber.onScrubBegan = { [weak self] in
            guard let self = self else { return }
            self.cancelHUDAutoHide()
            self.engine?.beginScrubbing()
            self.setScrubTimePillVisible(true)
        }
        scrubber.onPreviewChanged = { [weak self] previewTime, thumbCenterX in
            guard let self = self else { return }
            self.updateTimeLabel(position: previewTime, duration: self.currentDuration)
            self.updateScrubTimePill(time: previewTime, thumbCenterXInScrubber: thumbCenterX)
        }
        scrubber.onPreviewSeekRequested = { [weak self] target in
            self?.engine?.previewScrub(to: target)
        }
        scrubber.onScrubEnded = { [weak self] finalTarget in
            guard let self = self else { return }
            self.setScrubTimePillVisible(false)
            self.markSkipSegmentAsManualIfInside(position: finalTarget)
            self.engine?.endScrubbing(seekTo: finalTarget)
            self.scheduleHUDAutoHide()
        }
        scrubber.onScrubCancelled = { [weak self] in
            guard let self = self else { return }
            self.setScrubTimePillVisible(false)
            self.updateTimeLabel(position: self.currentPosition, duration: self.currentDuration)
            self.engine?.cancelScrubbing()
            self.scheduleHUDAutoHide()
        }

        scrubTimePill.translatesAutoresizingMaskIntoConstraints = false
        scrubTimePill.textColor = .white
        scrubTimePill.font = .monospacedDigitSystemFont(ofSize: 14, weight: .bold)
        scrubTimePill.textAlignment = .center
        scrubTimePill.backgroundColor = UIColor.black.withAlphaComponent(0.82)
        scrubTimePill.layer.cornerRadius = 13
        scrubTimePill.layer.borderWidth = 0.5
        scrubTimePill.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        scrubTimePill.clipsToBounds = true
        scrubTimePill.alpha = 0
        scrubTimePill.isUserInteractionEnabled = false
        hudContainer.addSubview(scrubTimePill)

        configureSkipPillButton(manualSkipOPButton, action: #selector(handleManualSkipOPTapped))
        hudContainer.addSubview(manualSkipOPButton)

        timeLabel.text = "00:00 / 00:00"
        timeLabel.textColor = .white
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)

        configureIconButton(muteButton, systemName: "speaker.wave.2.fill", pointSize: 16, action: #selector(handleMuteTapped))
        configureIconButton(prevButton, systemName: "backward.end.fill", pointSize: 16, action: #selector(handlePrevEpisodeTapped))
        configureIconButton(nextButton, systemName: "forward.end.fill", pointSize: 16, action: #selector(handleNextEpisodeTapped))
        configureIconButton(rotateButton, systemName: "rotate.right", pointSize: 16, action: #selector(handleRotateTapped))

        let bottomControlsRow = UIStackView(arrangedSubviews: [
            timeLabel,
            UIView(),
            muteButton,
            prevButton,
            nextButton,
            rotateButton
        ])
        bottomControlsRow.axis = .horizontal
        bottomControlsRow.spacing = 6
        bottomControlsRow.alignment = .center

        let bottomStack = UIStackView(arrangedSubviews: [scrubber, bottomControlsRow])
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        bottomStack.axis = .vertical
        bottomStack.spacing = 0
        bottomBar.addSubview(bottomStack)

        scrubTimePillCenterXConstraint = scrubTimePill.centerXAnchor.constraint(
            equalTo: hudContainer.leadingAnchor,
            constant: 60
        )

        NSLayoutConstraint.activate([
            bottomBar.bottomAnchor.constraint(equalTo: hudContainer.bottomAnchor),
            bottomBar.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor),

            scrubber.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            scrubTimePill.bottomAnchor.constraint(equalTo: scrubber.topAnchor, constant: -8),
            scrubTimePill.heightAnchor.constraint(equalToConstant: 26),
            scrubTimePillCenterXConstraint,

            manualSkipOPButton.trailingAnchor.constraint(equalTo: hudContainer.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            manualSkipOPButton.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -10),
            manualSkipOPButton.heightAnchor.constraint(equalToConstant: 36),

            bottomStack.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 10),
            bottomStack.bottomAnchor.constraint(equalTo: bottomBar.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            bottomStack.leadingAnchor.constraint(equalTo: bottomBar.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            bottomStack.trailingAnchor.constraint(equalTo: bottomBar.safeAreaLayoutGuide.trailingAnchor, constant: -12)
        ])
    }

    private func configureSkipPillButton(_ button: UIButton, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 13, weight: .bold)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.76)
        button.layer.cornerRadius = 18
        button.layer.borderWidth = 0.8
        button.layer.borderColor = UIColor.white.withAlphaComponent(0.28).cgColor
        button.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        button.alpha = 0
        button.isHidden = true
        button.addTarget(self, action: action, for: .touchUpInside)
    }

    private func configureIconButton(_ button: UIButton, systemName: String, pointSize: CGFloat, action: Selector) {
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        button.setImage(UIImage(systemName: systemName, withConfiguration: cfg), for: .normal)
        button.tintColor = .white
        button.contentEdgeInsets = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        button.addTarget(self, action: action, for: .touchUpInside)
    }

    // MARK: - Screen Lock (PRD §9 & M4)

    private func engageScreenLock() {
        guard !isScreenLocked else { return }
        isScreenLocked = true

        // Cancel any active scrubber drag or horizontal swipe seek cleanly so mpv never stays paused under lock
        scrubber.cancelActiveScrub()
        setScrubTimePillVisible(false, animated: false)
        cancelActiveHorizontalSeek()

        // End any active 2x hold cleanly
        if isHolding2x {
            isHolding2x = false
            engine?.setSpeed(speedBefore2xHold)
            speed2xPill.alpha = 0
        }
        singleTapWorkItem?.cancel()
        skipWindowWorkItem?.cancel()
        skipCommitWorkItem?.cancel()
        accumulatedSkipSeconds = 0

        // Freeze orientation to current active side so screen never flips 180° while lying down
        orientationModeBeforeLock = OrientationLockManager.shared.mode
        OrientationLockManager.shared.pinCurrentOrientation(viewController: self)

        // Disable ALL gestures on gestureSurface so 0 gestures leak through
        gestureSurface.gestureRecognizers?.forEach { $0.isEnabled = false }

        // Update lock button icon & hide HUD
        lockButton.setImage(
            UIImage(systemName: "lock.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        setHUDVisible(false)
        updateSkipPillsForCurrentPosition(allowAutoSkip: false)
        lockOverlay.activateLockOverlay()
        setNeedsUpdateOfHomeIndicatorAutoHidden()

        syncEngineUIState()
        DiagnosticLogger.shared.log(.info, category: "ScreenLock", "Screen Lock ENGAGED (pinned orientation)")
    }

    private func disengageScreenLock() {
        guard isScreenLocked else { return }
        isScreenLocked = false

        lockOverlay.deactivateLockOverlay()

        // Re-enable all gesture recognizers on gestureSurface
        gestureSurface.gestureRecognizers?.forEach { $0.isEnabled = true }

        // Restore orientation mode prior to lock
        OrientationLockManager.shared.applyMode(orientationModeBeforeLock, viewController: self)

        lockButton.setImage(
            UIImage(systemName: "lock.open", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        setHUDVisible(true)
        updateSkipPillsForCurrentPosition(allowAutoSkip: false)
        setNeedsUpdateOfHomeIndicatorAutoHidden()

        syncEngineUIState()
        DiagnosticLogger.shared.log(.info, category: "ScreenLock", "Screen Lock DISENGAGED")
    }

    private func syncEngineUIState() {
        engine?.updateSessionUIState(
            orientationMode: OrientationLockManager.shared.mode.persistenceKey,
            isScreenLocked: isScreenLocked
        )
    }

    // MARK: - Video Loading & Episode Switching (Preserves Lock & Orientation)

    private func loadVideo(
        _ video: DriveItem,
        startAt: Double,
        initialDuration: Double = 0,
        preloadedPoster: UIImage? = nil
    ) {
        if isRecordingClip || isStartingClipRecord {
            stopClipRecording(reason: "episodeSwitch", saveResult: true)
        }
        currentVideo = video
        titleLabel.text = AppPreferences.decodeDisplayName(video.name)
        isEngineLoading = true
        isPaused = false
        pendingPauseTarget = nil
        updateCenterPlayButtonIcon()
        updateStatusBanner(nil, showRetry: false)
        showPosterForCurrentVideo(preloaded: preloadedPoster)

        let resolvedDuration = resolveInitialDuration(for: video, preferredDuration: initialDuration)
        setScrubTimePillVisible(false, animated: false)
        cancelActiveHorizontalSeek()
        scrubber.reset()
        currentPosition = startAt
        currentDuration = resolvedDuration
        if resolvedDuration > 0 {
            scrubber.update(position: startAt, duration: resolvedDuration)
        }
        updateTimeLabel(position: startAt, duration: resolvedDuration)
        resetZoom(showToast: false)

        hasAppliedFolderTrackPrefs = false
        currentChapters = []
        detectedSkipSegments = []
        autoSkippedChapterIndices.removeAll()
        activeChapterSkipSegment = nil
        hasUsedManualSkipOPForCurrentVideo = false
        setSkipButton(chapterSkipPillButton, visible: false, title: nil, animated: false)
        setSkipButton(manualSkipOPButton, visible: false, title: nil, animated: false)
        autoLoadedExternalSubIds.removeAll()
        inFlightExternalSubIds.removeAll()
        externalSubTask?.cancel()
        externalSubTask = nil
        manualSubTask?.cancel()
        manualSubTask = nil
        updateEpisodeNavButtons()

        ContinueThumbCache.shared.cacheFallbackThumbnailIfMissing(for: video, accountId: accountId)

        let ref = MediaRef(
            source: .drive(accountId: accountId, fileId: video.effectiveId),
            fileName: video.name,
            parentFolderId: playlistLoader?.folderId ?? video.parents.first,
            expectedFileSize: video.size
        )
        engine.load(ref, startAt: startAt, paused: false)
        engine.setMuted(isMuted)
        engine.setSpeed(playbackSpeed)
        engine.setFill(isFillMode)
        engine.setVolume(volumeBoostPercent)
        syncEngineUIState()
    }

    private func updateEpisodeNavButtons() {
        let hasPrev = playlistLoader?.previousVideo(before: currentVideo) != nil
        let hasNext = playlistLoader?.nextVideo(after: currentVideo) != nil
        prevButton.isEnabled = hasPrev
        prevButton.alpha = hasPrev ? 1.0 : 0.35
        nextButton.isEnabled = hasNext
        nextButton.alpha = hasNext ? 1.0 : 0.35
    }

    // MARK: - External Subtitle Auto-Detection (PRD §8)

    private func autoDetectExternalSubtitlesForCurrentVideo() {
        guard let loader = playlistLoader else { return }
        let targetVideoId = currentVideo.effectiveId
        let matches = loader.matchingExternalSubtitles(for: currentVideo)
        let toLoad = matches.filter {
            !autoLoadedExternalSubIds.contains($0.effectiveId) &&
            !inFlightExternalSubIds.contains($0.effectiveId)
        }
        guard !toLoad.isEmpty else { return }

        for sub in toLoad {
            inFlightExternalSubIds.insert(sub.effectiveId)
        }

        let accId = accountId
        externalSubTask?.cancel()
        externalSubTask = Task { [weak self] in
            for subItem in toLoad {
                guard !Task.isCancelled else { return }
                do {
                    let localURL = try await ExternalSubtitleManager.shared.downloadSubtitleIfNeeded(
                        accountId: accId,
                        item: subItem
                    )
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self = self,
                              !self.hasShutDown,
                              self.currentVideo.effectiveId == targetVideoId else { return }
                        self.inFlightExternalSubIds.remove(subItem.effectiveId)
                        guard !self.autoLoadedExternalSubIds.contains(subItem.effectiveId) else { return }
                        self.autoLoadedExternalSubIds.insert(subItem.effectiveId)
                        self.engine?.addSubtitle(fileURL: localURL)
                        self.showToast("Subtitle eksternal dimuat: \(subItem.name)")
                    }
                } catch {
                    await MainActor.run {
                        self?.inFlightExternalSubIds.remove(subItem.effectiveId)
                    }
                    DiagnosticLogger.shared.log(
                        .warning,
                        category: "Subtitles",
                        "Failed auto-loading external sub '\(subItem.name)': \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    private func loadManualExternalSubtitle(_ subItem: DriveItem) {
        let targetVideoId = currentVideo.effectiveId
        showToast("Mengunduh \(subItem.name)...")
        let accId = accountId
        manualSubTask?.cancel()
        manualSubTask = Task { [weak self] in
            do {
                let localURL = try await ExternalSubtitleManager.shared.downloadSubtitleIfNeeded(
                    accountId: accId,
                    item: subItem
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self = self,
                          !self.hasShutDown,
                          self.currentVideo.effectiveId == targetVideoId else { return }
                    self.autoLoadedExternalSubIds.insert(subItem.effectiveId)
                    self.engine?.addSubtitle(fileURL: localURL)
                    self.showToast("Subtitle aktif: \(subItem.name)")
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self = self, self.currentVideo.effectiveId == targetVideoId else { return }
                    self.showToast("Gagal unduh subtitle: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Engine Events & Lifecycle (§6 & §7)

    private func setupLifecycleObservers() {
        let nc = NotificationCenter.default
        lifecycleObservers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self = self else { return }
                // Do NOT stop clip recording on willResignActive because ReplayKit's system permission dialog
                // ("Allow screen recording?") fires willResignActive while starting. Only stop on didEnterBackground.
                self.scrubber.cancelActiveScrub()
                self.setScrubTimePillVisible(false, animated: false)
                self.cancelActiveHorizontalSeek()
                self.syncEngineUIState()
                self.engine?.handleWillResignActive()
            },
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self = self else { return }
                if self.isRecordingClip || self.isStartingClipRecord {
                    self.stopClipRecording(reason: "didEnterBackground", saveResult: false)
                }
                self.syncEngineUIState()
                self.engine?.handleDidEnterBackground()
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.engine?.handleWillEnterForeground()
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self = self else { return }
                self.currentMetalView?.syncDrawableSize(reason: "VideoPlayerVC.didBecomeActive")
                self.engine?.handleDidBecomeActive()
                // Preserve lock & clean clip-recording state after returning from ReplayKit dialog or background
                if self.isScreenLocked {
                    self.hudContainer.alpha = 0
                    self.hudContainer.isUserInteractionEnabled = false
                    self.gestureSurface.gestureRecognizers?.forEach { $0.isEnabled = false }
                    self.lockOverlay.isHidden = false
                } else if self.isRecordingClip || self.isStartingClipRecord {
                    self.hideAllOverlaysForClipRecording()
                }
            },
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] _ in
                guard let self = self, !self.hasShutDown else { return }
                self.stopObservingHardwareVolume()
                self.startObservingHardwareVolume()
            }
        ]
    }

    private func handleEngineEvent(_ event: PlayerEvent) {
        switch event {
        case .stateChanged(let state):
            isEngineLoading = (state == .loading || state == .restoring)
            if state == .ready {
                updateStatusBanner(nil, showRetry: false)
            } else if state == .restoring {
                updateStatusBanner("Menyambung ulang...", showRetry: false)
            } else if state == .failed {
                hidePosterAnimated()
                updateStatusBanner("Pemutaran gagal", showRetry: true)
            }

        case .fileLoaded(let gen):
            guard gen >= activeEngineGeneration else { return }
            activeEngineGeneration = gen
            autoDetectExternalSubtitlesForCurrentVideo()

        case .playbackRestart(let gen):
            guard gen >= activeEngineGeneration else { return }
            activeEngineGeneration = gen
            isEngineLoading = false
            hidePosterAnimated()
            scrubber.releaseSeekLock()

        case .videoReconfigCompleted:
            if isRotationTransitionActive {
                rotationReconfigCompleted = true
                finishRotationMaskIfReady(token: rotationTransitionToken, force: false)
            }

        case .timeChanged(let pos, let dur):
            currentPosition = pos
            let previousDur = currentDuration
            if dur > 0 { currentDuration = dur }
            if dur > 0 && abs(dur - previousDur) > 1.0 && !currentChapters.isEmpty {
                detectedSkipSegments = ChapterSkipDetector.detect(chapters: currentChapters, totalDuration: currentDuration)
            }
            scrubber.update(position: pos, duration: currentDuration)
            if !scrubber.isScrubbing && !isHorizontalSeeking && accumulatedSkipSeconds == 0 {
                updateTimeLabel(position: pos, duration: currentDuration)
                updateSkipPillsForCurrentPosition(allowAutoSkip: true)
            }

        case .pauseChanged(let paused):
            if let target = pendingPauseTarget {
                if paused == target {
                    pendingPauseTarget = nil
                } else if (CACurrentMediaTime() - pendingPauseSetAt) < 0.75 {
                    // Drop stale queued pauseChanged emitted before user's optimistic tap to prevent icon flicker.
                    return
                } else {
                    pendingPauseTarget = nil
                }
            }
            isPaused = paused
            updateCenterPlayButtonIcon()
            if paused {
                cancelHUDAutoHide()
            } else if !isScreenLocked {
                scheduleHUDAutoHide()
            }

        case .telemetryUpdated(let tel):
            latestTelemetry = tel
            refreshDiagnosticsHUDText()

        case .statusMessage(let msg):
            updateStatusBanner(msg, showRetry: false)

        case .error(let msg):
            hidePosterAnimated()
            updateStatusBanner(msg, showRetry: true)

        case .tracksChanged(let tracks):
            applyFolderTrackPreferencesIfNeeded(tracks: tracks)

        case .chaptersChanged(let chapters):
            currentChapters = chapters
            detectedSkipSegments = ChapterSkipDetector.detect(chapters: chapters, totalDuration: currentDuration)
            updateSkipPillsForCurrentPosition(allowAutoSkip: false)

        case .ended:
            break
        }
    }

    private func applyFolderTrackPreferencesIfNeeded(tracks: [MediaTrack]) {
        guard !hasAppliedFolderTrackPrefs, !tracks.isEmpty else { return }
        let folderId = playlistLoader?.folderId ?? currentVideo.parents.first
        guard let prefs = FolderTrackPreferencesStore.shared.preferences(accountId: accountId, folderId: folderId) else {
            return
        }
        hasAppliedFolderTrackPrefs = true

        if let audioPref = prefs.audio {
            let audioTracks = tracks.filter { $0.kind == .audio }
            if audioPref.isDisabled {
                engine?.select(nil, kind: .audio)
            } else if let match = FolderTrackPreferencesStore.bestMatch(for: audioPref, in: audioTracks),
                      !match.isSelected {
                engine?.select(match, kind: .audio)
            }
        }

        if let subPref = prefs.subtitle {
            let subTracks = tracks.filter { $0.kind == .subtitle }
            if subPref.isDisabled {
                engine?.select(nil, kind: .subtitle)
            } else if let match = FolderTrackPreferencesStore.bestMatch(for: subPref, in: subTracks),
                      !match.isSelected {
                engine?.select(match, kind: .subtitle)
            }
        }
    }

    // MARK: - 60fps Canvas Gestures (No Haptics, Tight Double-Tap, Smooth Zoom Pan)

    @objc private func handleCanvasTap(_ gesture: UITapGestureRecognizer) {
        // Opsi 2A: Stop cleanly on single tap anywhere during clip recording after 0.8s start grace window
        // (prevents lingering touch from ReplayKit permission dialog from aborting immediately).
        if isRecordingClip {
            guard CACurrentMediaTime() - clipRecordingStartedAt >= 0.8 else {
                return
            }
            singleTapWorkItem?.cancel()
            singleTapWorkItem = nil
            stopClipRecording(reason: "tap", saveResult: true)
            return
        }
        guard !isScreenLocked, !isStartingClipRecord else { return }

        let location = gesture.location(in: gestureSurface)
        let width = max(1.0, gestureSurface.bounds.width)
        let ratio = location.x / width

        // 30% left | 40% safe center | 30% right
        let zone: TapZone
        if ratio < 0.30 {
            zone = .left
        } else if ratio > 0.70 {
            zone = .right
        } else {
            zone = .center
        }

        let now = CACurrentMediaTime()
        let delta = now - lastTapTime
        let distance = hypot(location.x - lastTapLocation.x, location.y - lastTapLocation.y)

        // Double-tap center while zoomed (> 1.05x) resets zoom to 1x
        if zone == .center && zoomScale > 1.05 && lastTapSide == .center && delta <= 0.28 && distance <= 48.0 {
            singleTapWorkItem?.cancel()
            singleTapWorkItem = nil
            lastTapSide = nil
            lastTapTime = 0
            resetZoom(showToast: true, animated: true)
            return
        }

        // Strict double-tap initiation (<= 0.24s & <= 48pt), comfortable 0.60s accumulation once active
        let isContinuation = (accumulatedSkipSeconds != 0 && lastTapSide == zone && delta <= 0.60)
        let isFreshDoubleTap = (accumulatedSkipSeconds == 0 && lastTapSide == zone && delta <= 0.24 && distance <= 48.0)

        if (zone == .left || zone == .right) && (isContinuation || isFreshDoubleTap) {
            singleTapWorkItem?.cancel()
            singleTapWorkItem = nil
            lastTapTime = now
            lastTapLocation = location

            if accumulatedSkipSeconds == 0 {
                skipBasePosition = currentPosition
            }
            accumulatedSkipSeconds += (zone == .left ? -10 : 10)

            let target = clampPosition(skipBasePosition + Double(accumulatedSkipSeconds))
            scrubber.lockToTarget(target)
            updateTimeLabel(position: target, duration: currentDuration)

            if zone == .left {
                leftRippleView.show(side: .left, totalSeconds: accumulatedSkipSeconds)
            } else {
                rightRippleView.show(side: .right, totalSeconds: accumulatedSkipSeconds)
            }

            // Coalesce multi-taps into 1 smooth seek
            skipCommitWorkItem?.cancel()
            let commitWork = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let finalTarget = self.clampPosition(self.skipBasePosition + Double(self.accumulatedSkipSeconds))
                self.markSkipSegmentAsManualIfInside(position: finalTarget)
                self.engine?.seek(to: finalTarget, exact: true)
            }
            skipCommitWorkItem = commitWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: commitWork)

            skipWindowWorkItem?.cancel()
            let resetWindow = DispatchWorkItem { [weak self] in
                self?.accumulatedSkipSeconds = 0
                self?.lastTapSide = nil
            }
            skipWindowWorkItem = resetWindow
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.60, execute: resetWindow)
            return
        }

        // First tap: wait 0.24s before toggling HUD in case a second tap arrives
        lastTapSide = zone
        lastTapLocation = location
        lastTapTime = now
        singleTapWorkItem?.cancel()
        let toggleWork = DispatchWorkItem { [weak self] in
            self?.toggleHUD()
        }
        singleTapWorkItem = toggleWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: toggleWork)
    }

    @objc private func handleRightLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard !isScreenLocked else { return }
        switch gesture.state {
        case .began:
            guard !isHorizontalSeeking else { return }
            isHolding2x = true
            speedBefore2xHold = playbackSpeed
            engine?.setSpeed(2.0)
            UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                self.speed2xPill.alpha = 1.0
            }

        case .ended, .cancelled, .failed:
            guard isHolding2x else { return }
            isHolding2x = false
            engine?.setSpeed(speedBefore2xHold)
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
                self.speed2xPill.alpha = 0.0
            }

        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard !isScreenLocked else { return }
        switch gesture.state {
        case .began:
            isPinching = true
            pinchStartScale = zoomScale
            pinchStartPan = CGPoint(x: panOffsetX, y: panOffsetY)
            pinchStartLocation = gesture.location(in: gestureSurface)

        case .changed:
            let newScale = max(1.0, min(4.0, pinchStartScale * gesture.scale))
            zoomScale = newScale
            if zoomScale <= 1.01 {
                zoomScale = 1.0
                panOffsetX = 0
                panOffsetY = 0
            } else {
                let center = CGPoint(x: gestureSurface.bounds.midX, y: gestureSurface.bounds.midY)
                let currentLoc = gesture.location(in: gestureSurface)
                let dx0 = pinchStartLocation.x - center.x
                let dy0 = pinchStartLocation.y - center.y
                let dx1 = currentLoc.x - center.x
                let dy1 = currentLoc.y - center.y
                let scaleRatio = newScale / max(1.0, pinchStartScale)
                panOffsetX = dx1 - (dx0 - pinchStartPan.x) * scaleRatio
                panOffsetY = dy1 - (dy0 - pinchStartPan.y) * scaleRatio
                clampPan(for: gestureSurface.bounds.size)
            }
            applyVideoTransform(animated: false)

        case .ended, .cancelled, .failed:
            isPinching = false
            if zoomScale <= 1.02 {
                resetZoom(showToast: false, animated: true)
            } else {
                clampPan(for: gestureSurface.bounds.size)
                applyVideoTransform(animated: false)
                showToast(String(format: "Zoom %.1fx", Double(zoomScale)))
            }

        default:
            break
        }
    }

    @objc private func handleZoomPan(_ gesture: UIPanGestureRecognizer) {
        guard !isScreenLocked, !isPinching, zoomScale > 1.01 else { return }
        switch gesture.state {
        case .began:
            gesture.setTranslation(.zero, in: gestureSurface)

        case .changed:
            let delta = gesture.translation(in: gestureSurface)
            gesture.setTranslation(.zero, in: gestureSurface)
            panOffsetX += delta.x
            panOffsetY += delta.y
            clampPan(for: gestureSurface.bounds.size)
            applyVideoTransform(animated: false)

        case .ended, .cancelled:
            clampPan(for: gestureSurface.bounds.size)
            applyVideoTransform(animated: false)

        default:
            break
        }
    }

    @objc private func handleHorizontalSeekPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard !isScreenLocked,
                  !isRecordingClip,
                  !isStartingClipRecord,
                  zoomScale <= 1.01,
                  !isHolding2x,
                  !isEngineLoading,
                  !scrubber.isScrubbing,
                  activeVerticalAdjust == nil,
                  currentDuration > 0 else {
                return
            }

            singleTapWorkItem?.cancel()
            singleTapWorkItem = nil
            skipWindowWorkItem?.cancel()
            skipCommitWorkItem?.cancel()
            accumulatedSkipSeconds = 0

            isHorizontalSeeking = true
            horizontalSeekStartPosition = currentPosition
            horizontalSeekTargetPosition = currentPosition
            lastHorizontalPreviewSentAt = 0
            engine?.beginScrubbing()

            horizontalSeekDeltaLabel.text = AppPreferences.formatSignedSeekDelta(0)
            horizontalSeekTimeLabel.text = "\(AppPreferences.formatClock(currentPosition)) / \(AppPreferences.formatClock(currentDuration))"
            setHorizontalSeekOverlayVisible(true, animated: true)

        case .changed:
            guard isHorizontalSeeking, currentDuration > 0 else { return }
            let width = max(300.0, Double(gestureSurface.bounds.width))
            let fullSpanSeconds = min(currentDuration, min(max(90.0, currentDuration * 0.15), 180.0))
            let rawDelta = (Double(gesture.translation(in: gestureSurface).x) / width) * fullSpanSeconds

            let safeMax = currentDuration > 2.0 ? (currentDuration - 0.5) : currentDuration
            let target = max(0.0, min(safeMax, (horizontalSeekStartPosition + rawDelta).rounded()))
            horizontalSeekTargetPosition = target

            let actualDelta = target - horizontalSeekStartPosition
            horizontalSeekDeltaLabel.text = AppPreferences.formatSignedSeekDelta(actualDelta)
            horizontalSeekTimeLabel.text = "\(AppPreferences.formatClock(target)) / \(AppPreferences.formatClock(currentDuration))"

            let now = CACurrentMediaTime()
            let elapsedSinceLast = now - lastHorizontalPreviewSentAt
            horizontalSeekPreviewWorkItem?.cancel()
            horizontalSeekPreviewWorkItem = nil

            if elapsedSinceLast >= 0.35 {
                lastHorizontalPreviewSentAt = now
                engine?.previewScrub(to: target)
            } else {
                let remaining = 0.35 - elapsedSinceLast
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, self.isHorizontalSeeking else { return }
                    self.lastHorizontalPreviewSentAt = CACurrentMediaTime()
                    self.engine?.previewScrub(to: self.horizontalSeekTargetPosition)
                }
                horizontalSeekPreviewWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
            }

        case .ended:
            guard isHorizontalSeeking else { return }
            horizontalSeekPreviewWorkItem?.cancel()
            horizontalSeekPreviewWorkItem = nil
            isHorizontalSeeking = false
            setHorizontalSeekOverlayVisible(false, animated: true)

            if abs(horizontalSeekTargetPosition - horizontalSeekStartPosition) >= 0.5 {
                markSkipSegmentAsManualIfInside(position: horizontalSeekTargetPosition)
                scrubber.lockToTarget(horizontalSeekTargetPosition)
                updateTimeLabel(position: horizontalSeekTargetPosition, duration: currentDuration)
                engine?.endScrubbing(seekTo: horizontalSeekTargetPosition)
            } else if lastHorizontalPreviewSentAt > 0 {
                scrubber.lockToTarget(horizontalSeekStartPosition)
                engine?.endScrubbing(seekTo: horizontalSeekStartPosition)
            } else {
                engine?.cancelScrubbing()
            }

        case .cancelled, .failed:
            cancelActiveHorizontalSeek()

        default:
            break
        }
    }

    private func setHorizontalSeekOverlayVisible(_ visible: Bool, animated: Bool) {
        let apply = {
            self.horizontalSeekOverlay.alpha = visible ? 1.0 : 0.0
        }
        if animated {
            UIView.animate(
                withDuration: visible ? 0.12 : 0.18,
                delay: 0,
                options: [.beginFromCurrentState, visible ? .curveEaseOut : .curveEaseIn],
                animations: apply
            )
        } else {
            horizontalSeekOverlay.layer.removeAllAnimations()
            apply()
        }
    }

    private func cancelActiveHorizontalSeek() {
        horizontalSeekPreviewWorkItem?.cancel()
        horizontalSeekPreviewWorkItem = nil
        if isHorizontalSeeking {
            isHorizontalSeeking = false
            engine?.cancelScrubbing()
        }
        setHorizontalSeekOverlayVisible(false, animated: false)
    }

    @objc private func handleVerticalAdjustPan(_ gesture: UIPanGestureRecognizer) {
        guard !isScreenLocked, zoomScale <= 1.01, AppPreferences.shared.enableBrightnessVolumeGestures else {
            return
        }

        switch gesture.state {
        case .began:
            let startX = gesture.location(in: gestureSurface).x
            let width = max(1.0, gestureSurface.bounds.width)
            if startX < width * 0.35 {
                activeVerticalAdjust = .brightness
                if initialScreenBrightness == nil {
                    initialScreenBrightness = UIScreen.main.brightness
                }
                verticalAdjustStartValue = Float(UIScreen.main.brightness)
            } else if startX > width * 0.65 {
                activeVerticalAdjust = .volume
                verticalAdjustStartValue = currentUnifiedVolume()
            } else {
                activeVerticalAdjust = nil
            }

        case .changed:
            guard let kind = activeVerticalAdjust else { return }
            let dy = gesture.translation(in: gestureSurface).y
            let sensitivityHeight = max(220.0, gestureSurface.bounds.height * 0.65)
            let delta = Float(-dy / sensitivityHeight)

            switch kind {
            case .brightness:
                let newVal = max(0.0, min(1.0, verticalAdjustStartValue + delta))
                UIScreen.main.brightness = CGFloat(newVal)
                brightnessEdgeBar.show(value: newVal)
            case .volume:
                let newVal = max(0.0, min(2.0, verticalAdjustStartValue + delta))
                applyUnifiedVolume(newVal)
                volumeEdgeBar.show(value: newVal)
            }

        case .ended, .cancelled, .failed:
            if let kind = activeVerticalAdjust {
                activeVerticalAdjust = nil
                switch kind {
                case .brightness:
                    brightnessEdgeBar.scheduleFadeOut(after: 0.6)
                case .volume:
                    volumeEdgeBar.scheduleFadeOut(after: 0.6)
                }
            }

        default:
            break
        }
    }

    private func systemVolumeSlider() -> UISlider? {
        return hiddenVolumeView.subviews.compactMap { $0 as? UISlider }.first
    }

    private func currentSystemVolume() -> Float {
        if let slider = systemVolumeSlider() {
            return slider.value
        }
        let avVol = AVAudioSession.sharedInstance().outputVolume
        return avVol >= 0 ? avVol : mpvFallbackVolume
    }

    private func currentUnifiedVolume() -> Float {
        if volumeBoostPercent > 100.0 {
            return Float(min(2.0, volumeBoostPercent / 100.0))
        }
        return currentSystemVolume()
    }

    private func applyUnifiedVolume(_ unified: Float) {
        let clamped = max(0.0, min(2.0, unified))
        if clamped <= 1.0 {
            if volumeBoostPercent != 100.0 {
                volumeBoostPercent = 100.0
                engine?.setVolume(100.0)
            }
            applySystemVolume(clamped)
        } else {
            let sysVol = currentSystemVolume()
            if sysVol < 0.995 || (lastObservedSystemVolume ?? 0) < 0.995 {
                applySystemVolume(1.0)
            }
            let targetBoost = max(101.0, min(200.0, (Double(clamped) * 100.0).rounded()))
            if targetBoost != volumeBoostPercent {
                volumeBoostPercent = targetBoost
                engine?.setVolume(targetBoost)
            }
            if isMuted {
                unmuteFromVolumeIncrease()
            }
        }
    }

    private func applySystemVolume(_ value: Float) {
        let clamped = max(0.0, min(1.0, value))
        let previous = lastObservedSystemVolume ?? currentSystemVolume()
        lastGestureVolumeChangeAt = CACurrentMediaTime()
        lastObservedSystemVolume = clamped
        if let slider = systemVolumeSlider() {
            slider.value = clamped
            slider.sendActions(for: .touchUpInside)
        } else {
            mpvFallbackVolume = clamped
            engine?.setVolume(Double(clamped * 100.0))
        }
        // Unmute automatically only when user actively raises volume via right-edge swipe
        if isMuted && clamped > previous + 0.001 && clamped > 0.001 {
            unmuteFromVolumeIncrease()
        }
    }

    private func startObservingHardwareVolume() {
        guard outputVolumeObservation == nil else { return }
        let session = AVAudioSession.sharedInstance()
        lastObservedSystemVolume = session.outputVolume
        outputVolumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let newVolume = change.newValue else { return }
            DispatchQueue.main.async {
                self?.handleSystemOutputVolumeChanged(newVolume)
            }
        }
    }

    private func stopObservingHardwareVolume() {
        outputVolumeObservation?.invalidate()
        outputVolumeObservation = nil
    }

    private func handleSystemOutputVolumeChanged(_ newVolume: Float) {
        guard !hasShutDown else { return }
        let clamped = max(0.0, min(1.0, newVolume))

        // Ignore programmatic restore-to-1.0 bounce-back when stepping hardware Volume Down during boost
        if CACurrentMediaTime() < suppressVolumeRestoreOneUntil && clamped >= 0.99 {
            lastObservedSystemVolume = clamped
            return
        }

        // Ignore duplicate callbacks with unchanged volume (prevents false HUD on player open)
        let previous = lastObservedSystemVolume
        if let previous = previous, abs(clamped - previous) < 0.001 {
            return
        }
        lastObservedSystemVolume = clamped

        // Ignore changes originating from our own right-side swipe gesture
        if activeVerticalAdjust == .volume || (CACurrentMediaTime() - lastGestureVolumeChangeAt) < 0.25 {
            return
        }

        // If user presses hardware Volume Down while boosted (>100%), step mpv boost down toward 100% first
        if volumeBoostPercent > 100.0 && clamped < (previous ?? 1.0) - 0.001 {
            volumeBoostPercent = max(100.0, volumeBoostPercent - 10.0)
            engine?.setVolume(volumeBoostPercent)
            if let slider = systemVolumeSlider() {
                suppressVolumeRestoreOneUntil = CACurrentMediaTime() + 0.35
                lastObservedSystemVolume = 1.0
                slider.value = 1.0
                slider.sendActions(for: .touchUpInside)
            }
            volumeEdgeBar.show(value: Float(volumeBoostPercent / 100.0))
            volumeEdgeBar.scheduleFadeOut(after: 0.8)
            return
        }

        // Unmute ONLY when hardware volume increases (Volume Down while muted must stay muted)
        if isMuted && clamped > (previous ?? 0) + 0.001 && clamped > 0.001 {
            unmuteFromVolumeIncrease()
        }

        volumeEdgeBar.show(value: clamped)
        volumeEdgeBar.scheduleFadeOut(after: 0.8)
    }

    private func unmuteFromVolumeIncrease() {
        isMuted = false
        engine?.setMuted(false)
        muteButton.setImage(
            UIImage(systemName: "speaker.wave.2.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
    }

    private func restoreScreenBrightnessIfAdjusted() {
        if let saved = initialScreenBrightness {
            UIScreen.main.brightness = saved
            initialScreenBrightness = nil
        }
    }

    private func resyncEnginePreferencesAfterRecreate() {
        engine?.setMuted(isMuted)
        engine?.setSpeed(playbackSpeed)
        engine?.setFill(isFillMode)
        engine?.setVolume(volumeBoostPercent)
    }

    private func clampPan(for size: CGSize) {
        let maxPanX = max(0.0, size.width * (zoomScale - 1.0) * 0.5)
        let maxPanY = max(0.0, size.height * (zoomScale - 1.0) * 0.5)
        panOffsetX = max(-maxPanX, min(maxPanX, panOffsetX))
        panOffsetY = max(-maxPanY, min(maxPanY, panOffsetY))
    }

    private func applyVideoTransform(animated: Bool) {
        let transform: CGAffineTransform
        if zoomScale <= 1.001 && abs(panOffsetX) < 0.5 && abs(panOffsetY) < 0.5 {
            transform = .identity
        } else {
            transform = CGAffineTransform(translationX: panOffsetX, y: panOffsetY)
                .scaledBy(x: zoomScale, y: zoomScale)
        }
        if animated {
            UIView.animate(
                withDuration: 0.20,
                delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]
            ) {
                self.videoContainerView.transform = transform
            }
        } else {
            videoContainerView.layer.removeAnimation(forKey: "transform")
            videoContainerView.transform = transform
        }
    }

    private func resetZoom(showToast: Bool, animated: Bool = false) {
        zoomScale = 1.0
        panOffsetX = 0.0
        panOffsetY = 0.0
        applyVideoTransform(animated: animated)
        if showToast {
            self.showToast("Zoom 1.0x")
        }
    }

    // MARK: - HUD Visibility (60fps Pure Alpha)

    private func toggleHUD() {
        guard !isScreenLocked else { return }
        setHUDVisible(!hudVisible)
    }

    private func setHUDVisible(_ visible: Bool) {
        let effectiveVisible = (isScreenLocked || isRecordingClip || isStartingClipRecord) ? false : visible
        hudVisible = effectiveVisible
        hudContainer.isUserInteractionEnabled = effectiveVisible
        UIView.animate(
            withDuration: 0.20,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]
        ) {
            self.hudContainer.alpha = effectiveVisible ? 1.0 : 0.0
        }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        if effectiveVisible {
            scheduleHUDAutoHide()
        } else {
            cancelHUDAutoHide()
        }
    }

    private func scheduleHUDAutoHide() {
        cancelHUDAutoHide()
        guard hudVisible, !isScreenLocked, !isPaused, !scrubber.isScrubbing else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isScreenLocked, !self.isPaused, !self.scrubber.isScrubbing else { return }
            self.setHUDVisible(false)
        }
        hudAutoHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    private func cancelHUDAutoHide() {
        hudAutoHideWorkItem?.cancel()
        hudAutoHideWorkItem = nil
    }

    private func showToast(_ text: String) {
        toastHideWorkItem?.cancel()
        toastLabel.text = "   \(text)   "
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.toastLabel.alpha = 1.0
        }
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
                self?.toastLabel.alpha = 0.0
            }
        }
        toastHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func updateStatusBanner(_ message: String?, showRetry: Bool) {
        if let msg = message, !msg.isEmpty {
            statusLabel.text = "  \(msg)  "
            statusStack.isHidden = false
            retryButton.isHidden = !showRetry
        } else {
            statusStack.isHidden = !showRetry
            retryButton.isHidden = !showRetry
        }
    }

    private func updateScrubTimePill(time: Double, thumbCenterXInScrubber: CGFloat) {
        let text = "   \(AppPreferences.formatClock(time))   "
        if scrubTimePill.text != text {
            scrubTimePill.text = text
        }
        let pillHalfWidth = max(32.0, scrubTimePill.intrinsicContentSize.width * 0.5)
        let convertedX = scrubber.convert(CGPoint(x: thumbCenterXInScrubber, y: 0), to: hudContainer).x
        let safeInsets = view.safeAreaInsets
        let minX = safeInsets.left + pillHalfWidth + 10.0
        let maxX = max(minX, hudContainer.bounds.width - safeInsets.right - pillHalfWidth - 10.0)
        scrubTimePillCenterXConstraint.constant = max(minX, min(maxX, convertedX))
    }

    private func setScrubTimePillVisible(_ visible: Bool, animated: Bool = true) {
        let apply = {
            self.scrubTimePill.alpha = visible ? 1.0 : 0.0
        }
        if animated {
            UIView.animate(
                withDuration: visible ? 0.12 : 0.16,
                delay: 0,
                options: [.beginFromCurrentState, visible ? .curveEaseOut : .curveEaseIn],
                animations: apply
            )
        } else {
            scrubTimePill.layer.removeAllAnimations()
            apply()
        }
    }

    private func updateTimeLabel(position: Double, duration: Double) {
        let safeDur = max(0, duration)
        let safePos = max(0, safeDur > 0 ? min(position, safeDur) : position)
        timeLabel.text = "\(AppPreferences.formatClock(safePos)) / \(AppPreferences.formatClock(safeDur))"
    }

    private func clampPosition(_ value: Double) -> Double {
        if currentDuration > 0 {
            return max(0, min(currentDuration, value))
        }
        return max(0, value)
    }

    private func resolveInitialDuration(for video: DriveItem, preferredDuration: Double) -> Double {
        if preferredDuration.isFinite && preferredDuration > 0 {
            return preferredDuration
        }
        if let millis = video.videoMediaMetadata?.durationMillis, millis > 0 {
            return Double(millis) / 1000.0
        }
        return 0
    }

    private func showPosterForCurrentVideo(preloaded: UIImage?) {
        posterFallbackTask?.cancel()
        posterFallbackTask = nil

        let instantImage = preloaded ?? ContinueThumbCache.shared.loadThumbnail(
            accountId: accountId,
            fileId: currentVideo.effectiveId
        )
        if let image = instantImage {
            posterImageView.layer.removeAllAnimations()
            posterImageView.image = image
            posterImageView.isHidden = false
            posterImageView.alpha = 1.0
            return
        }

        posterImageView.layer.removeAllAnimations()
        posterImageView.image = nil
        posterImageView.alpha = 0
        posterImageView.isHidden = true

        guard currentVideo.thumbnailLink != nil else { return }
        let targetVideo = currentVideo
        let targetId = targetVideo.effectiveId
        let accId = accountId
        posterFallbackTask = Task(priority: .userInitiated) { [weak self] in
            let loaded = await DriveImagePipeline.shared.loadThumbnail(for: targetVideo, accountId: accId)
            guard !Task.isCancelled, let loaded = loaded else { return }
            await MainActor.run {
                guard let self = self,
                      !self.hasShutDown,
                      self.isEngineLoading,
                      self.currentVideo.effectiveId == targetId else {
                    return
                }
                self.posterImageView.layer.removeAllAnimations()
                self.posterImageView.image = loaded
                self.posterImageView.isHidden = false
                self.posterImageView.alpha = 1.0
            }
        }
    }

    private func hidePosterAnimated() {
        posterFallbackTask?.cancel()
        posterFallbackTask = nil
        guard !posterImageView.isHidden || posterImageView.image != nil else { return }
        UIView.animate(
            withDuration: 0.15,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseOut],
            animations: {
                self.posterImageView.alpha = 0
            },
            completion: { [weak self] _ in
                guard let self = self, self.posterImageView.alpha == 0 else { return }
                self.posterImageView.isHidden = true
                self.posterImageView.image = nil
            }
        )
    }

    private func cancelTimersAndTasks() {
        diagHUDTimer?.invalidate()
        diagHUDTimer = nil
        hudAutoHideWorkItem?.cancel()
        toastHideWorkItem?.cancel()
        singleTapWorkItem?.cancel()
        skipWindowWorkItem?.cancel()
        skipCommitWorkItem?.cancel()
        posterFallbackTask?.cancel()
        posterFallbackTask = nil
        rotationMaskTimeoutWorkItem?.cancel()
        rotationMaskTimeoutWorkItem = nil
        cancelActiveHorizontalSeek()
        externalSubTask?.cancel()
        manualSubTask?.cancel()
        playlistLoader?.cancel()
    }

    // MARK: - Auto-Skip OP/ED & Manual Skip Pill

    private func markSkipSegmentAsManualIfInside(position: Double) {
        if let seg = ChapterSkipDetector.activeSegment(at: position, in: detectedSkipSegments) {
            autoSkippedChapterIndices.insert(seg.chapterIndex)
        }
    }

    private func updateSkipPillsForCurrentPosition(allowAutoSkip: Bool) {
        guard !hasShutDown, !isScreenLocked, !isRecordingClip, !isStartingClipRecord else {
            activeChapterSkipSegment = nil
            setSkipButton(chapterSkipPillButton, visible: false, title: nil, animated: true)
            setSkipButton(manualSkipOPButton, visible: false, title: nil, animated: true)
            return
        }

        // 1. Embedded OP/ED chapter handling
        if let seg = ChapterSkipDetector.activeSegment(at: currentPosition, in: detectedSkipSegments) {
            setSkipButton(manualSkipOPButton, visible: false, title: nil, animated: false)

            let shouldAutoSkip = allowAutoSkip
                && AppPreferences.shared.autoSkipOpeningEnding
                && !isPaused
                && !isEngineLoading
                && !scrubber.isScrubbing
                && accumulatedSkipSeconds == 0
                && !autoSkippedChapterIndices.contains(seg.chapterIndex)

            if shouldAutoSkip {
                switch seg.kind {
                case .opening:
                    autoSkippedChapterIndices.insert(seg.chapterIndex)
                    activeChapterSkipSegment = nil
                    setSkipButton(chapterSkipPillButton, visible: false, title: nil, animated: true)
                    performChapterSkipSeek(to: seg.endTime, toast: "Melewati Opening")
                    return
                case .ending:
                    if seg.hasFollowingChapter {
                        autoSkippedChapterIndices.insert(seg.chapterIndex)
                        activeChapterSkipSegment = nil
                        setSkipButton(chapterSkipPillButton, visible: false, title: nil, animated: true)
                        performChapterSkipSeek(to: seg.endTime, toast: "Melewati Ending")
                        return
                    }
                    // Opsi 1B: ED without post-credits chapter -> show floating Next Episode pill instead of auto-advancing.
                }
            }

            activeChapterSkipSegment = seg
            let pillTitle: String
            switch seg.kind {
            case .opening:
                pillTitle = "Lewati Opening ⏭"
            case .ending:
                if !seg.hasFollowingChapter && playlistLoader?.nextVideo(after: currentVideo) != nil {
                    pillTitle = "Episode Berikutnya ⏭"
                } else {
                    pillTitle = "Lewati Ending ⏭"
                }
            }
            setSkipButton(chapterSkipPillButton, visible: true, title: pillTitle, animated: true)
            return
        }

        // Not inside any OP/ED chapter
        activeChapterSkipSegment = nil
        setSkipButton(chapterSkipPillButton, visible: false, title: nil, animated: true)

        // 2. Fallback manual Skip OP pill (only when file has no detected OP/ED chapters; lives inside hudContainer)
        let openingWindowEnd = min(600.0, currentDuration * 0.45)
        let showManual = detectedSkipSegments.isEmpty
            && AppPreferences.shared.showManualSkipOPButton
            && !hasUsedManualSkipOPForCurrentVideo
            && !isEngineLoading
            && currentDuration >= 300.0
            && currentPosition < openingWindowEnd
        if showManual {
            let secs = AppPreferences.shared.manualSkipOPSeconds
            setSkipButton(manualSkipOPButton, visible: true, title: "Skip OP (+\(secs)d) ⏭", animated: true)
        } else {
            setSkipButton(manualSkipOPButton, visible: false, title: nil, animated: true)
        }
    }

    private func performChapterSkipSeek(to targetTime: Double, toast: String) {
        let safeMax = currentDuration > 2.0 ? (currentDuration - 0.5) : currentDuration
        let clamped = safeMax > 0 ? max(0, min(safeMax, targetTime)) : max(0, targetTime)
        scrubber.lockToTarget(clamped)
        updateTimeLabel(position: clamped, duration: currentDuration)
        engine?.seek(to: clamped, exact: true)
        showToast(toast)
    }

    private func setSkipButton(_ button: UIButton, visible: Bool, title: String?, animated: Bool) {
        if let title = title, button.title(for: .normal) != title {
            UIView.performWithoutAnimation {
                button.setTitle(title, for: .normal)
                button.layoutIfNeeded()
            }
        }
        if visible {
            if !button.isHidden && button.alpha > 0.99 { return }
            button.isHidden = false
            if animated {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                    button.alpha = 1.0
                }
            } else {
                button.layer.removeAllAnimations()
                button.alpha = 1.0
            }
        } else {
            if button.isHidden { return }
            if animated {
                UIView.animate(
                    withDuration: 0.16,
                    delay: 0,
                    options: [.beginFromCurrentState, .curveEaseIn],
                    animations: { button.alpha = 0.0 },
                    completion: { _ in
                        if button.alpha == 0.0 {
                            button.isHidden = true
                        }
                    }
                )
            } else {
                button.layer.removeAllAnimations()
                button.alpha = 0.0
                button.isHidden = true
            }
        }
    }

    @objc private func handleChapterSkipPillTapped() {
        guard let seg = activeChapterSkipSegment else { return }
        autoSkippedChapterIndices.insert(seg.chapterIndex)
        activeChapterSkipSegment = nil
        setSkipButton(chapterSkipPillButton, visible: false, title: nil, animated: true)

        if seg.kind == .ending && !seg.hasFollowingChapter && playlistLoader?.nextVideo(after: currentVideo) != nil {
            handleNextEpisodeTapped()
            return
        }
        let toast = seg.kind == .opening ? "Melewati Opening" : "Melewati Ending"
        performChapterSkipSeek(to: seg.endTime, toast: toast)
    }

    @objc private func handleManualSkipOPTapped() {
        let secs = AppPreferences.shared.manualSkipOPSeconds
        hasUsedManualSkipOPForCurrentVideo = true
        setSkipButton(manualSkipOPButton, visible: false, title: nil, animated: true)
        let target = currentPosition + Double(secs)
        performChapterSkipSeek(to: target, toast: "Melewati +\(secs)d")
        scheduleHUDAutoHide()
    }

    // MARK: - 720p Short Clip Recording (ReplayKit + AVAssetWriter + Photos, Opsi 2A Clean Screen)

    @objc private func handleRecordClipTapped() {
        guard !hasShutDown else { return }
        if isRecordingClip {
            stopClipRecording(reason: "button", saveResult: true)
            return
        }
        guard !isStartingClipRecord else { return }
        guard !isEngineLoading else {
            showToast("Tunggu video siap diputar")
            return
        }

        isStartingClipRecord = true
        cancelHUDAutoHide()
        cancelActiveHorizontalSeek()

        // Pin current orientation silently (without forcing UIDevice orientation swap) so AVAssetWriter dimensions stay locked
        if !isScreenLocked {
            orientationModeBeforeRecording = OrientationLockManager.shared.mode
            OrientationLockManager.shared.pinCurrentOrientation(viewController: self, forceDeviceRotation: false)
        }

        // Opsi 2A: Hide ALL overlays cleanly BEFORE ReplayKit starts capturing frames
        hideAllOverlaysForClipRecording()

        clipRecorder.startRecording(
            onStarted: { [weak self] in
                guard let self = self else { return }
                self.isStartingClipRecord = false
                self.isRecordingClip = true
                self.clipRecordingStartedAt = CACurrentMediaTime()
                self.recordButton.tintColor = .systemRed
                self.hideAllOverlaysForClipRecording()
            },
            onAutoMaxDurationReached: { [weak self] in
                self?.stopClipRecording(reason: "maxDuration3m", saveResult: true)
            },
            onError: { [weak self] error in
                guard let self = self else { return }
                self.isStartingClipRecord = false
                self.isRecordingClip = false
                self.restoreUIAfterClipRecording(showHUD: true)
                self.showToast(error.localizedDescription)
            }
        )
    }

    private func hideAllOverlaysForClipRecording() {
        cancelHUDAutoHide()
        hudVisible = false
        hudContainer.isUserInteractionEnabled = false
        hudContainer.layer.removeAllAnimations()
        hudContainer.alpha = 0
        toastHideWorkItem?.cancel()
        toastLabel.layer.removeAllAnimations()
        toastLabel.alpha = 0
        speed2xPill.alpha = 0
        setHorizontalSeekOverlayVisible(false, animated: false)
        setScrubTimePillVisible(false, animated: false)
        setSkipButton(chapterSkipPillButton, visible: false, title: nil, animated: false)
        setSkipButton(manualSkipOPButton, visible: false, title: nil, animated: false)
        diagHUDContainer.isHidden = true
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    private func stopClipRecording(reason: String, saveResult: Bool) {
        guard isRecordingClip || isStartingClipRecord else { return }
        isRecordingClip = false
        isStartingClipRecord = false
        clipRecordingStartedAt = 0
        recordButton.tintColor = .white

        var bgTaskId: UIBackgroundTaskIdentifier = .invalid
        if reason == "didEnterBackground" {
            bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "DriveStreamClipCancel") {
                if bgTaskId != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskId)
                    bgTaskId = .invalid
                }
            }
        }

        clipRecorder.stopRecording { [weak self] result in
            defer {
                if bgTaskId != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskId)
                    bgTaskId = .invalid
                }
            }
            guard let self = self else { return }
            let shouldShowHUD = (reason == "tap" || reason == "button" || reason == "maxDuration3m") && !self.hasShutDown
            self.restoreUIAfterClipRecording(showHUD: shouldShowHUD)

            switch result {
            case .success(let output):
                guard saveResult else {
                    try? FileManager.default.removeItem(at: output.url)
                    return
                }
                let formattedDur = AppPreferences.formatClock(output.duration)
                self.clipRecorder.saveClipToPhotos(fileURL: output.url) { [weak self] saveOutcome in
                    guard let self = self else { return }
                    switch saveOutcome {
                    case .savedToPhotos:
                        if !self.hasShutDown {
                            let prefix = (reason == "maxDuration3m") ? "Batas 3 mnt • " : ""
                            self.showToast("\(prefix)Klip tersimpan ke Foto (\(formattedDur))")
                        }
                    case .needsShareFallback(let fileURL, _):
                        if !self.hasShutDown, self.presentedViewController == nil {
                            self.presentClipShareFallback(fileURL: fileURL)
                        } else {
                            try? FileManager.default.removeItem(at: fileURL)
                        }
                    }
                }
            case .failure(let error):
                if saveResult && !self.hasShutDown {
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    private func restoreUIAfterClipRecording(showHUD: Bool) {
        recordButton.tintColor = .white
        if AppPreferences.shared.showPlayerDiagnosticsHUD {
            diagHUDContainer.isHidden = false
        }
        if let savedMode = orientationModeBeforeRecording {
            orientationModeBeforeRecording = nil
            if !isScreenLocked && !hasShutDown {
                OrientationLockManager.shared.applyMode(savedMode, forceDeviceRotation: false, viewController: self)
            }
        }
        if showHUD && !isScreenLocked && !hasShutDown {
            setHUDVisible(true)
        }
        updateSkipPillsForCurrentPosition(allowAutoSkip: false)
    }

    private func presentClipShareFallback(fileURL: URL) {
        let activityVC = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        activityVC.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = recordButton
            popover.sourceRect = recordButton.bounds
        }
        present(activityVC, animated: true)
    }

    // MARK: - Button Actions

    @objc private func handleCloseTapped() {
        guard !hasShutDown else { return }
        hasShutDown = true
        if isRecordingClip || isStartingClipRecord {
            stopClipRecording(reason: "close", saveResult: false)
        }
        restoreScreenBrightnessIfAdjusted()
        resetRotationMaskImmediately()
        setScrubTimePillVisible(false, animated: false)
        cancelTimersAndTasks()
        posterImageView.image = nil
        posterImageView.isHidden = true
        engine?.shutdown()
        dismiss(animated: true)
    }

    private func updateCenterPlayButtonIcon() {
        let iconName = isPaused ? "play.fill" : "pause.fill"
        centerPlayButton.setImage(
            UIImage(systemName: iconName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .bold)),
            for: .normal
        )
    }

    @objc private func handlePlayPauseTapped() {
        let targetPaused = !isPaused
        isPaused = targetPaused
        pendingPauseTarget = targetPaused
        pendingPauseSetAt = CACurrentMediaTime()
        updateCenterPlayButtonIcon()

        engine?.setPaused(targetPaused)
        if targetPaused {
            cancelHUDAutoHide()
        } else if !isScreenLocked {
            scheduleHUDAutoHide()
        }
    }

    @objc private func handleMuteTapped() {
        isMuted.toggle()
        engine?.setMuted(isMuted)
        let icon = isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        muteButton.setImage(
            UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        showToast(isMuted ? "Suara Dimatikan" : "Suara Aktif")
        scheduleHUDAutoHide()
    }

    @objc private func handleFillToggleTapped() {
        isFillMode.toggle()
        engine?.setFill(isFillMode)
        let icon = isFillMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        fillButton.setImage(
            UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
            for: .normal
        )
        showToast(isFillMode ? "Mode Fill (Penuh)" : "Mode Fit (Asli)")
        scheduleHUDAutoHide()
    }

    @objc private func handleLockTapped() {
        engageScreenLock()
    }

    @objc private func handleRotateTapped() {
        let applied = OrientationLockManager.shared.toggleLandscapeRotation(viewController: self)
        syncEngineUIState()
        showToast(applied == .landscape ? "Kunci Landscape" : "Orientasi Bebas")
        scheduleHUDAutoHide()
    }

    @objc private func handlePrevEpisodeTapped() {
        guard let prev = playlistLoader?.previousVideo(before: currentVideo) else { return }
        let saved = ActiveSessionStore.shared.loadWatchRecord(accountId: accountId, fileId: prev.effectiveId)
        let startAt = (saved?.isWatched == true) ? 0 : (saved?.position ?? 0)
        loadVideo(prev, startAt: startAt, initialDuration: saved?.duration ?? 0)
        showToast("Episode sebelumnya")
        scheduleHUDAutoHide()
    }

    @objc private func handleNextEpisodeTapped() {
        guard let next = playlistLoader?.nextVideo(after: currentVideo) else { return }
        let saved = ActiveSessionStore.shared.loadWatchRecord(accountId: accountId, fileId: next.effectiveId)
        let startAt = (saved?.isWatched == true) ? 0 : (saved?.position ?? 0)
        loadVideo(next, startAt: startAt, initialDuration: saved?.duration ?? 0)
        showToast("Episode berikutnya")
        scheduleHUDAutoHide()
    }

    @objc private func handleSpeedTapped() {
        cancelHUDAutoHide()
        let sheet = UIAlertController(title: "Kecepatan Pemutaran", message: nil, preferredStyle: .actionSheet)
        for speed in Self.speedOptions {
            let label = speed == 1.0 ? "1.0x (Normal)" : String(format: "%.2gx", speed)
            let prefix = abs(playbackSpeed - speed) < 0.01 ? "✓ " : ""
            sheet.addAction(UIAlertAction(title: prefix + label, style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.playbackSpeed = speed
                self.speedButton.setTitle(String(format: "%.2gx", speed), for: .normal)
                self.engine?.setSpeed(speed)
                self.scheduleHUDAutoHide()
            })
        }
        sheet.addAction(UIAlertAction(title: "Batal", style: .cancel) { [weak self] _ in
            self?.scheduleHUDAutoHide()
        })
        presentSheet(sheet, sourceView: speedButton)
    }

    @objc private func handleAudioTapped() {
        cancelHUDAutoHide()
        let audioTracks = (engine?.tracks() ?? []).filter { $0.kind == .audio }
        let sheet = UIAlertController(title: "Track Audio", message: nil, preferredStyle: .actionSheet)

        let folderId = playlistLoader?.folderId ?? currentVideo.parents.first
        let noneSelected = !audioTracks.contains(where: { $0.isSelected })
        sheet.addAction(UIAlertAction(title: noneSelected ? "✓ Mati" : "Mati", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.engine?.select(nil, kind: .audio)
            FolderTrackPreferencesStore.shared.saveTrackSelection(accountId: self.accountId, folderId: folderId, kind: .audio, track: nil)
            self.scheduleHUDAutoHide()
        })

        for track in audioTracks {
            let prefix = track.isSelected ? "✓ " : ""
            sheet.addAction(UIAlertAction(title: prefix + track.displayTitle, style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.engine?.select(track, kind: .audio)
                FolderTrackPreferencesStore.shared.saveTrackSelection(accountId: self.accountId, folderId: folderId, kind: .audio, track: track)
                self.scheduleHUDAutoHide()
            })
        }
        sheet.addAction(UIAlertAction(title: "Batal", style: .cancel) { [weak self] _ in
            self?.scheduleHUDAutoHide()
        })
        presentSheet(sheet, sourceView: audioButton)
    }

    @objc private func handleSubtitleTapped() {
        cancelHUDAutoHide()
        let subTracks = (engine?.tracks() ?? []).filter { $0.kind == .subtitle }
        let folderSubs = playlistLoader?.subtitleItems ?? []
        let sheet = UIAlertController(title: "Subtitle", message: nil, preferredStyle: .actionSheet)

        let folderId = playlistLoader?.folderId ?? currentVideo.parents.first
        let noneSelected = !subTracks.contains(where: { $0.isSelected })
        sheet.addAction(UIAlertAction(title: noneSelected ? "✓ Mati" : "Mati", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.engine?.select(nil, kind: .subtitle)
            FolderTrackPreferencesStore.shared.saveTrackSelection(accountId: self.accountId, folderId: folderId, kind: .subtitle, track: nil)
            self.scheduleHUDAutoHide()
        })

        for track in subTracks {
            let prefix = track.isSelected ? "✓ " : ""
            let tag = track.isExternal ? " [Eksternal]" : ""
            sheet.addAction(UIAlertAction(title: prefix + track.displayTitle + tag, style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.engine?.select(track, kind: .subtitle)
                FolderTrackPreferencesStore.shared.saveTrackSelection(accountId: self.accountId, folderId: folderId, kind: .subtitle, track: track)
                self.scheduleHUDAutoHide()
            })
        }

        let unloadedExternal = folderSubs.filter { !autoLoadedExternalSubIds.contains($0.effectiveId) }
        for extSub in unloadedExternal.prefix(12) {
            sheet.addAction(UIAlertAction(title: "Muat Eksternal: \(extSub.name)", style: .default) { [weak self] _ in
                self?.loadManualExternalSubtitle(extSub)
                self?.scheduleHUDAutoHide()
            })
        }

        sheet.addAction(UIAlertAction(title: "Batal", style: .cancel) { [weak self] _ in
            self?.scheduleHUDAutoHide()
        })
        presentSheet(sheet, sourceView: subtitleButton)
    }

    @objc private func handleRetryTapped() {
        updateStatusBanner("Mencoba ulang...", showRetry: false)
        engine?.retryCurrentItem()
    }

    private func presentSheet(_ sheet: UIAlertController, sourceView: UIView) {
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        present(sheet, animated: true)
    }
}

private final class PassthroughContainerView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return (hit === self) ? nil : hit
    }
}

// MARK: - UIGestureRecognizerDelegate (Control Panel & Screen Lock Isolation)

extension VideoPlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if isScreenLocked {
            return false
        }

        if let touchedView = touch.view {
            if touchedView is UIControl ||
               touchedView.isDescendant(of: topBar) ||
               touchedView.isDescendant(of: bottomBar) ||
               touchedView.isDescendant(of: centerPlayButton) ||
               touchedView.isDescendant(of: statusStack) ||
               touchedView.isDescendant(of: chapterSkipPillButton) ||
               touchedView.isDescendant(of: manualSkipOPButton) {
                return false
            }
        }

        // Restrict 2x long-press strictly to right 40% and disable when zoomed so panning never conflicts
        if gestureRecognizer === longPressGesture || gestureRecognizer is UILongPressGestureRecognizer {
            guard zoomScale <= 1.05, !isHorizontalSeeking else { return false }
            let x = touch.location(in: gestureSurface).x
            return x >= gestureSurface.bounds.width * 0.60
        }

        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if isScreenLocked {
            return false
        }
        if isRecordingClip || isStartingClipRecord {
            return gestureRecognizer === canvasTapGesture
        }
        if gestureRecognizer === longPressGesture {
            return !isHorizontalSeeking && zoomScale <= 1.05
        }
        if gestureRecognizer === zoomPanGesture {
            return zoomScale > 1.01
        }
        if gestureRecognizer === verticalAdjustPanGesture {
            guard !isHorizontalSeeking, zoomScale <= 1.01, AppPreferences.shared.enableBrightnessVolumeGestures else {
                return false
            }
            let x = verticalAdjustPanGesture.location(in: gestureSurface).x
            let w = max(1.0, gestureSurface.bounds.width)
            guard x < w * 0.35 || x > w * 0.65 else {
                return false
            }
            let velocity = verticalAdjustPanGesture.velocity(in: gestureSurface)
            return abs(velocity.y) > abs(velocity.x) * 1.5
        }
        if gestureRecognizer === horizontalSeekPanGesture {
            guard !isHolding2x,
                  !isEngineLoading,
                  !scrubber.isScrubbing,
                  activeVerticalAdjust == nil,
                  zoomScale <= 1.01,
                  currentDuration > 0 else {
                return false
            }
            let w = gestureSurface.bounds.width
            let x = horizontalSeekPanGesture.location(in: gestureSurface).x
            guard w > 40.0, x > 16.0, x < w - 16.0 else {
                return false
            }
            let velocity = horizontalSeekPanGesture.velocity(in: gestureSurface)
            return abs(velocity.x) > abs(velocity.y) * 1.5
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Explicit isolation: ONLY pinch + zoom-pan may run simultaneously.
        // horizontalSeekPanGesture must never recognize simultaneously with verticalAdjustPanGesture, zoomPanGesture, pinchGesture, or longPressGesture.
        if (gestureRecognizer === pinchGesture && otherGestureRecognizer === zoomPanGesture) ||
           (gestureRecognizer === zoomPanGesture && otherGestureRecognizer === pinchGesture) {
            return true
        }
        return false
    }
}
