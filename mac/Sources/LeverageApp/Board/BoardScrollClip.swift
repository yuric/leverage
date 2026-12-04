import AppKit
import SwiftUI

/// The board spotlight needs the viewport inside the scrollers. SwiftUI's
/// scroll-view bounds also cover the space occupied by persistent scrollers.
struct BoardScrollClip: NSViewRepresentable {
    @Binding var frame: CGRect

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.report = { if frame != $0 { frame = $0 } }
        view.observeClip()
    }

    final class Probe: NSView {
        var report: ((CGRect) -> Void)?
        private weak var clip: NSClipView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeClip()
        }

        func observeClip() {
            let current = window == nil ? nil : enclosingScrollView?.contentView
            guard clip !== current else { return }
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: clip)
            clip = current
            guard let clip else { return }
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipChanged),
                                                   name: NSView.frameDidChangeNotification, object: clip)
            clipChanged()
        }

        @objc private func clipChanged() {
            Task { @MainActor [weak self] in
                guard let self, let clip, let scroll = enclosingScrollView else { return }
                report?(scroll.convert(clip.bounds, from: clip))
            }
        }
    }
}
