import AVFoundation
import Foundation
import Libmpv
import UIKit

/// Production-oriented Plan A playback engine backed by libmpv + MoltenVK (PRD §5, §6, §7).
/// Threading rules:
/// - All mpv mutations go through `commandQueue` (serial) using async mpv APIs. Zero sync mpv calls on main thread.
/// - Event loop (`mpv_wait_event`) runs on dedicated `eventQueue`.
/// - `mpv_terminate_destroy` is NEVER called on main thread.
/// - `MetalLayerView` is strongly retained until AFTER `mpv_terminate_destroy` completes.
final class MPVEngine: PlayerEngine {
    private static let instanceLock = NSLock()
    private static var _liveCount: Int = 0

    static var liveInstanceCount: Int {
        instanceLock.lock()
        defer { instanceLock.unlock() }
        return _liveCount
    }

    var onEvent: ((PlayerEvent) -> Void)?

    private let renderer: RendererOption
    private let tokenProvider: DriveTokenProvider?
    private(set) var metalLayerView: MetalLayerView
    private var currentMetalLayer: CAMetalLayer
    private var onMetalViewRecreated: ((MetalLayerView) -> Void)?

    private let commandQueue = DispatchQueue(label: "com.rafi.drivestream.mpv.command", qos: .userInitiated)
    private let eventQueue = DispatchQueue(label: "com.rafi.drivestream.mpv.event", qos: .userInitiated)
    private let stateLock = NSLock()

    private static let loadfileReplyTagBase: UInt64 = 0x4C4F_4144_0000_0000

    private struct EventStreamTracker {
        var entryIdToGeneration: [Int64: Int] = [:]
        var activeEntryId: Int64?
        var activeGeneration: Int?
    }

    // Core mpv state (mutated on commandQueue / synchronized with stateLock)
    private var mpvHandle: OpaquePointer?
    private var streamBridge: MPVStreamBridge?
    private var eventLoopGroup: DispatchGroup?
    private var stopEventLoopFlag: Bool = false
    private var isShutDown: Bool = false
    private var latestEnqueuedGeneration: Int = 0
    private var knownFileSizesByURI: [String: Int64] = [:]

    // Lifecycle & recovery state (§6)
    private var lifecycleState: EngineLifecycleState = .idle
    private var currentItem: MediaRef?
    private var userIntentIsPlaying: Bool = true
    private var generation: Int = 0
    private var hasFileLoadedForGeneration: Bool = false
    private var hasPlaybackRestartForGeneration: Bool = false
    private var isScrubbing: Bool = false

    private var savedPosition: Double = 0
    private var savedDuration: Double = 0
    private var activeVidTrackId: String = "auto"
    private var persistedOrientationMode: String = "free"
    private var persistedScreenLocked: Bool = false
    private var lastDiskFlushAt: Date = .distantPast
    private var lastTelemetryEmitAt: Date = .distantPast

    private var currentTracks: [MediaTrack] = []
    private var currentChapters: [MediaChapter] = []
    private var currentChapterIndex: Int = -1
    private var appliedVideoFilters = VideoFilterSettings()
    private var appliedSubtitleStyle: SubtitleStyleSettings?
    private var telemetry = PlayerTelemetry()

    private var recoveryWatchdogWorkItem: DispatchWorkItem?
    private var hasAttemptedRecreateOnRecovery: Bool = false
    private var isAudioInterrupted: Bool = false
    private var audioObservers: [NSObjectProtocol] = []

    // Rotation / external resize sync for MoltenVK (`context_moltenvk.m` only reads drawableSize in reconfig)
    private var lastAppliedDrawableSize: (width: Int, height: Int) = (0, 0)
    private var resizeDebounceWorkItem: DispatchWorkItem?
    private var resizeVerifyWorkItem: DispatchWorkItem?
    private var activeResizeCropNudge: Bool = false
    private var resizeRetryStage: Int = 0

    // Last-watched scene thumbnail capture (debounced on pause, immediate on willResignActive / close / episode switch)
    private var pauseThumbWorkItem: DispatchWorkItem?
    private var lastThumbCaptureAt: Date = .distantPast

