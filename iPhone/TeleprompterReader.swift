import SwiftUI

struct TeleprompterReader: UIViewRepresentable {
    static let textTopInset: CGFloat = 18

    let script: String
    let font: UIFont
    let color: UIColor
    let lineSpacing: CGFloat
    let seconds: Double
    let playing: Bool
    let loops: Bool
    let reset: Int
    let onPause: () -> Void

    func makeUIView(context: Context) -> ReaderView { ReaderView() }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.updateText(script, font: font, color: color, lineSpacing: lineSpacing)
        view.seconds = seconds
        view.loops = loops
        view.onPause = onPause
        if view.reset != reset {
            view.reset = reset
            view.rewind()
        }
        view.setPlaying(playing)
    }

    static func dismantleUIView(_ view: ReaderView, coordinator: ()) {
        view.setPlaying(false)
    }

    final class ReaderView: UITextView, UITextViewDelegate {
        var seconds = 0.0
        var loops = false
        var reset = 0
        var onPause: (() -> Void)?
        private var displayLink: CADisplayLink?
        private var lastFrame: CFTimeInterval?
        private var playbackOffset: CGFloat?
        private var lastLayoutSize: CGSize = .zero
        private var lastScrollLimit: CGFloat = 0
        private var pendingProgress: CGFloat?
        private var currentFont: UIFont?
        private var currentColor: UIColor?
        private var currentLineSpacing: CGFloat = 0

        private var lastOffset: CGFloat {
            max(0, contentSize.height + contentInset.bottom - bounds.height)
        }

        init() {
            super.init(frame: .zero, textContainer: nil)
            delegate = self
            backgroundColor = .clear
            isEditable = false
            isSelectable = false
            alwaysBounceVertical = false
            contentInsetAdjustmentBehavior = .never
            textContainerInset = UIEdgeInsets(top: TeleprompterReader.textTopInset, left: 16, bottom: 8, right: 16)
            textContainer.lineFragmentPadding = 0
            showsVerticalScrollIndicator = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func updateText(_ script: String, font: UIFont, color: UIColor, lineSpacing: CGFloat) {
            let scriptChanged = text != script
            guard scriptChanged || currentFont != font || currentColor != color || currentLineSpacing != lineSpacing else {
                return
            }
            if !scriptChanged && lastScrollLimit > 0 {
                pendingProgress = (playbackOffset ?? contentOffset.y) / lastScrollLimit
            }
            currentFont = font
            currentColor = color
            currentLineSpacing = lineSpacing

            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = lineSpacing
            attributedText = NSAttributedString(
                string: script, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
            )
            if scriptChanged { rewind() }
            setNeedsLayout()
        }

        override func layoutSubviews() {
            let resized = bounds.size != lastLayoutSize
            var progress = pendingProgress
            if progress == nil && resized && lastScrollLimit > 0 {
                progress = (playbackOffset ?? contentOffset.y) / lastScrollLimit
            }
            pendingProgress = nil
            lastLayoutSize = bounds.size
            super.layoutSubviews()

            // Keep the last line at the same reading height as the first.
            let bottom = max(
                0, bounds.height - textContainerInset.top - textContainerInset.bottom - (currentFont?.lineHeight ?? 0)
            )
            if contentInset.bottom != bottom { contentInset.bottom = bottom }
            lastScrollLimit = lastOffset
            if let progress {
                let offset = lastScrollLimit * min(1, max(0, progress))
                if playbackOffset != nil { playbackOffset = offset }
                contentOffset = CGPoint(x: 0, y: offset)
            }
        }

        func setPlaying(_ playing: Bool) {
            if playing {
                guard displayLink == nil else { return }
                let link = CADisplayLink(target: self, selector: #selector(advance(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                link.add(to: .main, forMode: .common)
                displayLink = link
            } else {
                displayLink?.invalidate()
                displayLink = nil
                lastFrame = nil
                playbackOffset = nil
            }
        }

        func rewind() {
            pendingProgress = nil
            playbackOffset = 0
            contentOffset = .zero
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            guard displayLink != nil else { return }
            setPlaying(false)
            onPause?()
        }

        @objc private func advance(_ link: CADisplayLink) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            let end = lastOffset
            let previous = lastFrame
            lastFrame = link.timestamp
            if previous == nil, end > 1, contentOffset.y >= end - 0.5 {
                rewind()
            }
            guard let previous else { return }

            let elapsed = min(0.1, link.timestamp - previous)
            // Retain subpixel movement even when UIKit rounds the displayed offset.
            let next = max(0, playbackOffset ?? contentOffset.y) + end * elapsed / max(1, seconds)
            if next < end - 0.5 {
                playbackOffset = next
                contentOffset = CGPoint(x: 0, y: next)
            } else if loops && end > 1 {
                rewind()
            } else {
                contentOffset = CGPoint(x: 0, y: end)
                setPlaying(false)
                onPause?()
            }
        }
    }
}

#Preview("台词阅读区") {
    TeleprompterReader(
        script: "打开提词器，把准备好的台词写在这里。\n\n开始录制时，从靠近镜头的位置读稿。",
        font: .systemFont(ofSize: 36), color: .white, lineSpacing: 6, seconds: 12, playing: false,
        loops: false, reset: 0, onPause: {}
    )
    .frame(height: 260)
    .background(.black)
}
