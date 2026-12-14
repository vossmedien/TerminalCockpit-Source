import AppKit
import SwiftUI

public extension View {
    /// The scroll views around this view scroll with the thin overlay scroller. With a mouse attached
    /// macOS otherwise draws the thick grey legacy bar with its own track, which sits on the flat Signal
    /// cards like a foreign control (board issue #24). An explicit "always show scroll bars" in the system
    /// settings is kept: only the automatic choice is replaced. Put it inside the `ScrollView`'s content.
    func cockpitSignalScrollers() -> some View {
        background(CockpitSignalScrollerProbe(windowWide: false).accessibilityHidden(true))
    }

    /// Sheets and popovers have their own window, so there every scroll view takes the Signal scroller.
    internal func cockpitSignalWindowScrollers() -> some View {
        background(CockpitSignalScrollerProbe(windowWide: true).accessibilityHidden(true))
    }
}

private struct CockpitSignalScrollerProbe: NSViewRepresentable {
    let windowWide: Bool

    func makeNSView(context _: Context) -> ProbeView {
        ProbeView(windowWide: windowWide)
    }

    func updateNSView(_ view: ProbeView, context _: Context) {
        view.scheduleApply()
    }

    final class ProbeView: NSView {
        private let windowWide: Bool
        private var isScheduled = false

        init(windowWide: Bool) {
            self.windowWide = windowWide
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeChanges()
            scheduleApply()
        }

        /// AppKit puts every scroll view back on the system style when the preferred style changes (a
        /// mouse reconnects), and a list that replaces a spinner brings a scroll view the first pass
        /// never saw: the window's update pass catches the latter without a size change.
        private func observeChanges() {
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(
                self, selector: #selector(changed),
                name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil,
            )
            if windowWide {
                center.addObserver(
                    self, selector: #selector(changed), name: NSWindow.didUpdateNotification, object: window,
                )
            }
        }

        @objc private func changed(_: Notification) {
            scheduleApply()
        }

        /// The probe sits behind the content, so a content size change (a list that appears later)
        /// lays it out again and reaches the new scroll views.
        override func layout() {
            super.layout()
            scheduleApply()
        }

        func scheduleApply() {
            guard !isScheduled else { return }
            isScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                isScheduled = false
                let style = CockpitSignalScrollerPolicy.style(
                    systemPreference: UserDefaults.standard.string(forKey: "AppleShowScrollBars"),
                )
                if windowWide {
                    if let root = window?.contentView {
                        Self.apply(style, in: root)
                    }
                } else {
                    var ancestor = enclosingScrollView
                    // Abfrageschleife: keine Abfrage, ein Gang über die umschließenden Scroll-Ansichten je Stilwechsel.
                    // Grenze: die Tiefe der Ansichtshierarchie, ohne Warten.
                    while let scrollView = ancestor {
                        if scrollView.scrollerStyle != style {
                            scrollView.scrollerStyle = style
                        }
                        ancestor = scrollView.superview?.enclosingScrollView
                    }
                }
            }
        }

        static func apply(_ style: NSScroller.Style, in view: NSView) {
            if let scrollView = view as? NSScrollView, scrollView.scrollerStyle != style {
                scrollView.scrollerStyle = style
            }
            for subview in view.subviews {
                apply(style, in: subview)
            }
        }
    }
}

/// Which scroller style a Signal surface uses for a given `AppleShowScrollBars` preference.
public enum CockpitSignalScrollerPolicy {
    public static func style(systemPreference: String?) -> NSScroller.Style {
        systemPreference == "Always" ? .legacy : .overlay
    }
}
