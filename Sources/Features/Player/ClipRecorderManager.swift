import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import Photos
import ReplayKit
import UIKit

enum ClipSaveOutcome {
    case savedToPhotos
    case needsShareFallback(fileURL: URL, reason: String)
}

enum ClipRecorderError: LocalizedError {
    case recorderUnavailable
    case alreadyRecording
    case notRecording
    case noFramesCaptured
    case writerFailed(String)
    case replayKitFailed(domain: String, code: Int, description: String)

    var errorDescription: String? {
        switch self {
        case .recorderUnavailable:
            return "Perekaman layar ReplayKit tidak tersedia di perangkat ini."
        case .alreadyRecording:
            return "Perekaman klip sedang berlangsung."
        case .notRecording:
            return "Tidak ada perekaman yang aktif."
        case .noFramesCaptured:
            return "Belum ada frame video yang terekam."
        case .writerFailed(let detail):
            return "Gagal menulis file video: \(detail)"
        case .replayKitFailed(_, let code, let description):
            return "ReplayKit gagal (kode \(code)): \(description)"
        }
    }
}

/// Captures short 720p H.264/AAC clips with burned-in `.ass` subtitles using Apple-native
/// `RPScreenRecorder.startCapture` + lazy `AVAssetWriter` (VideoToolbox hardware scaling, 0 extra RAM copies).
final class ClipRecorderManager {
    static let maxClipDurationSeconds: TimeInterval = 180.0 // 3-minute safety limit for 3 GB RAM / thermal A10
    static let tempClipPrefix = "drivestream_clip_"

    private enum State {
        case idle
        case starting
        case recording
        case stopping
    }

    private let writerQueue = DispatchQueue(label: "com.rafi.drivestream.cliprecorder.writer", qos: .userInitiated)
    private let stateLock = NSLock()
    private var state: State = .idle

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioAppInput: AVAssetWriterInput?
    private var outputURL: URL?

    private var hasStartedSession = false
    private var firstVideoPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastAudioPTS: CMTime = .invalid
    private var appendedVideoFrames: Int = 0
    private var droppedVideoFrames: Int = 0
    private var appendedAudioBuffers: Int = 0

    // Optional audio format observed if an `.audioApp` buffer arrives before the first `.video` frame
    private var detectedAudioSampleRate: Double = 44100.0
    private var detectedAudioChannels: Int = 2

    private var startedAt: Date?
    private var maxDurationTimer: Timer?
    private var onAutoMaxDurationReached: (() -> Void)?
    private var onRuntimeError: ((Error) -> Void)?

    var isRecordingOrStarting: Bool {
        let st = currentState()
        return st == .starting || st == .recording
    }

    var isActivelyRecording: Bool {
        return currentState() == .recording
    }

    private func currentState() -> State {
        stateLock.lock()
        let current = state
        stateLock.unlock()
        return current
    }

    private func setState(_ newState: State) {
        stateLock.lock()
        state = newState
        stateLock.unlock()
    }

