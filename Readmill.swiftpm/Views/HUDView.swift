import QuartzCore
import SwiftUI

/// Small readout of tracking health, refreshed four times a second.
struct HUDView: View {
    let tracker: FaceTracker
    let state: FaceTracker.State

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            Text(message)
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.4), in: Capsule())
        }
        .allowsHitTesting(false)
    }

    private var message: String {
        switch state {
        case .idle:
            return "Starting camera…"
        case .denied:
            return "Camera access is off. Turn it on in Settings → Privacy & Security → Camera."
        case .unavailable:
            return "Front camera unavailable."
        case .running:
            let s = tracker.stats(now: CACurrentMediaTime())
            guard s.faceVisible else { return "No face found. Centre yourself in the camera." }
            let spm = s.stepsPerMinute.map { String(Int($0.rounded())) } ?? "–"
            return "\(Int(s.framesPerSecond.rounded())) fps · \(Int(s.processingLatencyMS.rounded())) ms · \(spm) steps/min · bounce \(String(format: "%.1f", s.bounceCentimetres)) cm"
        }
    }
}
