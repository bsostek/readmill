import SwiftUI
import UIKit

struct ReaderView: View {
    let model: ReaderModel
    let fontSize: Double

    var body: some View {
        GeometryReader { geo in
            let textSize = PageLayout.textSize(for: geo.size)
            ZStack(alignment: .topLeading) {
                Color(white: 0.09)

                if let page = model.currentPage {
                    PageTextView(text: page)
                        .frame(width: textSize.width, height: textSize.height)
                        .padding(.leading, PageLayout.horizontalInset)
                        .padding(.top, PageLayout.topInset)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                Text(model.pageLabel)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { point in
                model.turn(by: point.x < geo.size.width / 3 ? -1 : 1)
            }
            .task(id: PaginationKey(width: textSize.width, height: textSize.height,
                                    fontSize: fontSize, textVersion: model.textVersion)) {
                await model.paginate(textSize: textSize, fontSize: fontSize)
            }
        }
    }

    private struct PaginationKey: Hashable {
        var width: CGFloat
        var height: CGFloat
        var fontSize: Double
        var textVersion: Int
    }
}

/// Displays one page with TextKit 1, matching `Paginator` exactly.
struct PageTextView: UIViewRepresentable {
    let text: NSAttributedString

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = true          // fills its frame instead of sizing to its text
        view.isUserInteractionEnabled = false // taps go to the SwiftUI page-turn gesture
        view.showsVerticalScrollIndicator = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.attributedText != text {
            view.attributedText = text
            view.contentOffset = .zero
        }
    }
}