    /// Removes orphaned temp clip files left behind after crash or jetsam.
    static func cleanupOrphanedTempClips() {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let tmpDir = fm.temporaryDirectory
            guard let files = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) else {
                return
            }
            var removed = 0
            for url in files where url.lastPathComponent.hasPrefix(Self.tempClipPrefix) {
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                }
            }
            if removed > 0 {
                DiagnosticLogger.shared.log(.info, category: "ClipRecorder", "Cleaned up \(removed) orphaned temp clip(s)")
            }
        }
    }

    func startRecording(
        onStarted: @escaping () -> Void,
        onAutoMaxDurationReached: @escaping () -> Void,
        onError: @escaping (Error) -> Void
    ) {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            DispatchQueue.main.async { onError(ClipRecorderError.recorderUnavailable) }
            return
        }

        stateLock.lock()
        guard state == .idle else {
            stateLock.unlock()
            DispatchQueue.main.async { onError(ClipRecorderError.alreadyRecording) }
            return
        }
        state = .starting
        startedAt = nil
        stateLock.unlock()

        writerQueue.sync {
            self.resetWriterObjectsLocked()
            self.onRuntimeError = onError
        }

        self.onAutoMaxDurationReached = onAutoMaxDurationReached
        recorder.isMicrophoneEnabled = false
        recorder.isCameraEnabled = false

        DiagnosticLogger.shared.log(.info, category: "ClipRecorder", "Requesting RPScreenRecorder.startCapture (720p H.264/AAC)")

        recorder.startCapture(handler: { [weak self] sampleBuffer, sampleBufferType, error in
            guard let self = self else { return }
            if let error = error {
                let nsErr = error as NSError
                DiagnosticLogger.shared.log(
                    .error,
                    category: "ClipRecorder",
                    "Capture sample error | domain=\(nsErr.domain) code=\(nsErr.code) desc=\(nsErr.localizedDescription)"
                )
                return
            }
            guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
            self.writerQueue.sync {
                self.handleSampleBufferLocked(sampleBuffer, type: sampleBufferType)
            }
        }, completionHandler: { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                let nsErr = error as NSError
                DiagnosticLogger.shared.log(
                    .error,
                    category: "ClipRecorder",
                    "startCapture failed | domain=\(nsErr.domain) code=\(nsErr.code) desc=\(nsErr.localizedDescription)"
                )
                let wrapped = ClipRecorderError.replayKitFailed(
                    domain: nsErr.domain,
                    code: nsErr.code,
                    description: nsErr.localizedDescription
                )
                self.writerQueue.async {
                    self.abortAndCleanupLocked(nextState: .idle)
                    DispatchQueue.main.async {
                        self.invalidateMaxDurationTimer()
                        onError(wrapped)
                    }
                }
                return
            }

            self.stateLock.lock()
            let transitioned: Bool
            if self.state == .starting {
                self.state = .recording
                self.startedAt = Date()
                transitioned = true
            } else {
                transitioned = false
            }
            self.stateLock.unlock()

            guard transitioned else {
                // Stop was requested while starting; stopCapture MUST run outside writerQueue.
                RPScreenRecorder.shared().stopCapture(handler: nil)
                return
            }

            DiagnosticLogger.shared.log(.info, category: "ClipRecorder", "RPScreenRecorder.startCapture active")
            DispatchQueue.main.async {
                self.scheduleMaxDurationTimer()
                onStarted()
            }
        })
    }

    func stopRecording(completion: @escaping (Result<(url: URL, duration: TimeInterval), Error>) -> Void) {
        DispatchQueue.main.async {
            self.invalidateMaxDurationTimer()
        }

        stateLock.lock()
        let shouldStop = (state == .recording || state == .starting)
        if shouldStop {
            state = .stopping
        }
        stateLock.unlock()

        guard shouldStop else {
            DispatchQueue.main.async { completion(.failure(ClipRecorderError.notRecording)) }
            return
        }

        // Stop ReplayKit capture FIRST outside writerQueue so writerQueue.sync sample callbacks never deadlock,
        // then finalize AVAssetWriter asynchronously on serial writerQueue.
        RPScreenRecorder.shared().stopCapture { [weak self] stopError in
            guard let self = self else { return }
            if let stopError = stopError {
                let nsErr = stopError as NSError
                DiagnosticLogger.shared.log(
                    .warning,
                    category: "ClipRecorder",
                    "stopCapture warning | domain=\(nsErr.domain) code=\(nsErr.code) desc=\(nsErr.localizedDescription)"
                )
            }

            self.writerQueue.async {
                self.finalizeWriterLocked(completion: completion)
            }
        }
    }

    /// Saves a recorded `.mp4` clip to the Photos library (`.addOnly`, iOS 14+), deleting the temp file on success.
    /// Falls back to `.needsShareFallback` if permission is denied or Photos rejects the file.
    func saveClipToPhotos(fileURL: URL, completion: @escaping (ClipSaveOutcome) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DiagnosticLogger.shared.log(.warning, category: "ClipRecorder", "Photos addOnly permission denied (status=\(status.rawValue)) -> Share fallback")
                DispatchQueue.main.async {
                    completion(.needsShareFallback(fileURL: fileURL, reason: "Izin Galeri Foto ditolak."))
                }
                return
            }

            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }, completionHandler: { success, error in
                if success {
                    try? FileManager.default.removeItem(at: fileURL)
                    DiagnosticLogger.shared.log(.info, category: "ClipRecorder", "Clip saved to Photos and temp file removed")
                    DispatchQueue.main.async {
                        completion(.savedToPhotos)
                    }
                } else {
                    let msg = error?.localizedDescription ?? "Gagal menyimpan ke Galeri Foto."
                    DiagnosticLogger.shared.log(.error, category: "ClipRecorder", "PHPhotoLibrary save failed: \(msg)")
                    DispatchQueue.main.async {
                        completion(.needsShareFallback(fileURL: fileURL, reason: msg))
                    }
                }
            })
        }
    }

    // MARK: - Private Writer Pipeline (writerQueue)

    private func handleSampleBufferLocked(_ sampleBuffer: CMSampleBuffer, type: RPSampleBufferType) {
        let st = currentState()
        guard st == .recording || st == .starting else { return }

        switch type {
        case .audioApp:
            guard CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }

            if assetWriter == nil {
                // Capture actual audio sample rate & channels if an audioApp buffer arrives before first video frame
                if let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee {
                    if asbd.mSampleRate >= 8000 && asbd.mSampleRate <= 96000 {
                        detectedAudioSampleRate = asbd.mSampleRate
                    }
                    if asbd.mChannelsPerFrame >= 1 && asbd.mChannelsPerFrame <= 2 {
                        detectedAudioChannels = Int(asbd.mChannelsPerFrame)
                    }
                }
                return
            }

            guard hasStartedSession,
                  let writer = assetWriter,
                  writer.status == .writing,
                  let audioInput = audioAppInput,
                  audioInput.isReadyForMoreMediaData else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid, !pts.isIndefinite else { return }
            if firstVideoPTS.isValid && CMTimeCompare(pts, firstVideoPTS) < 0 {
                return
            }
            if lastAudioPTS.isValid && CMTimeCompare(pts, lastAudioPTS) <= 0 {
                return
            }
            if audioInput.append(sampleBuffer) {
                lastAudioPTS = pts
                appendedAudioBuffers += 1
            } else {
                let writerStatus = writer.status
                let detail = writer.error?.localizedDescription ?? "status=\(writerStatus.rawValue)"
                DiagnosticLogger.shared.log(
                    .error,
                    category: "ClipRecorder",
                    "audioInput.append failed | status=\(writerStatus.rawValue) err=\(detail)"
                )
                if writerStatus == .failed {
                    handleRuntimeWriterFailureLocked(detail: detail)
                }
            }

        case .video:
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid, !pts.isIndefinite else { return }

            if assetWriter == nil {
                guard setupAssetWriterLocked(fromFirstVideoBuffer: sampleBuffer) else {
                    return
                }
            }

            guard let writer = assetWriter else { return }
            if !hasStartedSession {
                guard writer.startWriting() else {
                    let detail = writer.error?.localizedDescription ?? "unknown"
                    DiagnosticLogger.shared.log(
                        .error,
                        category: "ClipRecorder",
                        "AVAssetWriter.startWriting failed: \(detail)"
                    )
                    handleRuntimeWriterFailureLocked(detail: detail)
                    return
                }
                writer.startSession(atSourceTime: pts)
                hasStartedSession = true
                firstVideoPTS = pts
            }

            guard writer.status == .writing, let vInput = videoInput else { return }
            if lastVideoPTS.isValid && CMTimeCompare(pts, lastVideoPTS) <= 0 {
                return
            }
            if vInput.isReadyForMoreMediaData {
                if vInput.append(sampleBuffer) {
                    lastVideoPTS = pts
                    appendedVideoFrames += 1
                } else {
                    let writerStatus = writer.status
                    let detail = writer.error?.localizedDescription ?? "status=\(writerStatus.rawValue)"
                    DiagnosticLogger.shared.log(
                        .error,
                        category: "ClipRecorder",
                        "videoInput.append failed | status=\(writerStatus.rawValue) err=\(detail)"
                    )
                    if writerStatus == .failed {
                        handleRuntimeWriterFailureLocked(detail: detail)
                    }
                }
            } else {
                droppedVideoFrames += 1
            }

        case .audioMic:
            break

        @unknown default:
            break
        }
    }

    private func setupAssetWriterLocked(fromFirstVideoBuffer sampleBuffer: CMSampleBuffer) -> Bool {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return false
        }

        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 16, srcHeight > 16 else { return false }

        let targetSize = Self.target720pDimensions(sourceWidth: srcWidth, sourceHeight: srcHeight)
        let orientationTransform = Self.videoTransform(for: sampleBuffer)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.tempClipPrefix)\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: url)

        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            writer.shouldOptimizeForNetworkUse = true

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: targetSize.width,
                AVVideoHeightKey: targetSize.height,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 2_800_000,
                    AVVideoMaxKeyFrameIntervalKey: 60,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            vInput.transform = orientationTransform

            guard writer.canAdd(vInput) else {
                DiagnosticLogger.shared.log(.error, category: "ClipRecorder", "AVAssetWriter cannot add videoInput")
                handleRuntimeWriterFailureLocked(detail: "Tidak dapat menambahkan video input ke writer")
                return false
            }
            writer.add(vInput)

            // Add audioAppInput BEFORE startWriting() using detected format + explicit AVChannelLayoutKey.
            var channelLayout = AudioChannelLayout()
            memset(&channelLayout, 0, MemoryLayout<AudioChannelLayout>.size)
            channelLayout.mChannelLayoutTag = (detectedAudioChannels == 1)
                ? kAudioChannelLayoutTag_Mono
                : kAudioChannelLayoutTag_Stereo
            let channelLayoutData = Data(bytes: &channelLayout, count: MemoryLayout<AudioChannelLayout>.size)
            let audioBitrate = (detectedAudioChannels == 1) ? 64_000 : 128_000

            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: detectedAudioSampleRate,
                AVNumberOfChannelsKey: detectedAudioChannels,
                AVChannelLayoutKey: channelLayoutData,
                AVEncoderBitRateKey: audioBitrate
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if writer.canAdd(aInput) {
                writer.add(aInput)
                self.audioAppInput = aInput
            }

            self.assetWriter = writer
            self.videoInput = vInput
            self.outputURL = url

            DiagnosticLogger.shared.log(
                .info,
                category: "ClipRecorder",
                "Configured AVAssetWriter src=\(srcWidth)x\(srcHeight) -> out=\(targetSize.width)x\(targetSize.height) audio=\(Int(detectedAudioSampleRate))Hz/\(detectedAudioChannels)ch"
            )
            return true
        } catch {
            DiagnosticLogger.shared.log(.error, category: "ClipRecorder", "AVAssetWriter init failed: \(error.localizedDescription)")
            handleRuntimeWriterFailureLocked(detail: error.localizedDescription)
            return false
        }
    }

    private func handleRuntimeWriterFailureLocked(detail: String) {
        stateLock.lock()
        let shouldStop = (state == .recording || state == .starting)
        if shouldStop {
            state = .stopping
        }
        let errorCallback = onRuntimeError
        onRuntimeError = nil
        stateLock.unlock()

        abortAndCleanupWriterObjectsLocked()

        guard shouldStop else { return }
        // stopCapture MUST run outside writerQueue to prevent deadlock with writerQueue.sync sample callbacks.
        DispatchQueue.global(qos: .userInitiated).async {
            RPScreenRecorder.shared().stopCapture { [weak self] _ in
                self?.setState(.idle)
            }
        }
        DispatchQueue.main.async {
            self.invalidateMaxDurationTimer()
            errorCallback?(ClipRecorderError.writerFailed(detail))
        }
    }

    private func finalizeWriterLocked(completion: @escaping (Result<(url: URL, duration: TimeInterval), Error>) -> Void) {
        stateLock.lock()
        let capturedStart = startedAt
        stateLock.unlock()

        let elapsed: TimeInterval
        if firstVideoPTS.isValid && lastVideoPTS.isValid {
            elapsed = max(0, CMTimeGetSeconds(CMTimeSubtract(lastVideoPTS, firstVideoPTS)))
        } else if let capturedStart = capturedStart {
            elapsed = max(0, Date().timeIntervalSince(capturedStart))
        } else {
            elapsed = 0
        }

        let frames = appendedVideoFrames
        let dropped = droppedVideoFrames
        let audioCount = appendedAudioBuffers

        guard hasStartedSession,
              frames > 0,
              let writer = assetWriter,
              let url = outputURL else {
            let writerErr = assetWriter?.error?.localizedDescription
            let writerStatus = assetWriter?.status.rawValue ?? -1
            abortAndCleanupLocked(nextState: .idle)
            DiagnosticLogger.shared.log(
                .warning,
                category: "ClipRecorder",
                "Recording stopped with 0 frames (writerStatus=\(writerStatus) err=\(writerErr ?? "none"))"
            )
            DispatchQueue.main.async {
                let err: Error = writerErr.map { ClipRecorderError.writerFailed($0) } ?? ClipRecorderError.noFramesCaptured
                completion(.failure(err))
            }
            return
        }

        guard writer.status == .writing else {
            let desc = writer.error?.localizedDescription ?? "status=\(writer.status.rawValue)"
            abortAndCleanupLocked(nextState: .idle)
            DiagnosticLogger.shared.log(.error, category: "ClipRecorder", "Writer not in writing state before finalize: \(desc)")
            DispatchQueue.main.async {
                completion(.failure(ClipRecorderError.writerFailed(desc)))
            }
            return
        }

        videoInput?.markAsFinished()
        audioAppInput?.markAsFinished()

        writer.finishWriting { [weak self] in
            guard let self = self else { return }
            self.writerQueue.async {
                let writerStatus = writer.status
                let writerErr = writer.error
                self.resetWriterObjectsLocked()
                self.setState(.idle)

                if writerStatus == .completed, FileManager.default.fileExists(atPath: url.path) {
                    let sizeBytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                    DiagnosticLogger.shared.log(
                        .info,
                        category: "ClipRecorder",
                        String(
                            format: "Clip finished | dur=%.1fs frames=%d dropped=%d audio=%d size=%@",
                            elapsed,
                            frames,
                            dropped,
                            audioCount,
                            AppPreferences.formatByteCount(sizeBytes)
                        )
                    )
                    DispatchQueue.main.async {
                        completion(.success((url: url, duration: elapsed)))
                    }
                } else {
                    try? FileManager.default.removeItem(at: url)
                    let desc = writerErr?.localizedDescription ?? "status=\(writerStatus.rawValue)"
                    DiagnosticLogger.shared.log(.error, category: "ClipRecorder", "finishWriting failed: \(desc)")
                    DispatchQueue.main.async {
                        completion(.failure(ClipRecorderError.writerFailed(desc)))
                    }
                }
            }
        }
    }

    private func abortAndCleanupLocked(nextState: State) {
        abortAndCleanupWriterObjectsLocked()
        setState(nextState)
    }

    private func abortAndCleanupWriterObjectsLocked() {
        if let writer = assetWriter, writer.status == .writing {
            writer.cancelWriting()
        }
        if let url = outputURL {
            try? FileManager.default.removeItem(at: url)
        }
        resetWriterObjectsLocked()
    }

    private func resetWriterObjectsLocked() {
        assetWriter = nil
        videoInput = nil
        audioAppInput = nil
        outputURL = nil
        hasStartedSession = false
        firstVideoPTS = .invalid
        lastVideoPTS = .invalid
        lastAudioPTS = .invalid
        appendedVideoFrames = 0
        droppedVideoFrames = 0
        appendedAudioBuffers = 0
        detectedAudioSampleRate = 44100.0
        detectedAudioChannels = 2
        onRuntimeError = nil
        stateLock.lock()
        startedAt = nil
        stateLock.unlock()
    }

    private func scheduleMaxDurationTimer() {
        invalidateMaxDurationTimer()
        let timer = Timer(timeInterval: Self.maxClipDurationSeconds, repeats: false) { [weak self] _ in
            DiagnosticLogger.shared.log(.info, category: "ClipRecorder", "Reached 3-minute safety limit -> auto-stopping clip")
            self?.onAutoMaxDurationReached?()
        }
        RunLoop.main.add(timer, forMode: .common)
        maxDurationTimer = timer
    }

    private func invalidateMaxDurationTimer() {
        maxDurationTimer?.invalidate()
        maxDurationTimer = nil
    }

    private static func target720pDimensions(sourceWidth: Int, sourceHeight: Int) -> (width: Int, height: Int) {
        let maxLongSide: Double = 1280.0
        let w = Double(sourceWidth)
        let h = Double(sourceHeight)
        let longSide = max(w, h)
        let scale = longSide > maxLongSide ? (maxLongSide / longSide) : 1.0
        // Round to even pixel counts for H.264 encoder compatibility
        let outW = max(2, Int((w * scale / 2.0).rounded()) * 2)
        let outH = max(2, Int((h * scale / 2.0).rounded()) * 2)
        return (outW, outH)
    }

    private static func videoTransform(for sampleBuffer: CMSampleBuffer) -> CGAffineTransform {
        guard let attachment = CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber,
              let cgOrientation = CGImagePropertyOrientation(rawValue: attachment.uint32Value) else {
            return .identity
        }

        switch cgOrientation {
        case .up, .upMirrored:
            return .identity
        case .down, .downMirrored:
            return CGAffineTransform(rotationAngle: .pi)
        case .left, .leftMirrored:
            return CGAffineTransform(rotationAngle: .pi / 2.0)
        case .right, .rightMirrored:
            return CGAffineTransform(rotationAngle: -.pi / 2.0)
        }
    }
}
