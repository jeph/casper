import AppKit
import SwiftUI

extension EnvironmentValues {
  /// Whether any part of the view's window shows on screen.
  ///
  /// Views that animate on their own stop while it doesn't. True outside views that track it with
  /// `tracksWindowVisibility()`.
  @Entry var isWindowVisible = true
}

extension View {
  /// Sets `isWindowVisible` for this view and its content from whether its window shows on screen.
  ///
  /// SwiftUI keeps the views of a closed window running, so an animation that never ends keeps drawing frames and
  /// using the CPU for as long as Casper runs, unless it stops while its window doesn't show.
  func tracksWindowVisibility() -> some View {
    modifier(WindowVisibilityTracker())
  }
}

private struct WindowVisibilityTracker: ViewModifier {
  @State private var isWindowVisible = true

  func body(content: Content) -> some View {
    content
      .environment(\.isWindowVisible, isWindowVisible)
      .background(WindowVisibilityObserver(isWindowVisible: $isWindowVisible))
  }
}

/// Watches the occlusion state of the window it's in, which says whether any of the window shows on screen.
private struct WindowVisibilityObserver: NSViewRepresentable {
  @Binding var isWindowVisible: Bool

  func makeNSView(context: Context) -> ObserverView {
    ObserverView()
  }

  func updateNSView(_ view: ObserverView, context: Context) {
    view.visibilityChanged = { isWindowVisible = $0 }
  }

  final class ObserverView: NSView {
    var visibilityChanged: ((Bool) -> Void)?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      super.viewWillMove(toWindow: newWindow)
      let center = NotificationCenter.default
      center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window)
      guard let newWindow else { return }
      center.addObserver(
        self,
        selector: #selector(occlusionStateChanged),
        name: NSWindow.didChangeOcclusionStateNotification,
        object: newWindow
      )
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      occlusionStateChanged()
    }

    @objc private func occlusionStateChanged() {
      guard let window else { return }
      let isVisible = window.occlusionState.contains(.visible)
      // The view moves to its window while SwiftUI updates its views, when their state can't change.
      DispatchQueue.main.async { [weak self] in
        self?.visibilityChanged?(isVisible)
      }
    }
  }
}
