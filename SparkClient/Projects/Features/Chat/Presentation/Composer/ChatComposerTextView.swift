import SwiftUI
import UIKit

/// The two composer styles share one text-input bridge. Layout is invalidated
/// for text, usable width and Dynamic Type, never for incoming reply tokens.
struct ChatComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let minimumHeight: CGFloat
    let maximumHeight: CGFloat
    var textInset: CGFloat = 0
    var onScrollThresholdChange: ((Bool) -> Void)?

    final class Editor: UITextView {
        weak var coordinator: Coordinator?

        override func layoutSubviews() {
            super.layoutSubviews()
            coordinator?.measure(self)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Editor {
        let editor = Editor()
        editor.coordinator = context.coordinator
        editor.delegate = context.coordinator
        editor.backgroundColor = .clear
        editor.isScrollEnabled = false
        editor.font = UIFont.preferredFont(forTextStyle: .body)
        editor.adjustsFontForContentSizeCategory = true
        editor.textContainerInset = UIEdgeInsets(top: textInset, left: 0, bottom: textInset, right: 0)
        editor.textContainer.lineFragmentPadding = 0
        if textInset > 0 { editor.textContainer.lineBreakMode = .byCharWrapping }
        editor.setContentHuggingPriority(.defaultLow, for: .horizontal)
        editor.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return editor
    }

    func updateUIView(_ editor: Editor, context: Context) {
        context.coordinator.parent = self
        guard editor.markedTextRange == nil else { return }
        if editor.text != text {
            editor.text = text
            context.coordinator.measure(editor, force: true)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ChatComposerTextView
        private var lastWidth: CGFloat = 0
        private var lastFontSize: CGFloat = 0
        private var revision = 0
        private var scrolling = false

        init(_ parent: ChatComposerTextView) { self.parent = parent }

        func textViewDidChange(_ editor: UITextView) {
            parent.text = editor.text
            measure(editor, force: true)
        }

        func measure(_ editor: UITextView, force: Bool = false) {
            let width = editor.bounds.width
            let size = editor.font?.pointSize ?? 0
            guard width > 0, force || width != lastWidth || size != lastFontSize else { return }
            lastWidth = width
            lastFontSize = size
            let fit = editor.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            let height = min(max(fit, parent.minimumHeight), parent.maximumHeight)
            let scroll = fit > parent.maximumHeight
            revision &+= 1
            let expected = revision
            guard abs(parent.measuredHeight - height) > 0.5 || scrolling != scroll else { return }
            DispatchQueue.main.async { [weak self, weak editor] in
                guard let self, let editor, revision == expected else { return }
                if scrolling != scroll {
                    scrolling = scroll
                    editor.isScrollEnabled = scroll
                    if !scroll { editor.setContentOffset(.zero, animated: false) }
                    parent.onScrollThresholdChange?(scroll)
                }
                if abs(parent.measuredHeight - height) > 0.5 { parent.measuredHeight = height }
            }
        }
    }
}
