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
    private var faceRegion: CGRect?
    private var framesSinceDetection = 0
    private var eyeDistancePixels: Double?
    /// Full face detection is the slow part on older iPads. Between detections, landmarks are
    /// found inside the last face region, which is padded to cover the bounce.
    private static let redetectEvery = 10
    private static let regionPadding = 0.3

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

        let request = VNDetectFaceLandmarksRequest()
        if let region = faceRegion, framesSinceDetection < Self.redetectEvery {
            request.inputFaceObservations = [VNFaceObservation(boundingBox: region)]
            framesSinceDetection += 1
        } else {
            framesSinceDetection = 0
        }

        do {
            try sequenceHandler.perform([request], on: pixelBuffer, orientation: .up)
        } catch {
            faceRegion = nil
            return
        }

        guard let face = request.results?.first,
              let leftEye = face.landmarks?.leftEye,
              let rightEye = face.landmarks?.rightEye else {
            faceRegion = nil
            recordFrame(now: now, captureTime: captureTime, sample: nil)
            return
        }

        if framesSinceDetection == 0 {
            faceRegion = Self.padded(face.boundingBox)
        }

        // Vision image coordinates: origin bottom-left, y up.
        let size = CGSize(width: width, height: height)
        let l = Self.centroid(leftEye.pointsInImage(imageSize: size))
        let r = Self.centroid(rightEye.pointsInImage(imageSize: size))
        let mid = CGPoint(x: (l.x + r.x) / 2, y: (l.y + r.y) / 2)
        let eyeDistance = Double(hypot(l.x - r.x, l.y - r.y))
        guard eyeDistance > 4 else {
            recordFrame(now: now, captureTime: captureTime, sample: nil)
            return
        }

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

    private static func centroid(_ points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let n = CGFloat(points.count)
        return CGPoint(x: sum.x / n, y: sum.y / n)
    }

    private static func padded(_ box: CGRect) -> CGRect {
        box.insetBy(dx: -box.width * regionPadding, dy: -box.height * regionPadding)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}
