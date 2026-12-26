import AppKit
import SwiftUI

/// A plain window for a SwiftUI page (Settings, the Guide, setup). It's made on
/// first use and starts over with fresh content each time it reopens.
@MainActor
final class HostedWindow {
    private let title: String
    /// Nil: as big as the content.
    private let size: CGSize?
    /// Saves where you put the window. Without one it opens in the center.
    private let autosaveName: String?
    private let makeContent: (@escaping () -> Void) -> AnyView
    private var window: NSWindow?
    /// Runs when the window closes, however it was closed.
    var onClose: (() -> Void)?
    private var closeObserver: NSObjectProtocol?

    init(title: String, size: CGSize? = nil, autosaveName: String? = nil,
         makeContent: @escaping (_ close: @escaping () -> Void) -> AnyView) {
        self.title = title
        self.size = size
        self.autosaveName = autosaveName
        self.makeContent = makeContent
    }

    func show() {
        let window = self.window ?? makeWindow()
        if self.window == nil {
            self.window = window
        } else if !window.isVisible {
            let origin = window.frame.origin
            window.contentViewController = content()
            if autosaveName == nil { window.center() } else { window.setFrameOrigin(origin) }
        }
        // Perch has no Dock icon, so macOS won't always bring it forward on its own.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func content() -> NSViewController {
        let hosting = NSHostingController(rootView: makeContent { [weak self] in self?.window?.close() })
        if size == nil { hosting.sizingOptions = [.preferredContentSize] }
        return hosting
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: content())
        window.title = title
        window.styleMask = [.titled, .closable]
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        if let size { window.setContentSize(size) }
        window.center()
        if let autosaveName { window.setFrameAutosaveName(autosaveName) }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onClose?() }
        }
        return window
    }
}
