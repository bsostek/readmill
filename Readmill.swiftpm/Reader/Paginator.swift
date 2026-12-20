import UIKit

/// Shared page geometry and text style. Pagination and display must use exactly the same
/// values, or pages would overflow or leave gaps.
enum PageLayout {
    static let horizontalInset: CGFloat = 34
    static let topInset: CGFloat = 28
    static let bottomInset: CGFloat = 40   // room for the page number

    static func textSize(for pageSize: CGSize) -> CGSize {
        CGSize(width: max(80, pageSize.width - 2 * horizontalInset),
               height: max(80, pageSize.height - topInset - bottomInset))
    }

    static func attributes(fontSize: Double) -> [NSAttributedString.Key: Any] {
        let font = UIFont(name: "Georgia", size: fontSize) ?? .systemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = fontSize * 0.3
        paragraph.paragraphSpacing = fontSize * 0.6
        paragraph.hyphenationFactor = 0.3
        return [
            .font: font,
            .paragraphStyle: paragraph,
            .foregroundColor: UIColor(white: 0.92, alpha: 1)
        ]
    }
}

/// Splits text into pages with TextKit 1 (the same engine `PageTextView` renders with).
enum Paginator {
    /// Character ranges of each page. Runs off the main thread; checks for cancellation.
    static func pageRanges(of text: NSAttributedString, textSize: CGSize) -> [NSRange] {
        guard text.length > 0 else { return [NSRange(location: 0, length: 0)] }
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)

        var ranges: [NSRange] = []
        while ranges.count < 50_000 {
            if Task.isCancelled { return [] }
            let container = NSTextContainer(size: textSize)
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let glyphs = layout.glyphRange(for: container)
            guard glyphs.length > 0 else { break }
            ranges.append(layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
            if NSMaxRange(glyphs) >= layout.numberOfGlyphs { break }
        }
        return ranges.isEmpty ? [NSRange(location: 0, length: text.length)] : ranges
    }

    /// Plain-text books (for example from Project Gutenberg) are hard-wrapped at ~70 columns.
    /// Rejoin lines within each paragraph so text reflows to the page.
    static func normalize(_ raw: String) -> String {
        let unixNewlines = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // Paragraphs are separated by a blank line (which may contain stray spaces).
        let paragraphBreak = try! Regex("\\n[ \\t]*\\n")
        return unixNewlines
            .split(separator: paragraphBreak)
            .map { $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}
