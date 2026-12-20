import Foundation
import Observation
import UIKit

/// The open book: its text, its pages at the current size, and the reading position.
///
/// The position is stored as a character offset rather than a page number, so it survives
/// changes of font size, page size or orientation.
@Observable
final class ReaderModel {
    private(set) var title: String
    private(set) var attributed = NSAttributedString()
    private(set) var pages: [NSRange] = []
    private(set) var pageIndex = 0
    /// Changes whenever a different book is opened.
    private(set) var textVersion = 0

    private var text: String
    private var anchor: Int
    private var layoutKey: String?
    private var pendingKey: String?

    private static let anchorKey = "reader.anchor"
    private static let titleKey = "reader.title"
    private static var bookURL: URL {
        URL.documentsDirectory.appending(path: "current-book.txt")
    }

    init() {
        if let saved = try? String(contentsOf: Self.bookURL, encoding: .utf8), !saved.isEmpty {
            text = saved
            title = UserDefaults.standard.string(forKey: Self.titleKey) ?? "Book"
            anchor = UserDefaults.standard.integer(forKey: Self.anchorKey)
        } else {
            text = Paginator.normalize(Self.sampleText)
            title = "How to tune"
            anchor = 0
        }
    }

    var currentPage: NSAttributedString? {
        guard pages.indices.contains(pageIndex), attributed.length > 0 else { return nil }
        let range = pages[pageIndex]
        guard NSMaxRange(range) <= attributed.length else { return nil }
        return attributed.attributedSubstring(from: range)
    }

    var pageLabel: String {
        pages.isEmpty ? "" : "\(pageIndex + 1) / \(pages.count)"
    }

    func open(rawText: String, title: String) {
        text = Paginator.normalize(rawText)
        self.title = title
        anchor = 0
        textVersion += 1
        try? text.write(to: Self.bookURL, atomically: true, encoding: .utf8)
        UserDefaults.standard.set(title, forKey: Self.titleKey)
        UserDefaults.standard.set(0, forKey: Self.anchorKey)
    }

    func turn(by delta: Int) {
        guard !pages.isEmpty else { return }
        pageIndex = min(max(pageIndex + delta, 0), pages.count - 1)
        anchor = pages[pageIndex].location
        UserDefaults.standard.set(anchor, forKey: Self.anchorKey)
    }

    @MainActor
    func paginate(textSize: CGSize, fontSize: Double) async {
        let key = "\(textVersion)|\(Int(textSize.width))x\(Int(textSize.height))|\(fontSize)"
        guard key != layoutKey else { return }
        pendingKey = key

        let styled = NSAttributedString(string: text, attributes: PageLayout.attributes(fontSize: fontSize))
        let box = UncheckedBox(styled)
        // A detached task isn't cancelled with its parent, so pass cancellation on: when the
        // page size changes mid-layout, SwiftUI cancels this `.task` and the old layout stops.
        let work = Task.detached(priority: .userInitiated) {
            Paginator.pageRanges(of: box.value, textSize: textSize)
        }
        let ranges = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }

        // A newer layout may have started while this one ran.
        guard key == pendingKey, !ranges.isEmpty else { return }
        layoutKey = key
        attributed = styled
        pages = ranges
        pageIndex = ranges.lastIndex(where: { $0.location <= anchor }) ?? 0
    }

    private static let sampleText = """
    Start walking slowly with the vertical gain around 0.8. Read this and notice whether the words feel steadier or whether they swim. If they swim the same way your head moves, the gain is too high.

    Open the settings and watch the graph. Grey is your head bouncing with each step. Orange is the page. When orange lines up with grey, the page is cancelling your bounce in time. If orange trails behind, raise the look-ahead.

    Your eyes already steady your gaze on their own, using a reflex driven by your inner ear. Full compensation can fight that reflex, which is why the best setting is often below 1.0, and why it can differ between walking and running.

    Speed up gradually. At a running pace your head bounces two and a half to three times a second, and this iPad's camera sees your face fifteen to thirty times a second. Rhythm prediction locks onto the beat of your steps and works out where your head will be when the next frame reaches the screen, instead of reacting to where it was.

    If the page moves the wrong way, use the flip switches.

    When it feels right, open a plain-text book from the settings. Free public-domain books in .txt format are available from Project Gutenberg. You can also open a video saved on the iPad.

    Tap the right side of the page to turn forward and the left third to turn back.
    """
}

/// Moves an immutable Foundation object into a detached task.
private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
