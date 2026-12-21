@preconcurrency import AVFoundation
import QuartzCore
import Vision
import os

struct TrackerStats: Sendable {
    var framesPerSecond: Double
    var faceVisible: Bool
    var stepsPerMinute: Double?
    var bounceCentimetres: Double
    /// Capture-to-processed delay of the latest frame.
    var processingLatencyMS: Double
}

/// Runs the front camera, finds the eyes with Vision and feeds head positions into a
/// `HeadMotionModel`. Camera work happens on a private queue; the main thread reads predictions
/// through a lock, so the display link never waits on Vision.
final class FaceTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum State: Equatable {
        case idle, running, denied, unavailable
    }

    private struct Shared: Sendable {
        var model = HeadMotionModel()
        var smoothing = 0.4
        var framesPerSecond = 0.0
        var lastFrameTime: TimeInterval = 0
        var lastFaceTime: TimeInterval = 0
        var latency: TimeInterval = 0
    }

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "FaceTracker", qos: .userInteractive)
    private let shared = OSAllocatedUnfairLock(initialState: Shared())

    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var isConfigured = false

    // Vision state, touched only on `queue`.
    private let sequenceHandler = VNSequenceRequestHandler()
    /// Face box (normalised image coordinates) that landmarks are fitted in. Its size comes
    /// from the last full detection; between detections it is re-centred on the eyes.
    private var faceRegion: CGRect?
    /// Eye midpoint minus box centre at the last detection, so re-centring keeps the box in
    /// the same place relative to the face.
    private var eyeOffsetInBox: CGVector?
    /// Image size of the last frame; it changes when the camera image rotates.
    private var lastImageSize: CGSize = .zero
    private var framesSinceDetection = 0
    private var eyeDistancePixels: Double?
    /// Full face detection is the slow part on older iPads, so it runs about once a second.
    /// Landmarks are always fitted inside a box given to Vision, never one it picks itself:
    /// fits in differently sized boxes disagree by a few millimetres, and a jump on every
    /// re-detection looked like a step rhythm.
    private static let redetectEvery = 30

    var smoothing: Double {
        get { shared.withLock { $0.smoothing } }
        set { shared.withLock { $0.smoothing = newValue } }
    }

    // MARK: Lifecycle

    func start() async -> State {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return .denied }
        default:
            return .denied
        }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            return .unavailable
        }
        // `.task` can run again if the view reappears; the session only needs configuring once.
        if !isConfigured {
            do {
                try configure(device)
                isConfigured = true
            } catch {
                return .unavailable
            }
        }
        // `self` is Sendable (it guards its own state), so capture it rather than the session.
        queue.async { self.session.startRunning() }
        return .running
    }

    func stop() {
        queue.async { self.session.stopRunning() }
    }

    private func configure(_ device: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .inputPriority
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CocoaError(.featureUnsupported) }
        session.addInput(input)

        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CocoaError(.featureUnsupported) }
        session.addOutput(output)

        // Frame rate matters far more than resolution here: pick the fastest small format.
        if let best = Self.fastestSmallFormat(of: device) {
            let (format, fps) = best
            try device.lockForConfiguration()
            device.activeFormat = format
            // Round down so the duration is never shorter than the format allows
            // (a range's max is often 30.000030 or 59.94).
            let duration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded(.down)))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
        }

        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }

        // Keep frames upright whatever way the iPad is turned, so image "up" is always real up.
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator
        applyRotation()
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, _ in
            self?.applyRotation()
        }
    }

    private func applyRotation() {
        guard let coordinator = rotationCoordinator,
              let connection = output.connection(with: .video) else { return }
        let angle = coordinator.videoRotationAngleForHorizonLevelCapture
        if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
            connection.videoRotationAngle = angle
            shared.withLock { $0.model.reset() }
        }
    }

    private static func fastestSmallFormat(of device: AVCaptureDevice) -> (AVCaptureDevice.Format, Double)? {
        var best: (format: AVCaptureDevice.Format, fps: Double, area: Int32)?
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width >= 480, dims.width <= 1280 else { continue }
            let fps = min(60, format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
            guard fps >= 1 else { continue }
            let area = dims.width * dims.height
            if let current = best, fps < current.fps || (fps == current.fps && area >= current.area) {
                continue
            }
            best = (format: format, fps: fps, area: area)
        }
        return best.map { ($0.format, $0.fps) }
    }

    // MARK: Reading (main thread)

    func predictedDisplacement(at time: TimeInterval, useRhythm: Bool) -> SIMD2<Double>? {
        shared.withLock { $0.model.predictedDisplacement(at: time, useRhythm: useRhythm) }
    }

    /// Latest filtered vertical bounce in metres (for the debug trace).
    var currentVerticalBounce: Double {
        shared.withLock { $0.model.y.position }
    }

    func stats(now: TimeInterval) -> TrackerStats {
        shared.withLock { s in
            TrackerStats(
                framesPerSecond: s.framesPerSecond,
                faceVisible: now - s.lastFaceTime < 0.4,
                stepsPerMinute: s.model.rhythm.stepsPerMinute(at: now),
                bounceCentimetres: s.model.rhythm.peakToPeak * 100,
                processingLatencyMS: s.latency * 1000
            )
        }
    }

    // MARK: Camera frames (tracker queue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Presentation timestamps of camera frames are on the host clock, so they line up with
        // CACurrentMediaTime() and the display link. This is the true capture time, which lets
        // the predictor make up for the whole camera + Vision delay.
        let now = CACurrentMediaTime()
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let captureTime = (pts.isFinite && abs(now - pts) < 1) ? pts : now - 0.03

        let width = Double(CVPixelBufferGetWidth(pixelBuffer))
        let height = Double(CVPixelBufferGetHeight(pixelBuffer))

        let size = CGSize(width: width, height: height)
        if size != lastImageSize {
            // The image rotated, so the old box is in the wrong place.
            lastImageSize = size
            faceRegion = nil
        }

        if faceRegion == nil || framesSinceDetection >= Self.redetectEvery {
            let detect = VNDetectFaceRectanglesRequest()
            try? sequenceHandler.perform([detect], on: pixelBuffer, orientation: .up)
            if let box = detect.results?.first?.boundingBox {
                // Keep the current centre (which follows the eyes) and take only the new size,
                // so a re-detection doesn't shift the fit.
                if let current = faceRegion {
                    faceRegion = CGRect(x: current.midX - box.width / 2, y: current.midY - box.height / 2,
                                        width: box.width, height: box.height)
                } else {
                    faceRegion = box
                    eyeOffsetInBox = nil
                }
                framesSinceDetection = 0
            } else {
                faceRegion = nil
            }
        }
        guard let region = faceRegion else {
            recordFrame(now: now, captureTime: captureTime, sample: nil)
            return
        }
        framesSinceDetection += 1

        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = [VNFaceObservation(boundingBox: region)]
        do {
            try sequenceHandler.perform([request], on: pixelBuffer, orientation: .up)
        } catch {
            faceRegion = nil
            recordFrame(now: now, captureTime: captureTime, sample: nil)
            return
        }

        guard let face = request.results?.first,
              let leftEye = face.landmarks?.leftEye,
              let rightEye = face.landmarks?.rightEye else {
            faceRegion = nil
            recordFrame(now: now, captureTime: captureTime, sample: nil)
            return
        }

        // Vision image coordinates: origin bottom-left, y up.
        // Each eye's position is the midpoint of its two corners. Corners stay put when the
        // eyelid moves, whereas the centroid of the eye outline drops on every blink.
        guard let l = Self.cornerMidpoint(leftEye.pointsInImage(imageSize: size)),
              let r = Self.cornerMidpoint(rightEye.pointsInImage(imageSize: size)) else {
            recordFrame(now: now, captureTime: captureTime, sample: nil)
            return
        }
        let mid = CGPoint(x: (l.x + r.x) / 2, y: (l.y + r.y) / 2)
        let eyeDistance = Double(hypot(l.x - r.x, l.y - r.y))
        guard eyeDistance > 4 else {
            recordFrame(now: now, captureTime: captureTime, sample: nil)
            return
        }

        // Re-centre the box on the eyes for the next frame.
        let midNormalised = CGPoint(x: mid.x / width, y: mid.y / height)
        let offset = eyeOffsetInBox
            ?? CGVector(dx: midNormalised.x - region.midX, dy: midNormalised.y - region.midY)
        eyeOffsetInBox = offset
        faceRegion = CGRect(x: midNormalised.x - offset.dx - region.width / 2,
                            y: midNormalised.y - offset.dy - region.height / 2,
                            width: region.width, height: region.height)

        // Eye spacing gives the scale (metres per pixel) without knowing the lens or distance.
        // It is smoothed heavily so blinks and noise don't rescale the motion.
        let smoothedDistance = eyeDistancePixels.map { $0 + (eyeDistance - $0) * 0.05 } ?? eyeDistance
        eyeDistancePixels = smoothedDistance
        let metresPerPixel = HeadMotionModel.interpupillaryDistance / smoothedDistance

        // The front camera image is not mirrored, so the user's right is image left.
        let sample = HeadSample(
            time: captureTime,
            x: -(Double(mid.x) - width / 2) * metresPerPixel,
            y: (Double(mid.y) - height / 2) * metresPerPixel
        )
        recordFrame(now: now, captureTime: captureTime, sample: sample)
    }

    private func recordFrame(now: TimeInterval, captureTime: TimeInterval, sample: HeadSample?) {
        shared.withLock { s in
            if s.lastFrameTime > 0 {
                let dt = now - s.lastFrameTime
                if dt > 0 {
                    s.framesPerSecond = s.framesPerSecond == 0 ? 1 / dt : 0.9 * s.framesPerSecond + 0.1 / dt
                }
            }
            s.lastFrameTime = now
            // Measured after Vision has run, so it shows the full delay the predictor covers.
            s.latency = CACurrentMediaTime() - captureTime
            if let sample {
                s.model.ingest(sample, smoothing: s.smoothing)
                s.lastFaceTime = now
            }
        }
    }

    /// Midpoint of the leftmost and rightmost points of an eye outline (its two corners).
    private static func cornerMidpoint(_ points: [CGPoint]) -> CGPoint? {
        guard let left = points.min(by: { $0.x < $1.x }),
              let right = points.max(by: { $0.x < $1.x }) else { return nil }
        return CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
    }
}
