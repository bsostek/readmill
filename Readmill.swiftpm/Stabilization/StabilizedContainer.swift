import QuartzCore
import SwiftUI
import UIKit

/// Ring buffer of recent head bounce vs page motion, for the tuning graph.
final class TraceBuffer {
    static let capacity = 240
    private(set) var measured = [Double](repeating: 0, count: capacity)
    private(set) var applied = [Double](repeating: 0, count: capacity)
    private(set) var head = 0

    func push(measured m: Double, applied a: Double) {
        measured[head] = m
        applied[head] = a
        head = (head + 1) % Self.capacity
    }
}

/// Hosts SwiftUI content and moves it every display frame to cancel head bounce.
///
/// This uses UIKit and CADisplayLink rather than a SwiftUI animation so that:
/// - the prediction is made for `targetTimestamp`, the moment the frame will actually appear;
/// - moving the page only changes a layer transform, with no SwiftUI re-render per frame.
struct StabilizedContainer: UIViewControllerRepresentable {
    let tracker: FaceTracker
    let settings: AppSettings
    let trace: TraceBuffer
    /// Passed separately so SwiftUI calls `updateUIViewController` when it changes.
    let pageScale: Double
    let content: AnyView

    func makeUIViewController(context: Context) -> StabilizedViewController {
        StabilizedViewController(tracker: tracker, settings: settings, trace: trace, content: content)
    }

    func updateUIViewController(_ controller: StabilizedViewController, context: Context) {
        controller.hosting.rootView = content
        controller.pageScale = pageScale
    }
}

final class StabilizedViewController: UIViewController {
    let hosting: UIHostingController<AnyView>
    private let tracker: FaceTracker
    private let settings: AppSettings
    private let trace: TraceBuffer
    private var displayLink: CADisplayLink?
    private var offset = CGPoint.zero

    /// iPad (non-mini) screens are 132 points per inch.
    static let pointsPerMetre = 132.0 / 0.0254

    var pageScale: Double = 0.78 {
        didSet { if pageScale != oldValue { view.setNeedsLayout() } }
    }

    init(tracker: FaceTracker, settings: AppSettings, trace: TraceBuffer, content: AnyView) {
        self.tracker = tracker
        self.settings = settings
        self.trace = trace
        self.hosting = UIHostingController(rootView: content)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)
        hosting.view.backgroundColor = .clear
        // The page moves by transform; without this its content would also get safe-area
        // insets that change with orientation and fight the page layout.
        hosting.safeAreaRegions = []
        hosting.view.layer.cornerRadius = 14
        hosting.view.layer.cornerCurve = .continuous
        hosting.view.clipsToBounds = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Set bounds and center, never frame: frame is undefined while a transform is applied.
        let size = CGSize(width: view.bounds.width * pageScale, height: view.bounds.height * pageScale)
        hosting.view.bounds = CGRect(origin: .zero, size: size)
        hosting.view.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        let v = settings.values
        let when = link.targetTimestamp + v.lookAheadMS / 1000
        let ppm = Self.pointsPerMetre

        var target = CGPoint.zero
        if let d = tracker.predictedDisplacement(at: when, useRhythm: v.rhythmPrediction) {
            // Move the page with the head: head right → page right, head up → page up
            // (screen y points down).
            target.x = d.x * v.horizontalGain * ppm * (v.invertHorizontal ? -1 : 1)
            target.y = -d.y * v.verticalGain * ppm * (v.invertVertical ? -1 : 1)
            offset = target
        } else {
            // Tracking lost: ease back to centre instead of jumping.
            offset = CGPoint(x: offset.x * 0.85, y: offset.y * 0.85)
        }

        let marginX = (view.bounds.width - hosting.view.bounds.width) / 2
        let marginY = (view.bounds.height - hosting.view.bounds.height) / 2
        let shown = CGPoint(x: Self.softClamp(offset.x, limit: marginX),
                            y: Self.softClamp(offset.y, limit: marginY))
        hosting.view.transform = CGAffineTransform(translationX: shown.x, y: shown.y)

        // Trace in "metres of head bounce, up = positive" for both lines.
        let scale = v.verticalGain * ppm * (v.invertVertical ? -1 : 1)
        trace.push(measured: tracker.currentVerticalBounce,
                   applied: scale == 0 ? 0 : -Double(shown.y) / scale)
    }

    /// Smoothly limits motion to the available margin instead of hitting a hard edge.
    private static func softClamp(_ value: CGFloat, limit: CGFloat) -> CGFloat {
        guard limit > 0 else { return 0 }
        return limit * tanh(value / limit)
    }
}
