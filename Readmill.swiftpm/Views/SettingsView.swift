import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let trace: TraceBuffer
    let onOpenBook: (_ text: String, _ title: String) -> Void
    let onOpenVideo: (URL) -> Void
    let onShowText: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var importKind: ImportKind?
    @State private var importError: String?

    enum ImportKind {
        case book, video
        var types: [UTType] {
            switch self {
            case .book: [.plainText]
            case .video: [.movie]
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TraceGraph(trace: trace)
                        .frame(height: 100)
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                } header: {
                    Text("Head bounce vs page")
                } footer: {
                    Text("Grey is your measured head bounce, orange is how far the page moved. Orange should sit on top of grey. If it trails behind, raise the look-ahead; if it's bigger, lower the gain.")
                }

                Section("Stabilization") {
                    slider("Vertical gain", value: $settings.values.verticalGain, in: 0...1.5, format: "%.2f")
                    slider("Sideways gain", value: $settings.values.horizontalGain, in: 0...1.5, format: "%.2f")
                    slider("Extra look-ahead", value: $settings.values.lookAheadMS, in: -50...100, format: "%.0f ms")
                    slider("Smoothing", value: $settings.values.smoothing, in: 0...0.9, format: "%.2f")
                    slider("Page size", value: $settings.values.pageScale, in: 0.55...0.95, format: "%.2f")
                    Toggle("Rhythm prediction (recommended)", isOn: $settings.values.rhythmPrediction)
                    Toggle("Flip vertical direction", isOn: $settings.values.invertVertical)
                    Toggle("Flip sideways direction", isOn: $settings.values.invertHorizontal)
                }

                Section("Content") {
                    slider("Text size", value: $settings.values.fontSize, in: 18...48, format: "%.0f pt")
                    Button("Open a .txt book…") { importKind = .book }
                    Button("Open a video…") { importKind = .video }
                    Button("Back to the book") {
                        onShowText()
                        dismiss()
                    }
                    Toggle("Show status readout", isOn: $settings.values.showHUD)
                }

                Section {
                    Button("Reset all settings", role: .destructive) { settings.reset() }
                }
            }
            .navigationTitle("Readmill")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: Binding(get: { importKind != nil }, set: { if !$0 { importKind = nil } }),
                allowedContentTypes: importKind?.types ?? [.item]
            ) { result in
                let kind = importKind
                importKind = nil
                handleImport(result, kind: kind)
            }
            .alert("Couldn't open that file", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
        }
    }

    private func slider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }

    private func handleImport(_ result: Result<URL, Error>, kind: ImportKind?) {
        guard let kind else { return }
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            switch kind {
            case .book:
                let data = try Data(contentsOf: url)
                let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .windowsCP1252)
                    ?? String(decoding: data, as: UTF8.self)
                onOpenBook(text, url.deletingPathExtension().lastPathComponent)
            case .video:
                // The picked file is only readable while the security scope is open,
                // so play a private copy.
                let copy = URL.temporaryDirectory.appending(path: "video-\(UUID().uuidString).\(url.pathExtension)")
                try FileManager.default.copyItem(at: url, to: copy)
                onOpenVideo(copy)
            }
            dismiss()
        } catch {
            importError = error.localizedDescription
        }
    }
}

/// Live graph of the last few seconds of head bounce (grey) and page motion (orange).
struct TraceGraph: View {
    let trace: TraceBuffer
    /// Full height of the graph is ±5 cm.
    private let range = 0.05

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { timeline in
            Canvas { context, size in
                // Reading the date makes each timeline tick a new drawing, since `trace`
                // itself is not observable.
                _ = timeline.date
                var mid = Path()
                mid.move(to: CGPoint(x: 0, y: size.height / 2))
                mid.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                context.stroke(mid, with: .color(.white.opacity(0.15)), lineWidth: 1)

                context.stroke(path(trace.measured, size: size), with: .color(.gray), lineWidth: 2)
                context.stroke(path(trace.applied, size: size), with: .color(.orange), lineWidth: 2)
            }
        }
        .background(Color(white: 0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private func path(_ values: [Double], size: CGSize) -> Path {
        let n = TraceBuffer.capacity
        let start = trace.head
        var p = Path()
        for i in 0..<n {
            let v = values[(start + i) % n]
            let x = size.width * Double(i) / Double(n - 1)
            let y = size.height / 2 - size.height / 2 * min(max(v / range, -1), 1)
            if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
        }
        return p
    }
}
