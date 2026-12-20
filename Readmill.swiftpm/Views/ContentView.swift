import AVKit
import SwiftUI
import UIKit

enum ContentMode {
    case text, video
}

struct ContentView: View {
    @State private var settings = AppSettings()
    @State private var reader = ReaderModel()
    @State private var tracker = FaceTracker()
    @State private var trace = TraceBuffer()
    @State private var trackerState: FaceTracker.State = .idle
    @State private var mode: ContentMode = .text
    @State private var player: AVPlayer?
    @State private var showSettings = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            StabilizedContainer(
                tracker: tracker,
                settings: settings,
                trace: trace,
                pageScale: settings.values.pageScale,
                content: AnyView(page.environment(\.colorScheme, .dark))
            )
            .ignoresSafeArea()

            VStack {
                HStack(alignment: .top) {
                    if settings.values.showHUD {
                        HUDView(tracker: tracker, state: trackerState)
                    }
                    Spacer()
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.title2)
                            .frame(width: 48, height: 48)
                            .background(.white.opacity(0.08), in: Circle())
                    }
                    .accessibilityLabel("Settings")
                }
                Spacer()
            }
            .padding()
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) {
            SettingsView(
                settings: settings,
                trace: trace,
                onOpenBook: { text, title in
                    reader.open(rawText: text, title: title)
                    player?.pause()
                    mode = .text
                },
                onOpenVideo: { url in
                    player = AVPlayer(url: url)
                    mode = .video
                    player?.play()
                },
                onShowText: {
                    player?.pause()
                    mode = .text
                }
            )
        }
        .task {
            tracker.smoothing = settings.values.smoothing
            trackerState = await tracker.start()
        }
        .onChange(of: settings.values.smoothing) { _, newValue in
            tracker.smoothing = newValue
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    @ViewBuilder
    private var page: some View {
        switch mode {
        case .text:
            ReaderView(model: reader, fontSize: settings.values.fontSize)
        case .video:
            if let player {
                VideoPlayer(player: player)
                    .background(.black)
            }
        }
    }
}
