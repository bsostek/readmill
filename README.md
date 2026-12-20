# Readmill

An iPad app that keeps a book page or video steady relative to your eyes while you walk or run
on a treadmill. The front camera tracks your eyes, and the page moves with your head's bounce.

Built as a Swift Playgrounds app package (`Readmill.swiftpm`), so it can be built and run on the
iPad itself without a Mac. It also opens in Xcode.

Status: v0.1. **Not yet compiled.** It was written and reviewed without an Apple toolchain, so
expect to fix a few compile errors on the first build.

## Running it on iPad

1. Install **Swift Playgrounds** from the App Store.
2. On the iPad, open this repo on GitHub in Safari → **Code → Download ZIP**. In Files, tap the
   zip to unzip it, then open the folder and tap `Readmill.swiftpm` to open it in Swift Playgrounds.
3. Tap Run. Allow camera access.
4. Prop the iPad on the treadmill console with your face centred in the front camera.

## How it works

```
Front camera (AVCaptureSession, fastest format up to 60 fps)
  → Vision face landmarks → eye centres in pixels
  → metres, using eye spacing (~63 mm) as the scale
  → HeadMotionModel: remove slow drift → oscillator filter → step-rhythm lock
  → predict head position at the moment the next frame appears (CADisplayLink.targetTimestamp)
  → move the page by gain × predicted bounce (layer transform only, no re-render)
```

The key points are:

- **Timing:** Camera frames carry their true capture time on the host clock, and the display
  link says exactly when the next frame will appear. The prediction horizon is the full delay
  between them, which is often 60–100 ms on older iPads.
- **Rhythm lock:** Head bounce repeats every step (side-to-side sway every two steps). Once the
  rhythm is known, the filter models the motion as an oscillator. A plain constant-velocity
  filter lags so much at running cadence that it does *worse* than no compensation, so
  compensation stays off until the rhythm locks (about two steps).
- **Gain:** Below 1.0 may feel better, because the eyes' own reflexes already cancel part of the
  motion. It's a tuning setting.

`Research/predictor_sim.py` simulates the filter against a bounce seen by a slow, delayed camera.
At 168 steps/min with a 20 fps camera and 70 ms delay, it cuts the RMS error from 21 mm (no
compensation) to about 2.3 mm. Real head motion isn't a pure sine, so expect less on device.
Keep it in step with any change to `HeadMotionModel.swift`.

## Files

| Path | What it does |
| --- | --- |
| `Readmill.swiftpm/Package.swift` | Playgrounds app manifest (camera permission, orientations) |
| `Readmill.swiftpm/App/ReadmillApp.swift` | Entry point |
| `Readmill.swiftpm/App/AppSettings.swift` | Tunable settings, saved to UserDefaults |
| `Readmill.swiftpm/Motion/HeadMotionModel.swift` | Filtering, rhythm estimation, prediction (pure Swift, no UIKit) |
| `Readmill.swiftpm/Tracking/FaceTracker.swift` | Camera, Vision, thread-safe access to the model |
| `Readmill.swiftpm/Stabilization/StabilizedContainer.swift` | Display-link driven page movement, debug trace |
| `Readmill.swiftpm/Reader/` | TextKit pagination of .txt books, reading position |
| `Readmill.swiftpm/Views/` | Main screen, settings sheet with live graph, status readout |
| `Research/predictor_sim.py` | Python model of the filter |

## Known gaps / next steps

- Compile and test on device. Check direction of movement in portrait and both landscapes.
- EPUB support.
- Unit-testable seams for `HeadMotionModel` (Playgrounds has no test target).
- Optional: AirPods head tracking (`CMHeadphoneMotionManager`) as a lower-latency second sensor.