    init(
        renderer: RendererOption = .gpuNext,
        metalLayerView: MetalLayerView = MetalLayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180)),
        tokenProvider: DriveTokenProvider? = nil,
        onMetalViewRecreated: ((MetalLayerView) -> Void)? = nil
    ) {
        self.renderer = renderer
        self.metalLayerView = metalLayerView
        self.currentMetalLayer = metalLayerView.metalLayer
        self.lastAppliedDrawableSize = (
            Int(metalLayerView.metalLayer.drawableSize.width.rounded()),
            Int(metalLayerView.metalLayer.drawableSize.height.rounded())
        )
        self.tokenProvider = tokenProvider
        self.onMetalViewRecreated = onMetalViewRecreated

        Self.instanceLock.lock()
        Self._liveCount += 1
        let live = Self._liveCount
        Self.instanceLock.unlock()

        DiagnosticLogger.shared.log(
            .info,
            category: "MPVEngine",
            "init renderer=\(renderer.rawValue) (live=\(live))"
        )

        setupAudioSessionObservers()
        commandQueue.async { [weak self] in
            self?.initializeMPVOnCommandQueue()
        }
    }

    deinit {
        for observer in audioObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        audioObservers.removeAll()

        Self.instanceLock.lock()
        Self._liveCount = max(0, Self._liveCount - 1)
        let remaining = Self._liveCount
        Self.instanceLock.unlock()

        DiagnosticLogger.shared.log(.info, category: "MPVEngine", "deinit (live=\(remaining))")
    }

    // MARK: - PlayerEngine Protocol

    func load(_ item: MediaRef, startAt: Double, paused: Bool) {
        let targetGen = nextEnqueuedGeneration()
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            guard targetGen == self.currentLatestGeneration() else { return }
            self.loadOnCommandQueue(
                item,
                startAt: max(0, startAt),
                paused: paused,
                resetRecoveryCounter: true,
                preassignedGeneration: targetGen
            )
        }
    }

    func setPaused(_ paused: Bool) {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            self.isScrubbing = false
            self.userIntentIsPlaying = !paused
            self.telemetry.isPaused = paused
            if !paused {
                self.isAudioInterrupted = false
                self.cancelPendingResizeWorkItemsOnCommandQueue()
            }
            self.emitEvent(.pauseChanged(paused))
            if let handle = self.mpvHandle {
                self.setPropertyFlagAsync(handle, "pause", paused)
                if !paused && self.activeResizeCropNudge {
                    // Send `pause = false` FIRST so clearing `video-crop` applies on the very next frame (no MPSEEK_VERY_EXACT).
                    self.activeResizeCropNudge = false
                    self.setPropertyStringAsync(handle, "video-crop", "")
                }
            }
            if paused {
                self.persistProgressIfAllowed(sync: false)
                self.scheduleDebouncedPauseThumbnailCaptureOnCommandQueue()
            } else {
                self.pauseThumbWorkItem?.cancel()
                self.pauseThumbWorkItem = nil
            }
        }
    }

    func seek(to seconds: Double, exact: Bool) {
        let clamped = max(0, seconds)
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            let mode = exact ? "absolute+exact" : "absolute+keyframes"
            self.runCommandAsync(handle, ["seek", String(format: "%.3f", clamped), mode])
            if self.hasFileLoadedForGeneration && self.hasPlaybackRestartForGeneration {
                self.savedPosition = clamped
            }
        }
    }

    func setSpeed(_ speed: Double) {
        let clamped = max(0.25, min(4.0, speed))
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            self.setPropertyDoubleAsync(handle, "speed", clamped)
        }
    }

    func setMuted(_ muted: Bool) {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            self.setPropertyFlagAsync(handle, "mute", muted)
        }
    }

    func setVolume(_ percent: Double) {
        let clamped = max(0.0, min(200.0, percent))
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            self.setPropertyDoubleAsync(handle, "volume", clamped)
        }
    }

    func setVideoFilters(_ filters: VideoFilterSettings) {
        let clamped = VideoFilterSettings(
            brightness: max(-100, min(100, filters.brightness)),
            contrast: max(-100, min(100, filters.contrast)),
            hue: max(-100, min(100, filters.hue)),
            saturation: max(-100, min(100, filters.saturation)),
            gamma: max(-100, min(100, filters.gamma))
        )
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            if clamped.brightness != self.appliedVideoFilters.brightness {
                self.setPropertyInt64Async(handle, "brightness", Int64(clamped.brightness))
            }
            if clamped.contrast != self.appliedVideoFilters.contrast {
                self.setPropertyInt64Async(handle, "contrast", Int64(clamped.contrast))
            }
            if clamped.hue != self.appliedVideoFilters.hue {
                self.setPropertyInt64Async(handle, "hue", Int64(clamped.hue))
            }
            if clamped.saturation != self.appliedVideoFilters.saturation {
                self.setPropertyInt64Async(handle, "saturation", Int64(clamped.saturation))
            }
            if clamped.gamma != self.appliedVideoFilters.gamma {
                self.setPropertyInt64Async(handle, "gamma", Int64(clamped.gamma))
            }
            self.appliedVideoFilters = clamped
        }
    }

    func resetVideoFilters() {
        setVideoFilters(VideoFilterSettings())
    }

    func setSubtitleStyle(_ style: SubtitleStyleSettings) {
        let trimmedColor = style.colorHex.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = SubtitleStyleSettings(
            fontName: style.fontName.trimmingCharacters(in: .whitespacesAndNewlines),
            colorHex: trimmedColor.isEmpty ? "#FFFFFFFF" : trimmedColor,
            scale: max(0.6, min(1.8, style.scale.isFinite ? style.scale : 1.0)),
            isBold: style.isBold,
            hasBackgroundBox: style.hasBackgroundBox,
            overrideASSStyles: style.overrideASSStyles,
            edgeStyle: style.edgeStyle,
            bottomOffset: max(0, min(20, style.bottomOffset))
        )
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            let prev = self.appliedSubtitleStyle
            if prev == nil && !normalized.isCustom {
                self.appliedSubtitleStyle = normalized
                return
            }
            if prev == nil || normalized.fontName != prev?.fontName {
                self.setPropertyStringAsync(handle, "sub-font", normalized.fontName.isEmpty ? "sans-serif" : normalized.fontName)
            }
            if prev == nil || normalized.colorHex != prev?.colorHex {
                self.setPropertyStringAsync(handle, "sub-color", normalized.colorHex)
            }
            if prev == nil || abs(normalized.scale - (prev?.scale ?? 0)) > 0.001 {
                self.setPropertyDoubleAsync(handle, "sub-scale", normalized.scale)
            }
            if prev == nil || normalized.isBold != prev?.isBold {
                self.setPropertyFlagAsync(handle, "sub-bold", normalized.isBold)
            }
            if prev == nil || normalized.hasBackgroundBox != prev?.hasBackgroundBox || normalized.edgeStyle != prev?.edgeStyle {
                if normalized.hasBackgroundBox {
                    self.setPropertyStringAsync(handle, "sub-border-style", "background-box")
                    self.setPropertyStringAsync(handle, "sub-back-color", "#80000000")
                    self.setPropertyDoubleAsync(handle, "sub-shadow-offset", 0.0)
                    self.setPropertyStringAsync(handle, "sub-border-color", "#FF000000")
                    switch normalized.edgeStyle {
                    case .outline:
                        self.setPropertyDoubleAsync(handle, "sub-border-size", 2.5)
                    case .outlineAndShadow:
                        self.setPropertyDoubleAsync(handle, "sub-border-size", 2.2)
                    case .dropShadow, .none:
                        self.setPropertyDoubleAsync(handle, "sub-border-size", 0.0)
                    }
                } else {
                    self.setPropertyStringAsync(handle, "sub-border-style", "outline-and-shadow")
                    switch normalized.edgeStyle {
                    case .outline:
                        self.setPropertyDoubleAsync(handle, "sub-border-size", 2.5)
                        self.setPropertyStringAsync(handle, "sub-border-color", "#FF000000")
                        self.setPropertyDoubleAsync(handle, "sub-shadow-offset", 0.0)
                        self.setPropertyStringAsync(handle, "sub-back-color", "#00000000")
                    case .dropShadow:
                        self.setPropertyDoubleAsync(handle, "sub-border-size", 0.5)
                        self.setPropertyStringAsync(handle, "sub-border-color", "#80000000")
                        self.setPropertyDoubleAsync(handle, "sub-shadow-offset", 2.2)
                        self.setPropertyStringAsync(handle, "sub-back-color", "#CC000000")
                    case .outlineAndShadow:
                        self.setPropertyDoubleAsync(handle, "sub-border-size", 2.2)
                        self.setPropertyStringAsync(handle, "sub-border-color", "#FF000000")
                        self.setPropertyDoubleAsync(handle, "sub-shadow-offset", 1.8)
                        self.setPropertyStringAsync(handle, "sub-back-color", "#B3000000")
                    case .none:
                        self.setPropertyDoubleAsync(handle, "sub-border-size", 0.0)
                        self.setPropertyStringAsync(handle, "sub-border-color", "#00000000")
                        self.setPropertyDoubleAsync(handle, "sub-shadow-offset", 0.0)
                        self.setPropertyStringAsync(handle, "sub-back-color", "#00000000")
                    }
                }
            }
            if prev == nil || normalized.bottomOffset != prev?.bottomOffset {
                self.setPropertyInt64Async(handle, "sub-pos", Int64(100 - normalized.bottomOffset))
            }
            if prev == nil || normalized.overrideASSStyles != prev?.overrideASSStyles {
                self.setPropertyStringAsync(handle, "sub-ass-override", normalized.overrideASSStyles ? "force" : "no")
            }
            self.appliedSubtitleStyle = normalized
        }
    }

    func tracks() -> [MediaTrack] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentTracks
    }

    func chapters() -> [MediaChapter] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentChapters
    }

    func select(_ track: MediaTrack?, kind: TrackKind) {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            let propName: String
            switch kind {
            case .video:
                propName = "vid"
            case .audio:
                propName = "aid"
            case .subtitle:
                propName = "sid"
            }

            let value = track.map { String($0.id) } ?? "no"
            if kind == .video, value != "no" {
                self.activeVidTrackId = value
            }
            self.setPropertyStringAsync(handle, propName, value)
            DiagnosticLogger.shared.log(.info, category: "MPVEngine", "Selected \(propName)=\(value)")

            // Refresh track list shortly after property update
            self.commandQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.refreshTrackListOnCommandQueue()
            }
        }
    }

    func addSubtitle(fileURL: URL) {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            self.runCommandAsync(handle, ["sub-add", fileURL.path, "select"])
        }
    }

    func setVideoEnabled(_ enabled: Bool) {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            if enabled {
                let targetVid = self.activeVidTrackId.isEmpty ? "auto" : self.activeVidTrackId
                self.setPropertyStringAsync(handle, "vid", targetVid)
            } else {
                if let currentVid = Self.getPropertyString(handle, "vid"),
                   !currentVid.isEmpty,
                   currentVid != "no" {
                    self.activeVidTrackId = currentVid
                }
                self.setPropertyStringAsync(handle, "vid", "no")
            }
        }
    }

    func setMemoryTrimmed(_ trimmed: Bool) {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            if trimmed {
                self.setPropertyStringAsync(handle, "demuxer-max-bytes", "8MiB")
                self.setPropertyStringAsync(handle, "demuxer-max-back-bytes", "4MiB")
                self.streamBridge?.clearTransientCaches()
            } else {
                self.setPropertyStringAsync(handle, "demuxer-max-bytes", "64MiB")
                self.setPropertyStringAsync(handle, "demuxer-max-back-bytes", "32MiB")
            }
        }
    }

    func setZoom(scale: Double, panX: Double, panY: Double) {
        let zoomLog2 = log2(max(0.25, min(8.0, scale)))
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            self.setPropertyDoubleAsync(handle, "video-zoom", zoomLog2)
            self.setPropertyDoubleAsync(handle, "video-pan-x", panX)
            self.setPropertyDoubleAsync(handle, "video-pan-y", panY)
        }
    }

    func setFill(_ fill: Bool) {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            self.setPropertyDoubleAsync(handle, "panscan", fill ? 1.0 : 0.0)
        }
    }

    func beginScrubbing() {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            guard !self.isScrubbing else { return }
            self.isScrubbing = true
            // Temporarily pause mpv while dragging so 0 audio stutter leaks, without altering userIntentIsPlaying.
            if let handle = self.mpvHandle {
                self.setPropertyFlagAsync(handle, "pause", true)
            }
        }
    }

    func previewScrub(to seconds: Double) {
        let requested = max(0, seconds)
        commandQueue.async { [weak self] in
            guard let self = self,
                  !self.isShutDown,
                  self.isScrubbing,
                  let handle = self.mpvHandle,
                  self.hasFileLoadedForGeneration,
                  self.lifecycleState != .background else {
                return
            }
            let clamped: Double
            if self.savedDuration.isFinite && self.savedDuration > 2.0 {
                clamped = min(requested, self.savedDuration - 0.5)
            } else {
                clamped = requested
            }
            // Keep mpv paused (0 audio stutter) and do NOT mutate savedPosition or persist progress during drag.
            self.runCommandAsync(handle, ["seek", String(format: "%.3f", clamped), "absolute+keyframes"])
        }
    }

    func endScrubbing(seekTo seconds: Double) {
        let requested = max(0, seconds)
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            let wasScrubbing = self.isScrubbing
            self.isScrubbing = false
            guard let handle = self.mpvHandle else { return }

            // Avoid seeking past the last frame PTS under `keep-open=yes` when dragged to 100% EOF.
            let clamped: Double
            if self.savedDuration.isFinite && self.savedDuration > 2.0 {
                clamped = min(requested, self.savedDuration - 0.5)
            } else {
                clamped = requested
            }

            self.runCommandAsync(handle, ["seek", String(format: "%.3f", clamped), "absolute+keyframes"])
            if self.hasFileLoadedForGeneration && self.hasPlaybackRestartForGeneration {
                self.savedPosition = clamped
            }
            if wasScrubbing && self.lifecycleState != .background {
                let targetPaused = !self.userIntentIsPlaying || self.isAudioInterrupted
                self.setPropertyFlagAsync(handle, "pause", targetPaused)
                if !targetPaused && self.activeResizeCropNudge {
                    self.activeResizeCropNudge = false
                    self.setPropertyStringAsync(handle, "video-crop", "")
                }
            }
        }
    }

    func cancelScrubbing() {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            guard self.isScrubbing else { return }
            self.isScrubbing = false
            if let handle = self.mpvHandle, self.lifecycleState != .background {
                if self.hasFileLoadedForGeneration && self.hasPlaybackRestartForGeneration {
                    self.runCommandAsync(handle, ["seek", String(format: "%.3f", max(0, self.savedPosition)), "absolute+exact"])
                }
                let targetPaused = !self.userIntentIsPlaying || self.isAudioInterrupted
                self.setPropertyFlagAsync(handle, "pause", targetPaused)
                if !targetPaused && self.activeResizeCropNudge {
                    self.activeResizeCropNudge = false
                    self.setPropertyStringAsync(handle, "video-crop", "")
                }
            }
        }
    }

    func updateSessionUIState(orientationMode: String, isScreenLocked: Bool) {
        commandQueue.async { [weak self] in
            self?.persistedOrientationMode = orientationMode
            self?.persistedScreenLocked = isScreenLocked
        }
    }

    /// Notifies mpv/MoltenVK that `CAMetalLayer.drawableSize` changed (e.g. Portrait <-> Landscape rotation).
    /// Because MPVKit's `context_moltenvk.m` only re-reads `layer.drawableSize` inside `moltenvk_reconfig`,
    /// toggling `video-crop` (`""` <-> `"0x0+1+0"`, UPDATE_IMGPAR) triggers a fast, hwdec-preserving `vo_reconfig2`
    /// both when playing and paused, backed by `osd-width`/`osd-height` verification.
    func notifyDrawableSizeChanged(_ size: CGSize, immediate: Bool = false) {
        let w = Int(size.width.rounded())
        let h = Int(size.height.rounded())
        guard w > 1, h > 1 else { return }

        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            let previous = self.lastAppliedDrawableSize
            self.lastAppliedDrawableSize = (w, h)

            guard previous.width > 0, previous.height > 0 else { return }
            guard let handle = self.mpvHandle,
                  self.hasFileLoadedForGeneration,
                  self.lifecycleState != .background else {
                return
            }

            let sizeChanged = (previous.width != w || previous.height != h)
            if !sizeChanged {
                if self.isOSDMatching(handle, targetWidth: w, targetHeight: h) {
                    self.cancelPendingResizeWorkItemsOnCommandQueue()
                    if !self.telemetry.isPaused && self.activeResizeCropNudge {
                        self.activeResizeCropNudge = false
                        self.setPropertyStringAsync(handle, "video-crop", "")
                    }
                    self.emitEvent(.videoReconfigCompleted, forGeneration: self.generation)
                    return
                }
                if self.resizeVerifyWorkItem != nil || self.resizeDebounceWorkItem != nil {
                    return
                }
            }

            self.cancelPendingResizeWorkItemsOnCommandQueue()

            if immediate {
                self.triggerMoltenVKReconfigOnCommandQueue(targetWidth: w, targetHeight: h)
            } else {
                let work = DispatchWorkItem { [weak self] in
                    self?.triggerMoltenVKReconfigOnCommandQueue(targetWidth: w, targetHeight: h)
                }
                self.resizeDebounceWorkItem = work
                self.commandQueue.asyncAfter(deadline: .now() + 0.12, execute: work)
            }
        }
    }

    private func cancelPendingResizeWorkItemsOnCommandQueue() {
        resizeDebounceWorkItem?.cancel()
        resizeDebounceWorkItem = nil
        resizeVerifyWorkItem?.cancel()
        resizeVerifyWorkItem = nil
        resizeRetryStage = 0
    }

    private func currentOSDDimensions(_ handle: OpaquePointer) -> (width: Int, height: Int)? {
        guard let wStr = Self.getPropertyString(handle, "osd-width"),
              let hStr = Self.getPropertyString(handle, "osd-height"),
              let w = Int(wStr),
              let h = Int(hStr),
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    private func isOSDMatching(_ handle: OpaquePointer, targetWidth: Int, targetHeight: Int) -> Bool {
        guard let osd = currentOSDDimensions(handle) else { return false }
        return abs(osd.width - targetWidth) <= 2 && abs(osd.height - targetHeight) <= 2
    }

    private func triggerMoltenVKReconfigOnCommandQueue(targetWidth: Int, targetHeight: Int) {
        guard !isShutDown,
              let handle = mpvHandle,
              hasFileLoadedForGeneration,
              lifecycleState != .background else {
            return
        }

        if isOSDMatching(handle, targetWidth: targetWidth, targetHeight: targetHeight) {
            if !telemetry.isPaused && activeResizeCropNudge {
                activeResizeCropNudge = false
                setPropertyStringAsync(handle, "video-crop", "")
            }
            emitEvent(.videoReconfigCompleted, forGeneration: generation)
            return
        }

        // Alternating toggle ("" <-> "0x0+1+0") guarantees `geometry_equal` is always false
        // so mpv always fires UPDATE_IMGPAR -> vo_reconfig2 -> moltenvk_reconfig.
        activeResizeCropNudge.toggle()
        let cropValue = activeResizeCropNudge ? "0x0+1+0" : ""
        DiagnosticLogger.shared.log(
            .info,
            category: "MPVEngine",
            "Triggering MoltenVK VO reconfig for drawableSize=\(targetWidth)x\(targetHeight) (paused=\(telemetry.isPaused), crop='\(cropValue)')"
        )
        setPropertyStringAsync(handle, "video-crop", cropValue)
        scheduleResizeVerifyOnCommandQueue(delay: 0.75)
    }

    private func scheduleResizeVerifyOnCommandQueue(delay: TimeInterval) {
        resizeVerifyWorkItem?.cancel()
        let currentGen = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  !self.isShutDown,
                  let handle = self.mpvHandle,
                  self.generation == currentGen,
                  self.hasFileLoadedForGeneration,
                  self.hasPlaybackRestartForGeneration,
                  self.lifecycleState == .ready else {
                return
            }
            let expectedW = self.lastAppliedDrawableSize.width
            let expectedH = self.lastAppliedDrawableSize.height
            guard expectedW > 1, expectedH > 1 else { return }

            if self.isOSDMatching(handle, targetWidth: expectedW, targetHeight: expectedH) {
                self.resizeRetryStage = 0
                self.emitEvent(.videoReconfigCompleted, forGeneration: currentGen)
                return
            }

            if self.resizeRetryStage == 0 {
                // Stage 1 retry: toggle video-crop once more (handles VO-thread update_opts race or late animation settle).
                self.resizeRetryStage = 1
                self.activeResizeCropNudge.toggle()
                let cropValue = self.activeResizeCropNudge ? "0x0+1+0" : ""
                DiagnosticLogger.shared.log(
                    .warning,
                    category: "MPVEngine",
                    "MoltenVK resize verify retry #1 for \(expectedW)x\(expectedH) (crop='\(cropValue)')"
                )
                self.setPropertyStringAsync(handle, "video-crop", cropValue)
                self.scheduleResizeVerifyOnCommandQueue(delay: 0.85)
            } else if self.resizeRetryStage == 1 {
                // Stage 2 last-resort fallback (e.g. paused at EOF keep-open=yes where refresh-seek has no frame):
                // cycle vid=no -> activeVidTrackId + exact seek at savedPosition while keeping pause state (0 audio leak).
                self.resizeRetryStage = 2
                let targetVid = self.activeVidTrackId.isEmpty ? "auto" : self.activeVidTrackId
                let shouldStayPaused = self.telemetry.isPaused || !self.userIntentIsPlaying
                DiagnosticLogger.shared.log(
                    .warning,
                    category: "MPVEngine",
                    String(format: "MoltenVK resize verify fallback (vid cycle) for %dx%d at %.2fs", expectedW, expectedH, self.savedPosition)
                )
                if self.activeResizeCropNudge {
                    self.activeResizeCropNudge = false
                    self.setPropertyStringAsync(handle, "video-crop", "")
                }
                self.setPropertyFlagAsync(handle, "pause", shouldStayPaused)
                self.setPropertyStringAsync(handle, "vid", "no")
                self.setPropertyStringAsync(handle, "vid", targetVid)
                if self.savedPosition > 0.05 {
                    self.runCommandAsync(handle, ["seek", String(format: "%.3f", self.savedPosition), "absolute+exact"])
                }
            }
        }
        resizeVerifyWorkItem = work
        commandQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func retryCurrentItem() {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let item = self.currentItem else { return }
            let pos = self.savedPosition
            let shouldPause = !self.userIntentIsPlaying
            DiagnosticLogger.shared.log(.info, category: "MPVEngine", String(format: "Manual retry at %.2fs", pos))
            self.emitStatus("Mencoba memutar ulang...")
            self.loadOnCommandQueue(item, startAt: pos, paused: shouldPause, resetRecoveryCounter: true)
        }
    }

    func shutdown() {
        // Normal close by user: clear ActivePlayerSession so cold-start jetsam banner is not shown.
        ActiveSessionStore.shared.clearActiveSession(sync: false)
        shutdownInternal(preserveActiveSession: false)
    }

    // MARK: - App Lifecycle Hooks (PRD §6)

    func handleWillResignActive() {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
            guard self.lifecycleState == .ready || self.lifecycleState == .loading else { return }
            self.pauseThumbWorkItem?.cancel()
            self.pauseThumbWorkItem = nil
            self.cancelPendingResizeWorkItemsOnCommandQueue()
            self.isScrubbing = false
            // Preserve userIntentIsPlaying BEFORE pausing for resignActive
            self.persistProgressIfAllowed(sync: false)
            self.setPropertyFlagAsync(handle, "pause", true)
            DiagnosticLogger.shared.log(
                .info,
                category: "MPVEngine",
                String(format: "willResignActive -> paused (userIntentPlay=%@, pos=%.2fs)", self.userIntentIsPlaying.description, self.savedPosition)
            )
        }
    }

    func handleDidEnterBackground() {
        // Begin background task on main thread without ever blocking main thread with a semaphore.
        var bgTaskId: UIBackgroundTaskIdentifier = .invalid
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "DriveStreamBackgroundTrim") {
            DiagnosticLogger.shared.log(.warning, category: "MPVEngine", "Background task expired before completion")
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }

        commandQueue.async { [weak self] in
            defer {
                DispatchQueue.main.async {
                    if bgTaskId != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskId)
                        bgTaskId = .invalid
                    }
                }
            }

            guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }

            self.pauseThumbWorkItem?.cancel()
            self.pauseThumbWorkItem = nil
            self.cancelPendingResizeWorkItemsOnCommandQueue()
            self.isScrubbing = false
            self.cancelRecoveryWatchdogOnCommandQueue()
            self.persistProgressIfAllowed(sync: true)
            self.setLifecycleStateOnCommandQueue(.background)

            // Save active video track ID before disabling video output
            if let currentVid = Self.getPropertyString(handle, "vid"),
               !currentVid.isEmpty,
               currentVid != "no" {
                self.activeVidTrackId = currentVid
            }

            self.setPropertyFlagAsync(handle, "pause", true)
            self.setPropertyStringAsync(handle, "vid", "no")
            self.setPropertyStringAsync(handle, "demuxer-max-bytes", "8MiB")
            self.setPropertyStringAsync(handle, "demuxer-max-back-bytes", "4MiB")
            self.streamBridge?.setBackgrounded(true)
            self.streamBridge?.clearTransientCaches()

            DiagnosticLogger.shared.log(
                .info,
                category: "MPVEngine",
                String(format: "didEnterBackground -> trimmed cache (8/4 MiB), vid=no (saved vid=%@, pos=%.2fs)", self.activeVidTrackId, self.savedPosition)
            )
            DiagnosticLogger.shared.flushSync()
        }
    }

    func handleWillEnterForeground() {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            self.restoreFromBackgroundIfNeededOnCommandQueue()
        }
    }

    func handleDidBecomeActive() {
        commandQueue.async { [weak self] in
            guard let self = self, !self.isShutDown else { return }
            self.isAudioInterrupted = false
            if self.lifecycleState == .background {
                self.restoreFromBackgroundIfNeededOnCommandQueue()
            } else {
                self.streamBridge?.setBackgrounded(false)
                if (self.lifecycleState == .ready || self.lifecycleState == .restoring || self.lifecycleState == .loading),
                   let handle = self.mpvHandle {
                    // Ensure audio session & userIntent play/pause stay synced after returning from app switcher / Control Center
                    self.configureAudioSession()
                    self.setPropertyFlagAsync(handle, "pause", !self.userIntentIsPlaying)
                    if self.userIntentIsPlaying && self.activeResizeCropNudge {
                        self.activeResizeCropNudge = false
                        self.setPropertyStringAsync(handle, "video-crop", "")
                    }
                }
            }
        }
    }

    // MARK: - Private Setup & Audio Session (§5 & §7)

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            DiagnosticLogger.shared.log(.error, category: "Audio", "AVAudioSession setup failed: \(error.localizedDescription)")
        }

        let actualCategory = session.category.rawValue
        let actualMode = session.mode.rawValue
        telemetry.audioSessionCategory = actualCategory
        telemetry.audioSessionMode = actualMode
        DiagnosticLogger.shared.log(.info, category: "Audio", "AVAudioSession active | category=\(actualCategory) mode=\(actualMode)")
    }

    private func setupAudioSessionObservers() {
        let nc = NotificationCenter.default

        let interruptionObs = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self = self,
                  let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                return
            }

            self.commandQueue.async { [weak self] in
                guard let self = self, !self.isShutDown, let handle = self.mpvHandle else { return }
                switch type {
                case .began:
                    self.isAudioInterrupted = true
                    DiagnosticLogger.shared.log(.info, category: "Audio", "Audio interruption began -> pausing")
                    self.setPropertyFlagAsync(handle, "pause", true)
                case .ended:
                    self.isAudioInterrupted = false
                    let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    let shouldResume = options.contains(.shouldResume)
                    DiagnosticLogger.shared.log(
                        .info,
                        category: "Audio",
                        "Audio interruption ended | shouldResume=\(shouldResume) userIntentPlay=\(self.userIntentIsPlaying)"
                    )
                    if shouldResume && self.userIntentIsPlaying && (self.lifecycleState == .ready || self.lifecycleState == .restoring) {
                        self.configureAudioSession()
                        self.setPropertyFlagAsync(handle, "pause", false)
                        if self.activeResizeCropNudge {
                            self.activeResizeCropNudge = false
                            self.setPropertyStringAsync(handle, "video-crop", "")
                        }
                    }
                @unknown default:
                    break
                }
            }
        }

        let routeObs = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self = self,
                  let info = notification.userInfo,
                  let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
                  reason == .oldDeviceUnavailable else {
                return
            }

            DiagnosticLogger.shared.log(.info, category: "Audio", "Audio route oldDeviceUnavailable -> auto-pausing")
            self.setPaused(true)
        }

        let resetObs = nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            DiagnosticLogger.shared.log(.warning, category: "Audio", "mediaServicesWereReset -> recreating engine at saved position")
            self.commandQueue.async { [weak self] in
                self?.recreateEngineAtSavedPositionOnCommandQueue()
            }
        }

        audioObservers = [interruptionObs, routeObs, resetObs]
    }

    private func initializeMPVOnCommandQueue() {
        precondition(!Thread.isMainThread, "MPVEngine must never initialize on main thread")
        guard !isShutDown else { return }

        configureAudioSession()

        guard let handle = mpv_create() else {
            setLifecycleStateOnCommandQueue(.failed)
            emitEvent(.error("mpv_create() gagal menginisialisasi engine."))
            return
        }

        _ = mpv_request_log_messages(handle, "warn")

        // Retain `metalLayerView` and pass CAMetalLayer pointer via `wid` (PRD §5)
        let layerPtr = Unmanaged.passUnretained(currentMetalLayer).toOpaque()
        var widValue = Int64(Int(bitPattern: layerPtr))
        checkOptionStatus("wid", mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &widValue))

        // Mandatory PRD §5 options before mpv_initialize
        let options: [(String, String)] = [
            ("vo", renderer.rawValue),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("hwdec", "videotoolbox,videotoolbox-copy"),
            ("profile", "fast"),
            ("config", "no"),
            ("ytdl", "no"),
            ("load-scripts", "no"),
            ("cache", "yes"),
            ("demuxer-max-bytes", "64MiB"),
            ("demuxer-max-back-bytes", "32MiB"),
            ("keep-open", "yes"),
            ("embeddedfonts", "yes"),
            ("sub-auto", "no"),
            ("slang", "id,ind,en,eng"),
            ("alang", "jpn,ja"),
            ("volume-max", "200"),
            ("volume", "100"),
            ("mute", "no") // PRD §7: unmuted by default
        ]
        for (key, value) in options {
            checkOptionStatus("\(key)=\(value)", mpv_set_option_string(handle, key, value))
        }

        // Register custom `drive://` stream callback bridge
        let bridge = MPVStreamBridge { [weak self] uri in
            return self?.makeDriveStreamSource(for: uri)
        }
        bridge.register(on: handle)
        self.streamBridge = bridge

        let initStatus = mpv_initialize(handle)
        if initStatus < 0 {
            let errStr = Self.errorString(initStatus)
            DiagnosticLogger.shared.log(.error, category: "MPVEngine", "mpv_initialize failed: \(errStr)")
            mpv_terminate_destroy(handle)
            self.streamBridge = nil
            setLifecycleStateOnCommandQueue(.failed)
            emitEvent(.error("mpv_initialize gagal: \(errStr)"))
            return
        }

        self.mpvHandle = handle
        self.appliedVideoFilters = VideoFilterSettings()
        self.appliedSubtitleStyle = nil
        telemetry.vo = renderer.rawValue

        // Observe playback & telemetry properties
        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 5, "hwdec-current", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 6, "current-vo", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 7, "frame-drop-count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 8, "decoder-frame-drop-count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 9, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 10, "vid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 11, "track-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 12, "chapter-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 13, "chapter", MPV_FORMAT_INT64)

        startEventLoopOnCommandQueue(handle: handle)
        DiagnosticLogger.shared.log(.info, category: "MPVEngine", "mpv_initialize succeeded (vo=\(renderer.rawValue))")
    }

    private func startEventLoopOnCommandQueue(handle: OpaquePointer) {
        let group = DispatchGroup()
        stateLock.lock()
        stopEventLoopFlag = false
        eventLoopGroup = group
        stateLock.unlock()

        group.enter()
        eventQueue.async { [weak self] in
            defer { group.leave() }
            var tracker = EventStreamTracker()
            while true {
                guard let self = self else { break }
                self.stateLock.lock()
                let shouldStop = self.stopEventLoopFlag
                self.stateLock.unlock()
                if shouldStop { break }

                guard let eventPtr = mpv_wait_event(handle, 0.2) else { break }
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE {
                    continue
                }
                if event.event_id == MPV_EVENT_SHUTDOWN {
                    break
                }
                self.handleMPVEventOnEventQueue(event, handle: handle, tracker: &tracker)
            }
        }
    }

    private func handleMPVEventOnEventQueue(
        _ event: mpv_event,
        handle: OpaquePointer,
        tracker: inout EventStreamTracker
    ) {
        switch event.event_id {
        case MPV_EVENT_LOG_MESSAGE:
            if let raw = event.data {
                let msg = raw.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                let prefix = msg.prefix.map { String(cString: $0) } ?? "mpv"
                let level = msg.level.map { String(cString: $0) } ?? "info"
                let text = msg.text.map { String(cString: $0) } ?? ""
                DiagnosticLogger.shared.logMPV(prefix: prefix, level: level, text: text)
            }

        case MPV_EVENT_COMMAND_REPLY:
            if event.reply_userdata >= Self.loadfileReplyTagBase {
                let replyGen = Int(event.reply_userdata - Self.loadfileReplyTagBase)
                if event.error >= 0,
                   let raw = event.data,
                   let entryId = Self.extractPlaylistEntryId(from: raw.assumingMemoryBound(to: mpv_event_command.self).pointee.result) {
                    tracker.entryIdToGeneration[entryId] = replyGen
                    if tracker.activeEntryId == entryId {
                        tracker.activeGeneration = replyGen
                    }
                }
            }

        case MPV_EVENT_START_FILE:
            if let raw = event.data {
                let startFile = raw.assumingMemoryBound(to: mpv_event_start_file.self).pointee
                let entryId = startFile.playlist_entry_id
                tracker.activeEntryId = entryId
                tracker.activeGeneration = tracker.entryIdToGeneration[entryId]
            }

        case MPV_EVENT_FILE_LOADED:
            let attributedGen = tracker.activeGeneration
            commandQueue.async { [weak self] in
                guard let self = self, !self.isShutDown else { return }
                guard let eventGen = attributedGen, eventGen == self.generation else { return }
                self.hasFileLoadedForGeneration = true
                if !self.userIntentIsPlaying, let h = self.mpvHandle {
                    self.setPropertyFlagAsync(h, "pause", true)
                }
                DiagnosticLogger.shared.log(.info, category: "MPVEngine", "MPV_EVENT_FILE_LOADED (gen=\(eventGen))")
                self.refreshTrackListOnCommandQueue()
                self.refreshChaptersOnCommandQueue()
                self.emitEvent(.fileLoaded(generation: eventGen), forGeneration: eventGen)
            }

        case MPV_EVENT_VIDEO_RECONFIG:
            let attributedGen = tracker.activeGeneration
            commandQueue.async { [weak self] in
                guard let self = self, !self.isShutDown, let h = self.mpvHandle else { return }
                guard let eventGen = attributedGen, eventGen == self.generation else { return }
                let osdW = Self.getPropertyString(h, "osd-width") ?? "?"
                let osdH = Self.getPropertyString(h, "osd-height") ?? "?"
                let matched = self.isOSDMatching(
                    h,
                    targetWidth: self.lastAppliedDrawableSize.width,
                    targetHeight: self.lastAppliedDrawableSize.height
                )
                DiagnosticLogger.shared.log(
                    .info,
                    category: "MPVEngine",
                    "MPV_EVENT_VIDEO_RECONFIG | osd=\(osdW)x\(osdH) target=\(self.lastAppliedDrawableSize.width)x\(self.lastAppliedDrawableSize.height) matched=\(matched) cropNudge=\(self.activeResizeCropNudge)"
                )
                if matched {
                    self.resizeVerifyWorkItem?.cancel()
                    self.resizeVerifyWorkItem = nil
                    self.resizeRetryStage = 0
                    // While playing, clear the 1px crop nudge on the very next frame (~16ms).
                    // While paused, keep the invisible 1px nudge to avoid a second MPSEEK_VERY_EXACT seek;
                    // it clears cleanly on next rotation toggle or on setPaused(false).
                    if !self.telemetry.isPaused && self.activeResizeCropNudge {
                        self.activeResizeCropNudge = false
                        self.setPropertyStringAsync(h, "video-crop", "")
                    }
                    self.emitEvent(.videoReconfigCompleted, forGeneration: eventGen)
                }
            }

        case MPV_EVENT_PLAYBACK_RESTART:
            let attributedGen = tracker.activeGeneration
            commandQueue.async { [weak self] in
                guard let self = self, !self.isShutDown else { return }
                guard let eventGen = attributedGen, eventGen == self.generation else { return }
                self.hasPlaybackRestartForGeneration = true
                self.hasAttemptedRecreateOnRecovery = false
                self.cancelRecoveryWatchdogOnCommandQueue()

                if self.lifecycleState != .background {
                    let wasRestoring = (self.lifecycleState == .restoring)
                    self.setLifecycleStateOnCommandQueue(.ready)
                    self.emitStatus(nil)
                    if (wasRestoring || !self.userIntentIsPlaying), let h = self.mpvHandle {
                        let targetPaused = !self.userIntentIsPlaying || self.isAudioInterrupted
                        self.setPropertyFlagAsync(h, "pause", targetPaused)
                        if !targetPaused && self.activeResizeCropNudge {
                            self.activeResizeCropNudge = false
                            self.setPropertyStringAsync(h, "video-crop", "")
                        }
                    }
                }

                // Verify actual AVAudioSession after mpv audio output initializes (PRD §7)
                let session = AVAudioSession.sharedInstance()
                self.telemetry.audioSessionCategory = session.category.rawValue
                self.telemetry.audioSessionMode = session.mode.rawValue
                DiagnosticLogger.shared.log(
                    .info,
                    category: "MPVEngine",
                    "MPV_EVENT_PLAYBACK_RESTART (gen=\(eventGen)) | vo=\(self.telemetry.vo) hwdec=\(self.telemetry.hwdecCurrent) audio=\(session.category.rawValue)/\(session.mode.rawValue)"
                )

                self.emitTelemetry(force: true)
                self.emitEvent(.playbackRestart(generation: eventGen), forGeneration: eventGen)

                // Emit authoritative post-seek time-pos right after playbackRestart so paused keyframe seeks
                // sync the scrubber thumb to the actual landed keyframe without jumping back to pre-seek time.
                if let h = self.mpvHandle {
                    var actualPos: Double = -1
                    if mpv_get_property(h, "time-pos", MPV_FORMAT_DOUBLE, &actualPos) >= 0,
                       actualPos.isFinite,
                       actualPos >= 0 {
                        self.telemetry.position = actualPos
                        if !self.isScrubbing && self.lifecycleState == .ready && (actualPos >= 0.5 || self.savedPosition < 1.0) {
                            self.savedPosition = actualPos
                        }
                        self.emitEvent(.timeChanged(position: actualPos, duration: self.telemetry.duration), forGeneration: eventGen)
                    }
                }
            }

        case MPV_EVENT_END_FILE:
            var reasonStr = "unknown"
            var errMsg: String? = nil
            var endedEntryId: Int64 = 0
            if let raw = event.data {
                let endFile = raw.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                endedEntryId = endFile.playlist_entry_id
                switch endFile.reason {
                case MPV_END_FILE_REASON_EOF:
                    reasonStr = "eof"
                case MPV_END_FILE_REASON_STOP:
                    reasonStr = "stop"
                case MPV_END_FILE_REASON_QUIT:
                    reasonStr = "quit"
                case MPV_END_FILE_REASON_ERROR:
                    reasonStr = "error"
                    errMsg = Self.errorString(endFile.error)
                case MPV_END_FILE_REASON_REDIRECT:
                    reasonStr = "redirect"
                default:
                    reasonStr = "other(\(endFile.reason.rawValue))"
                }
            }
            let attributedGen = tracker.entryIdToGeneration.removeValue(forKey: endedEntryId)
                ?? (tracker.activeEntryId == endedEntryId ? tracker.activeGeneration : nil)
            if tracker.activeEntryId == endedEntryId {
                tracker.activeEntryId = nil
                tracker.activeGeneration = nil
            }
            commandQueue.async { [weak self] in
                guard let self = self, !self.isShutDown else { return }
                guard let eventGen = attributedGen, eventGen == self.generation else { return }
                DiagnosticLogger.shared.log(
                    errMsg != nil ? .error : .info,
                    category: "MPVEngine",
                    "MPV_EVENT_END_FILE (gen=\(eventGen)) reason=\(reasonStr) err=\(errMsg ?? "none")"
                )
                if let errMsg = errMsg {
                    self.persistProgressIfAllowed(sync: false)
                    self.setLifecycleStateOnCommandQueue(.failed)
                    self.emitStatus("Playback gagal: \(errMsg)")
                    self.emitEvent(.error("Playback error: \(errMsg)"), forGeneration: eventGen)
                }
                self.emitEvent(.ended(reason: reasonStr, errorMessage: errMsg), forGeneration: eventGen)
            }

        case MPV_EVENT_PROPERTY_CHANGE:
            guard let raw = event.data else { return }
            let prop = raw.assumingMemoryBound(to: mpv_event_property.self).pointee
            guard let namePtr = prop.name else { return }
            let propName = String(cString: namePtr)

            var doubleVal: Double?
            var int64Val: Int64?
            var flagVal: Bool?
            var stringVal: String?

            if let dataPtr = prop.data {
                switch prop.format {
                case MPV_FORMAT_DOUBLE:
                    doubleVal = dataPtr.assumingMemoryBound(to: Double.self).pointee
                case MPV_FORMAT_INT64:
                    int64Val = dataPtr.assumingMemoryBound(to: Int64.self).pointee
                case MPV_FORMAT_FLAG:
                    flagVal = dataPtr.assumingMemoryBound(to: CInt.self).pointee != 0
                case MPV_FORMAT_STRING:
                    if let cStr = dataPtr.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                        stringVal = String(cString: cStr)
                    }
                default:
                    break
                }
            }

            let attributedGen = tracker.activeGeneration
            commandQueue.async { [weak self] in
                self?.applyObservedPropertyOnCommandQueue(
                    name: propName,
                    attributedGeneration: attributedGen,
                    doubleVal: doubleVal,
                    int64Val: int64Val,
                    flagVal: flagVal,
                    stringVal: stringVal
                )
            }

        default:
            break
        }
    }

    private func applyObservedPropertyOnCommandQueue(
        name: String,
        attributedGeneration: Int?,
        doubleVal: Double?,
        int64Val: Int64?,
        flagVal: Bool?,
        stringVal: String?
    ) {
        guard !isShutDown else { return }

        // Global player properties (not scoped to a single playlist entry) always pass through.
        let isGlobalProperty = (name == "pause" || name == "mute" || name == "speed")
        if !isGlobalProperty {
            guard let eventGen = attributedGeneration, eventGen == generation else {
                return
            }
        }

        switch name {
        case "time-pos":
            if let pos = doubleVal, pos.isFinite, pos >= 0 {
                telemetry.position = pos
                if hasFileLoadedForGeneration && hasPlaybackRestartForGeneration && !isScrubbing && lifecycleState == .ready {
                    // Guard against transient 0.0 ticks right after recovery seek overwriting a valid saved position (PRD §16 M4)
                    if pos >= 0.5 || savedPosition < 1.0 {
                        savedPosition = pos
                    }
                    let now = Date()
                    if now.timeIntervalSince(lastDiskFlushAt) >= 10.0 {
                        persistProgressIfAllowed(sync: false)
                    }
                }
                emitEvent(.timeChanged(position: pos, duration: telemetry.duration), forGeneration: generation)
                emitTelemetry(force: false)
            }

        case "duration":
            if let dur = doubleVal, dur.isFinite, dur > 0 {
                telemetry.duration = dur
                savedDuration = dur
                emitEvent(.timeChanged(position: telemetry.position, duration: dur), forGeneration: generation)
                emitTelemetry(force: true)
                updateLastChapterEndTimeIfNeededOnCommandQueue(duration: dur)
            }

        case "pause":
            if let paused = flagVal {
                telemetry.isPaused = paused
                // Suppress temporary pauseChanged UI flicker while actively dragging the scrubber.
                if !isScrubbing {
                    emitEvent(.pauseChanged(paused))
                }
                emitTelemetry(force: true)
            }

        case "paused-for-cache":
            if let buffering = flagVal {
                telemetry.isBuffering = buffering
                emitTelemetry(force: true)
            }

        case "hwdec-current":
            telemetry.hwdecCurrent = (stringVal?.isEmpty == false) ? stringVal! : "none (CPU)"
            emitTelemetry(force: true)

        case "current-vo":
            if let vo = stringVal, !vo.isEmpty {
                telemetry.vo = vo
                emitTelemetry(force: true)
            }

        case "frame-drop-count":
            if let drops = int64Val {
                telemetry.frameDropCount = drops
                emitTelemetry(force: false)
            }

        case "decoder-frame-drop-count":
            if let drops = int64Val {
                telemetry.decoderFrameDropCount = drops
                emitTelemetry(force: false)
            }

        case "demuxer-cache-duration":
            if let dur = doubleVal, dur.isFinite {
                telemetry.demuxerCacheDuration = dur
                emitTelemetry(force: false)
            }

        case "vid":
            if let vid = stringVal, !vid.isEmpty, vid != "no" {
                activeVidTrackId = vid
            }

        case "track-list/count":
            refreshTrackListOnCommandQueue()

        case "chapter-list/count":
            refreshChaptersOnCommandQueue()

        case "chapter":
            if let idx = int64Val {
                let parsedIdx = Int(idx)
                stateLock.lock()
                let changed = (currentChapterIndex != parsedIdx)
                currentChapterIndex = parsedIdx
                stateLock.unlock()
                if changed {
                    emitEvent(.currentChapterChanged(parsedIdx), forGeneration: generation)
                }
            }

        default:
            break
        }
    }

    // MARK: - Load & Background Recovery (§5 & §6)

    private func loadOnCommandQueue(
        _ item: MediaRef,
        startAt: Double,
        paused: Bool,
        resetRecoveryCounter: Bool,
        preassignedGeneration: Int? = nil
    ) {
        guard let handle = mpvHandle else {
            DiagnosticLogger.shared.log(.warning, category: "MPVEngine", "load called with nil handle -> initializing first")
            initializeMPVOnCommandQueue()
            guard mpvHandle != nil else { return }
            loadOnCommandQueue(
                item,
                startAt: startAt,
                paused: paused,
                resetRecoveryCounter: resetRecoveryCounter,
                preassignedGeneration: preassignedGeneration
            )
            return
        }

        if resetRecoveryCounter {
            hasAttemptedRecreateOnRecovery = false
        }
        cancelRecoveryWatchdogOnCommandQueue()
        pauseThumbWorkItem?.cancel()
        pauseThumbWorkItem = nil
        isScrubbing = false
        isAudioInterrupted = false
        cancelPendingResizeWorkItemsOnCommandQueue()
        if activeResizeCropNudge {
            activeResizeCropNudge = false
            setPropertyStringAsync(handle, "video-crop", "")
        }

        // When switching Prev/Next episode, save outgoing episode's last frame & progress before loading the next video
        if let outgoing = currentItem, outgoing.fileId != item.fileId {
            captureCurrentFrameThumbnailOnCommandQueue(minIntervalSeconds: 0.0)
            persistProgressIfAllowed(sync: false)
        }

        let assignedGen = preassignedGeneration ?? nextEnqueuedGeneration()
        generation = assignedGen
        hasFileLoadedForGeneration = false
        hasPlaybackRestartForGeneration = false
        currentItem = item
        savedPosition = max(0, startAt)
        savedDuration = 0
        telemetry.position = max(0, startAt)
        telemetry.duration = 0
        telemetry.isBuffering = false
        userIntentIsPlaying = !paused

        let uriKey = item.mpvURLString
        stateLock.lock()
        currentTracks = []
        currentChapters = []
        currentChapterIndex = -1
        if let knownSize = item.expectedFileSize, knownSize > 0 {
            knownFileSizesByURI[uriKey] = knownSize
        } else {
            knownFileSizesByURI.removeValue(forKey: uriKey)
        }
        stateLock.unlock()
        emitEvent(.tracksChanged([]), forGeneration: assignedGen)
        emitEvent(.chaptersChanged([]), forGeneration: assignedGen)
        emitEvent(.currentChapterChanged(-1), forGeneration: assignedGen)

        let isCurrentlyBackground = (lifecycleState == .background)
        if !isCurrentlyBackground {
            setLifecycleStateOnCommandQueue(.loading)
        }

        var loadOptions: [String] = []
        if startAt > 0.1 {
            loadOptions.append(String(format: "start=%.3f", startAt))
        }
        if isCurrentlyBackground {
            // PRD §6: If load runs while in background, enforce vid=no until foreground
            loadOptions.append("vid=no")
        }

        setPropertyFlagAsync(handle, "pause", paused || isCurrentlyBackground)

        // Tag drive:// URI with ?gen=<gen> so stale stream opens are rejected in 0ms without touching Google Drive API.
        let loadTargetURL: String
        if uriKey.hasPrefix("drive://") {
            loadTargetURL = "\(uriKey)?gen=\(assignedGen)"
        } else {
            loadTargetURL = uriKey
        }

        // PRD §5: mpv 0.38+ loadfile signature: ["loadfile", url, "replace", "-1", options]
        var cmdArgs = ["loadfile", loadTargetURL, "replace", "-1"]
        if !loadOptions.isEmpty {
            cmdArgs.append(loadOptions.joined(separator: ","))
        }

        DiagnosticLogger.shared.log(
            .info,
            category: "MPVEngine",
            "loadfile gen=\(assignedGen) file=\(item.fileName) start=\(String(format: "%.2f", startAt))s paused=\(paused)"
        )
        runCommandAsync(handle, cmdArgs, replyUserdata: Self.loadfileReplyTagBase &+ UInt64(assignedGen))
    }

    private func restoreFromBackgroundIfNeededOnCommandQueue() {
        guard lifecycleState == .background else { return }
        guard let handle = mpvHandle else {
            recreateEngineAtSavedPositionOnCommandQueue()
            return
        }

        setLifecycleStateOnCommandQueue(.restoring)
        streamBridge?.setBackgrounded(false)
        emitStatus("Memulihkan video...")
        configureAudioSession()

        // PRD §6: Restore demuxer cache, re-enable video track, exact seek, restore userIntent
        setPropertyStringAsync(handle, "demuxer-max-bytes", "64MiB")
        setPropertyStringAsync(handle, "demuxer-max-back-bytes", "32MiB")
        let targetVid = activeVidTrackId.isEmpty ? "auto" : activeVidTrackId
        setPropertyStringAsync(handle, "vid", targetVid)

        if savedPosition > 0.1 && hasFileLoadedForGeneration {
            runCommandAsync(handle, ["seek", String(format: "%.3f", savedPosition), "absolute+exact"])
        }
        setPropertyFlagAsync(handle, "pause", !userIntentIsPlaying)
        if userIntentIsPlaying && activeResizeCropNudge {
            activeResizeCropNudge = false
            setPropertyStringAsync(handle, "video-crop", "")
        }

        DiagnosticLogger.shared.log(
            .info,
            category: "MPVEngine",
            String(format: "Restoring from background -> vid=%@, seek=%.2fs, play=%@", targetVid, savedPosition, userIntentIsPlaying.description)
        )

        // Start 5s watchdog: if no playback-restart, fallback to loadfile with start=
        let currentGen = generation
        scheduleRecoveryWatchdogOnCommandQueue(afterSeconds: 5.0) { [weak self] in
            guard let self = self, !self.isShutDown, self.lifecycleState == .restoring else { return }
            guard let item = self.currentItem, self.generation == currentGen else { return }

            DiagnosticLogger.shared.log(
                .warning,
                category: "MPVEngine",
                String(format: "Recovery watchdog (5s) expired -> fallback loadfile start=%.2fs", self.savedPosition)
            )
            self.emitStatus("Memuat ulang stream di posisi terakhir...")
            self.loadOnCommandQueue(item, startAt: self.savedPosition, paused: !self.userIntentIsPlaying, resetRecoveryCounter: false)

            // Second 8s watchdog: if still no restart, recreate mpv + MetalLayerView once
            self.scheduleRecoveryWatchdogOnCommandQueue(afterSeconds: 8.0) { [weak self] in
                guard let self = self, !self.isShutDown else { return }
                guard !self.hasPlaybackRestartForGeneration else { return }
                if !self.hasAttemptedRecreateOnRecovery {
                    self.hasAttemptedRecreateOnRecovery = true
                    DiagnosticLogger.shared.log(.warning, category: "MPVEngine", "Second recovery watchdog expired -> recreating mpv + MetalLayerView once")
                    self.recreateEngineAtSavedPositionOnCommandQueue()
                } else {
                    self.setLifecycleStateOnCommandQueue(.failed)
                    self.emitStatus("Pemulihan gagal — ketuk Coba lagi")
                    self.emitEvent(.error("Pemulihan video gagal. Silakan ketuk Coba lagi."))
                }
            }
        }
    }

    private func recreateEngineAtSavedPositionOnCommandQueue() {
        guard !isShutDown else { return }
        let itemToRestore = currentItem
        let posToRestore = savedPosition
        let shouldPause = !userIntentIsPlaying

        emitStatus("Membuat ulang engine...")
        cancelPendingResizeWorkItemsOnCommandQueue()
        activeResizeCropNudge = false
        destroyHandleOnCommandQueue()

        // Recreate MetalLayerView on main thread synchronously from commandQueue (never vice versa!)
        DispatchQueue.main.sync {
            let newView = MetalLayerView(frame: self.metalLayerView.bounds)
            self.metalLayerView = newView
            self.currentMetalLayer = newView.metalLayer
            self.onMetalViewRecreated?(newView)
            self.lastAppliedDrawableSize = (
                Int(newView.metalLayer.drawableSize.width.rounded()),
                Int(newView.metalLayer.drawableSize.height.rounded())
            )
        }

        initializeMPVOnCommandQueue()
        if let item = itemToRestore, mpvHandle != nil {
            loadOnCommandQueue(item, startAt: posToRestore, paused: shouldPause, resetRecoveryCounter: false)
        }
    }

    private func shutdownInternal(preserveActiveSession: Bool) {
        // Strongly capture self until destroyHandleOnCommandQueue() finishes so mpv_handle never leaks on dismiss.
        commandQueue.async {
            guard !self.isShutDown else { return }
            self.pauseThumbWorkItem?.cancel()
            self.pauseThumbWorkItem = nil
            self.isScrubbing = false

            // Capture final watched frame asynchronously on background commandQueue before tearing down mpv
            self.captureCurrentFrameThumbnailOnCommandQueue(minIntervalSeconds: 0.0)

            if preserveActiveSession {
                self.persistProgressIfAllowed(sync: true)
            } else if let item = self.currentItem, self.hasFileLoadedForGeneration && self.hasPlaybackRestartForGeneration {
                // Save watch history even on clean close
                ActiveSessionStore.shared.saveWatchRecord(
                    accountId: item.accountId,
                    fileId: item.fileId,
                    parentFolderId: item.parentFolderId,
                    fileName: item.fileName,
                    position: self.savedPosition,
                    duration: self.savedDuration,
                    sync: false
                )
            }

            self.stateLock.lock()
            self.isShutDown = true
            self.stateLock.unlock()
            self.cancelPendingResizeWorkItemsOnCommandQueue()
            self.activeResizeCropNudge = false
            self.cancelRecoveryWatchdogOnCommandQueue()
            self.destroyHandleOnCommandQueue()
            self.setLifecycleStateOnCommandQueue(.idle)
            DiagnosticLogger.shared.log(.info, category: "MPVEngine", "MPVEngine shutdown complete on background queue")
        }
    }

    // MARK: - Last-Watched Scene Thumbnail Capture (`screenshot-raw`, no libjpeg needed)

    private func scheduleDebouncedPauseThumbnailCaptureOnCommandQueue() {
        pauseThumbWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.captureCurrentFrameThumbnailOnCommandQueue(minIntervalSeconds: 2.0)
        }
        pauseThumbWorkItem = work
        commandQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func captureCurrentFrameThumbnailOnCommandQueue(minIntervalSeconds: TimeInterval) {
        precondition(!Thread.isMainThread, "screenshot-raw must NEVER run on main thread")
        guard !isShutDown,
              let handle = mpvHandle,
              let item = currentItem,
              lifecycleState == .ready,
              hasFileLoadedForGeneration,
              hasPlaybackRestartForGeneration,
              !telemetry.isBuffering,
              streamBridge?.hasOfflineActiveStream != true else {
            return
        }

        if minIntervalSeconds > 0, Date().timeIntervalSince(lastThumbCaptureAt) < minIntervalSeconds {
            return
        }

        if let vid = Self.getPropertyString(handle, "vid"), vid == "no" {
            return
        }

        let startAt = Date()
        guard let thumbImage = Self.captureRawFrameThumbnail(handle: handle, maxWidth: 320) else {
            return
        }
        lastThumbCaptureAt = Date()
        ContinueThumbCache.shared.saveThumbnail(thumbImage, accountId: item.accountId, fileId: item.fileId, quality: 0.72)

        let elapsedMs = Int(Date().timeIntervalSince(startAt) * 1000)
        DiagnosticLogger.shared.log(
            .debug,
            category: "MPVEngine",
            "Captured ContinueThumb \(Int(thumbImage.size.width))x\(Int(thumbImage.size.height)) for \(item.fileName) in \(elapsedMs) ms"
        )
    }

    private static func captureRawFrameThumbnail(handle: OpaquePointer, maxWidth: Int) -> UIImage? {
        let cmdStr = strdup("screenshot-raw")
        let modeStr = strdup("video")
        defer {
            if let p = cmdStr { free(p) }
            if let p = modeStr { free(p) }
        }
        guard let c0 = cmdStr, let c1 = modeStr else { return nil }

        var n0 = mpv_node()
        n0.format = MPV_FORMAT_STRING
        n0.u.string = c0

        var n1 = mpv_node()
        n1.format = MPV_FORMAT_STRING
        n1.u.string = c1

        var argNodes = [n0, n1]

        var result = mpv_node()
        let status: CInt = argNodes.withUnsafeMutableBufferPointer { buf in
            var nodeList = mpv_node_list(num: CInt(buf.count), values: buf.baseAddress, keys: nil)
            return withUnsafeMutablePointer(to: &nodeList) { listPtr in
                var argsNode = mpv_node()
                argsNode.format = MPV_FORMAT_NODE_ARRAY
                argsNode.u.list = listPtr
                return mpv_command_node(handle, &argsNode, &result)
            }
        }

        guard status >= 0 else {
            return nil
        }
        defer {
            mpv_free_node_contents(&result)
        }

        guard result.format == MPV_FORMAT_NODE_MAP,
              let mapPtr = result.u.list else {
            return nil
        }

        let count = Int(mapPtr.pointee.num)
        guard count > 0,
              let keysPtr = mapPtr.pointee.keys,
              let valuesPtr = mapPtr.pointee.values else {
            return nil
        }

        var width = 0
        var height = 0
        var strideBytes = 0
        var formatName = "bgr0"
        var rawDataPtr: UnsafeMutableRawPointer?
        var rawDataSize = 0

        for idx in 0..<count {
            guard let keyC = keysPtr[idx] else { continue }
            let key = String(cString: keyC)
            let val = valuesPtr[idx]

            switch key {
            case "w":
                if val.format == MPV_FORMAT_INT64 { width = Int(val.u.int64) }
            case "h":
                if val.format == MPV_FORMAT_INT64 { height = Int(val.u.int64) }
            case "stride":
                if val.format == MPV_FORMAT_INT64 { strideBytes = Int(val.u.int64) }
            case "format":
                if val.format == MPV_FORMAT_STRING, let s = val.u.string {
                    formatName = String(cString: s)
                }
            case "data":
                if val.format == MPV_FORMAT_BYTE_ARRAY, let ba = val.u.ba {
                    rawDataPtr = ba.pointee.data
                    rawDataSize = Int(ba.pointee.size)
                }
            default:
                break
            }
        }

        guard width > 0,
              height > 0,
              strideBytes >= width * 4,
              (formatName == "bgr0" || formatName == "bgra" || formatName == "rgba"),
              let dataPtr = rawDataPtr else {
            return nil
        }
        let (requiredBytes, overflow) = strideBytes.multipliedReportingOverflow(by: height)
        guard !overflow, rawDataSize >= requiredBytes else {
            return nil
        }

        let bitmapInfo: CGBitmapInfo
        if formatName == "rgba" {
            bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
        } else {
            // bgr0 / bgra on little-endian arm64
            bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let byteData = Data(bytesNoCopy: dataPtr, count: rawDataSize, deallocator: .none)
        guard let provider = CGDataProvider(data: byteData as CFData),
              let fullCG = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: strideBytes,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }

        // Downscale immediately to max 320 px width (preserving aspect ratio) before freeing full frame
        let targetW = min(maxWidth, width)
        let targetH = max(1, Int((Double(height) * Double(targetW) / Double(width)).rounded()))
        let outBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: outBitmapInfo.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(fullCG, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let scaledCG = ctx.makeImage() else {
            return nil
        }
        return UIImage(cgImage: scaledCG)
    }

    private func destroyHandleOnCommandQueue() {
        precondition(!Thread.isMainThread, "mpv_terminate_destroy must NEVER be called on main thread")

        streamBridge?.closeAndCancelAll()

        guard let handle = mpvHandle else {
            streamBridge = nil
            return
        }
        mpvHandle = nil

        stateLock.lock()
        stopEventLoopFlag = true
        let group = eventLoopGroup
        eventLoopGroup = nil
        stateLock.unlock()

        mpv_wakeup(handle)
        group?.wait()

        // Only after event loop has exited do we terminate & destroy mpv
        mpv_terminate_destroy(handle)
        // Release streamBridge only AFTER mpv_terminate_destroy returns (stream_cb.h guarantee)
        streamBridge = nil
    }

    // MARK: - Persistence & Watchdog Helpers

    private func persistProgressIfAllowed(sync: Bool) {
        guard hasFileLoadedForGeneration,
              hasPlaybackRestartForGeneration,
              !isScrubbing,
              let item = currentItem,
              savedPosition.isFinite,
              savedPosition >= 0 else {
            return
        }

        lastDiskFlushAt = Date()

        ActiveSessionStore.shared.saveWatchRecord(
            accountId: item.accountId,
            fileId: item.fileId,
            parentFolderId: item.parentFolderId,
            fileName: item.fileName,
            position: savedPosition,
            duration: savedDuration,
            sync: sync
        )

        let session = ActivePlayerSession(
            sourceKind: item.sourceKind,
            accountId: item.accountId,
            fileId: item.fileId,
            parentFolderId: item.parentFolderId,
            fileName: item.fileName,
            localBookmarkData: item.localBookmarkData,
            renderer: renderer.rawValue,
            position: savedPosition,
            duration: savedDuration,
            audioTrackPref: nil,
            subTrackPref: nil,
            orientationMode: persistedOrientationMode,
            isScreenLocked: persistedScreenLocked,
            updatedAt: Date()
        )
        ActiveSessionStore.shared.saveActiveSession(session, sync: sync)
    }

    private func scheduleRecoveryWatchdogOnCommandQueue(afterSeconds: TimeInterval, block: @escaping () -> Void) {
        cancelRecoveryWatchdogOnCommandQueue()
        let item = DispatchWorkItem(block: block)
        recoveryWatchdogWorkItem = item
        commandQueue.asyncAfter(deadline: .now() + afterSeconds, execute: item)
    }

    private func cancelRecoveryWatchdogOnCommandQueue() {
        recoveryWatchdogWorkItem?.cancel()
        recoveryWatchdogWorkItem = nil
    }

    private func makeDriveStreamSource(for uri: String) -> ByteStreamSource? {
        // Format: drive://<accountId>/<fileId>[?gen=<gen>]
        guard uri.hasPrefix("drive://") else { return nil }
        let stripped = String(uri.dropFirst("drive://".count))
        let querySplit = stripped.split(separator: "?", maxSplits: 1)
        let pathPart = String(querySplit[0])
        var uriGen: Int? = nil
        if querySplit.count == 2 {
            for pair in querySplit[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 && kv[0] == "gen", let parsed = Int(kv[1]) {
                    uriGen = parsed
                }
            }
        }

        let parts = pathPart.split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let accountId = String(parts[0])
        let fileId = String(parts[1])
        let baseURI = "drive://\(accountId)/\(fileId)"

        // Read shared engine state under `stateLock`, then release BEFORE creating stream source or calling callbacks.
        stateLock.lock()
        let shutDown = isShutDown
        let latestGen = latestEnqueuedGeneration
        let knownFileSize = knownFileSizesByURI[baseURI]
        stateLock.unlock()

        guard !shutDown else { return nil }
        if let uriGen = uriGen, uriGen < latestGen {
            DiagnosticLogger.shared.log(
                .info,
                category: "MPVEngine",
                "Rejected stale drive:// open (uriGen=\(uriGen) < latestGen=\(latestGen))"
            )
            return nil
        }

        guard let tokenProvider = tokenProvider else {
            DiagnosticLogger.shared.log(.error, category: "MPVEngine", "No DriveTokenProvider configured for \(baseURI)")
            return nil
        }

        let capturedGen = uriGen ?? latestGen
        return DriveByteSource(
            accountId: accountId,
            fileId: fileId,
            tokenProvider: tokenProvider,
            knownFileSize: knownFileSize,
            onStatusChange: { [weak self] statusMsg in
                self?.commandQueue.async { [weak self] in
                    guard let self = self, !self.isShutDown, capturedGen == self.generation else { return }
                    self.emitStatus(statusMsg)
                }
            },
            onFileSizeChanged: { [weak self] verifiedSize in
                self?.commandQueue.async { [weak self] in
                    guard let self = self, !self.isShutDown, capturedGen == self.generation else { return }
                    guard let item = self.currentItem, item.mpvURLString == baseURI else { return }
                    guard item.expectedFileSize != verifiedSize else { return }

                    self.stateLock.lock()
                    if verifiedSize > 0 {
                        self.knownFileSizesByURI[baseURI] = verifiedSize
                    } else {
                        self.knownFileSizesByURI.removeValue(forKey: baseURI)
                    }
                    self.stateLock.unlock()

                    let pos = self.savedPosition
                    let shouldPause = !self.userIntentIsPlaying
                    DiagnosticLogger.shared.log(
                        .warning,
                        category: "MPVEngine",
                        String(format: "Verified file size (%lld B) differed from cached size -> reloading %@ at %.2fs", verifiedSize, item.fileName, pos)
                    )
                    let updatedRef = MediaRef(
                        source: item.source,
                        fileName: item.fileName,
                        parentFolderId: item.parentFolderId,
                        localBookmarkData: item.localBookmarkData,
                        expectedFileSize: verifiedSize > 0 ? verifiedSize : nil
                    )
                    self.loadOnCommandQueue(updatedRef, startAt: pos, paused: shouldPause, resetRecoveryCounter: false)
                }
            }
        )
    }

    // MARK: - Track List & Property Helpers

    private func refreshTrackListOnCommandQueue() {
        guard let handle = mpvHandle else { return }
        guard let countStr = Self.getPropertyString(handle, "track-list/count"),
              let count = Int(countStr),
              count > 0 else {
            stateLock.lock()
            currentTracks = []
            stateLock.unlock()
            emitEvent(.tracksChanged([]))
            return
        }

        var parsed: [MediaTrack] = []
        for idx in 0..<count {
            guard let idStr = Self.getPropertyString(handle, "track-list/\(idx)/id"),
                  let id = Int(idStr),
                  let typeStr = Self.getPropertyString(handle, "track-list/\(idx)/type") else {
                continue
            }

            let kind: TrackKind
            switch typeStr {
            case "video":
                kind = .video
            case "audio":
                kind = .audio
            case "sub":
                kind = .subtitle
            default:
                continue
            }

            let title = Self.getPropertyString(handle, "track-list/\(idx)/title")
            let lang = Self.getPropertyString(handle, "track-list/\(idx)/lang")
            let codec = Self.getPropertyString(handle, "track-list/\(idx)/codec")
            let selected = Self.getPropertyString(handle, "track-list/\(idx)/selected") == "yes"
            let isDefault = Self.getPropertyString(handle, "track-list/\(idx)/default") == "yes"
            let isExternal = Self.getPropertyString(handle, "track-list/\(idx)/external") == "yes"

            parsed.append(
                MediaTrack(
                    id: id,
                    kind: kind,
                    title: title,
                    language: lang,
                    codec: codec,
                    isSelected: selected,
                    isDefault: isDefault,
                    isExternal: isExternal
                )
            )
        }

        stateLock.lock()
        currentTracks = parsed
        stateLock.unlock()
        emitEvent(.tracksChanged(parsed), forGeneration: generation)
    }

    private func refreshChaptersOnCommandQueue() {
        guard let handle = mpvHandle, !isShutDown else { return }

        var node = mpv_node()
        let status = mpv_get_property(handle, "chapter-list", MPV_FORMAT_NODE, &node)
        guard status >= 0 else {
            stateLock.lock()
            let wasNonEmpty = !currentChapters.isEmpty
            currentChapters = []
            currentChapterIndex = -1
            stateLock.unlock()
            if wasNonEmpty {
                emitEvent(.chaptersChanged([]), forGeneration: generation)
                emitEvent(.currentChapterChanged(-1), forGeneration: generation)
            }
            return
        }
        defer {
            mpv_free_node_contents(&node)
        }

        guard node.format == MPV_FORMAT_NODE_ARRAY,
              let arrayPtr = node.u.list,
              arrayPtr.pointee.num > 0,
              let elementsPtr = arrayPtr.pointee.values else {
            stateLock.lock()
            let wasNonEmpty = !currentChapters.isEmpty
            currentChapters = []
            currentChapterIndex = -1
            stateLock.unlock()
            if wasNonEmpty {
                emitEvent(.chaptersChanged([]), forGeneration: generation)
                emitEvent(.currentChapterChanged(-1), forGeneration: generation)
            }
            return
        }

        let count = Int(arrayPtr.pointee.num)
        var rawEntries: [(title: String, startTime: Double)] = []
        rawEntries.reserveCapacity(count)

        for idx in 0..<count {
            let elem = elementsPtr[idx]
            guard elem.format == MPV_FORMAT_NODE_MAP,
                  let mapPtr = elem.u.list,
                  let keysPtr = mapPtr.pointee.keys,
                  let valsPtr = mapPtr.pointee.values else {
                continue
            }
            var title = ""
            var startTime: Double?
            let kvCount = Int(mapPtr.pointee.num)
            for j in 0..<kvCount {
                guard let keyC = keysPtr[j] else { continue }
                let key = String(cString: keyC)
                let val = valsPtr[j]
                if key == "title", val.format == MPV_FORMAT_STRING, let s = val.u.string {
                    title = String(cString: s)
                } else if key == "time" {
                    if val.format == MPV_FORMAT_DOUBLE, val.u.double_.isFinite {
                        startTime = max(0, val.u.double_)
                    } else if val.format == MPV_FORMAT_INT64 {
                        startTime = max(0, Double(val.u.int64))
                    }
                }
            }
            if let start = startTime {
                rawEntries.append((title: title, startTime: start))
            }
        }

        let totalDur = savedDuration.isFinite && savedDuration > 0 ? savedDuration : 0
        var parsed: [MediaChapter] = []
        parsed.reserveCapacity(rawEntries.count)
        for idx in 0..<rawEntries.count {
            let entry = rawEntries[idx]
            let endTime: Double
            if idx + 1 < rawEntries.count {
                endTime = max(entry.startTime, rawEntries[idx + 1].startTime)
            } else {
                endTime = max(entry.startTime, totalDur)
            }
            parsed.append(
                MediaChapter(
                    id: idx,
                    title: entry.title,
                    startTime: entry.startTime,
                    endTime: endTime
                )
            )
        }

        var chapIdx: Int64 = -1
        let activeChapIdx = (mpv_get_property(handle, "chapter", MPV_FORMAT_INT64, &chapIdx) >= 0) ? Int(chapIdx) : -1

        stateLock.lock()
        let chaptersChanged = (currentChapters != parsed)
        let indexChanged = (currentChapterIndex != activeChapIdx)
        currentChapters = parsed
        currentChapterIndex = activeChapIdx
        stateLock.unlock()

        if chaptersChanged {
            DiagnosticLogger.shared.log(.info, category: "MPVEngine", "Loaded \(parsed.count) chapter(s) (gen=\(generation))")
            emitEvent(.chaptersChanged(parsed), forGeneration: generation)
        }
        if indexChanged {
            emitEvent(.currentChapterChanged(activeChapIdx), forGeneration: generation)
        }
    }

    private func updateLastChapterEndTimeIfNeededOnCommandQueue(duration: Double) {
        guard duration.isFinite, duration > 0 else { return }
        stateLock.lock()
        guard let last = currentChapters.last, abs(last.endTime - duration) > 0.5 else {
            stateLock.unlock()
            return
        }
        var updated = currentChapters
        updated[updated.count - 1] = MediaChapter(
            id: last.id,
            title: last.title,
            startTime: last.startTime,
            endTime: max(last.startTime, duration)
        )
        currentChapters = updated
        stateLock.unlock()
        emitEvent(.chaptersChanged(updated), forGeneration: generation)
    }

    private func runCommandAsync(_ handle: OpaquePointer, _ args: [String], replyUserdata: UInt64 = 0) {
        var cArgs: [UnsafePointer<CChar>?] = args.map { arg in
            guard let dup = strdup(arg) else { return nil }
            return UnsafePointer(dup)
        }
        cArgs.append(nil)

        let status = mpv_command_async(handle, replyUserdata, &cArgs)
        for ptr in cArgs {
            if let p = ptr {
                free(UnsafeMutablePointer(mutating: p))
            }
        }
        if status < 0 {
            DiagnosticLogger.shared.log(
                .warning,
                category: "MPVEngine",
                "mpv_command_async(\(args.first ?? "")) failed: \(Self.errorString(status))"
            )
        }
    }

    private func setPropertyStringAsync(_ handle: OpaquePointer, _ name: String, _ value: String) {
        value.withCString { cStr in
            var ptr: UnsafePointer<CChar>? = cStr
            let status = mpv_set_property_async(handle, 0, name, MPV_FORMAT_STRING, &ptr)
            if status < 0 {
                DiagnosticLogger.shared.log(
                    .warning,
                    category: "MPVEngine",
                    "mpv_set_property_async(\(name)=\(value)) failed: \(Self.errorString(status))"
                )
            }
        }
    }

    private func setPropertyFlagAsync(_ handle: OpaquePointer, _ name: String, _ value: Bool) {
        var flag: CInt = value ? 1 : 0
        let status = mpv_set_property_async(handle, 0, name, MPV_FORMAT_FLAG, &flag)
        if status < 0 {
            DiagnosticLogger.shared.log(
                .warning,
                category: "MPVEngine",
                "mpv_set_property_async(\(name)=\(value)) failed: \(Self.errorString(status))"
            )
        }
    }

    private func setPropertyDoubleAsync(_ handle: OpaquePointer, _ name: String, _ value: Double) {
        var val = value
        let status = mpv_set_property_async(handle, 0, name, MPV_FORMAT_DOUBLE, &val)
        if status < 0 {
            DiagnosticLogger.shared.log(
                .warning,
                category: "MPVEngine",
                "mpv_set_property_async(\(name)=\(value)) failed: \(Self.errorString(status))"
            )
        }
    }

    private func setPropertyInt64Async(_ handle: OpaquePointer, _ name: String, _ value: Int64) {
        var val = value
        let status = mpv_set_property_async(handle, 0, name, MPV_FORMAT_INT64, &val)
        if status < 0 {
            DiagnosticLogger.shared.log(
                .warning,
                category: "MPVEngine",
                "mpv_set_property_async(\(name)=\(value)) failed: \(Self.errorString(status))"
            )
        }
    }

    private func setLifecycleStateOnCommandQueue(_ newState: EngineLifecycleState) {
        lifecycleState = newState
        telemetry.state = newState
        emitEvent(.stateChanged(newState))
        emitTelemetry(force: true)
    }

    private func emitStatus(_ message: String?) {
        telemetry.statusMessage = message
        emitEvent(.statusMessage(message))
        emitTelemetry(force: true)
    }

    private func emitTelemetry(force: Bool) {
        let now = Date()
        if !force && now.timeIntervalSince(lastTelemetryEmitAt) < 0.4 {
            return
        }
        lastTelemetryEmitAt = now
        telemetry.activeHTTPRequests = streamBridge?.totalActiveHTTPRequests ?? 0
        let snapshot = telemetry
        emitEvent(.telemetryUpdated(snapshot))
    }

    private func emitEvent(_ event: PlayerEvent, forGeneration eventGen: Int? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let eventGen = eventGen, eventGen != self.currentLatestGeneration() {
                return
            }
            self.onEvent?(event)
        }
    }

    private func nextEnqueuedGeneration() -> Int {
        stateLock.lock()
        latestEnqueuedGeneration += 1
        let value = latestEnqueuedGeneration
        stateLock.unlock()
        return value
    }

    private func currentLatestGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestEnqueuedGeneration
    }

    private static func extractPlaylistEntryId(from node: mpv_node) -> Int64? {
        guard node.format == MPV_FORMAT_NODE_MAP,
              let mapPtr = node.u.list else {
            return nil
        }
        let count = Int(mapPtr.pointee.num)
        guard count > 0,
              let keysPtr = mapPtr.pointee.keys,
              let valuesPtr = mapPtr.pointee.values else {
            return nil
        }
        for idx in 0..<count {
            guard let keyC = keysPtr[idx] else { continue }
            if String(cString: keyC) == "playlist_entry_id" {
                let val = valuesPtr[idx]
                if val.format == MPV_FORMAT_INT64 {
                    return val.u.int64
                }
            }
        }
        return nil
    }

    private func checkOptionStatus(_ label: String, _ status: CInt) {
        if status < 0 {
            DiagnosticLogger.shared.log(
                .warning,
                category: "MPVEngine",
                "Option \(label) returned \(status) (\(Self.errorString(status)))"
            )
        }
    }

    private static func getPropertyString(_ handle: OpaquePointer, _ name: String) -> String? {
        guard let cStr = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(cStr) }
        return String(cString: cStr)
    }

    private static func errorString(_ code: CInt) -> String {
        if let cStr = mpv_error_string(code) {
            return String(cString: cStr)
        }
        return "mpv error \(code)"
    }
}
