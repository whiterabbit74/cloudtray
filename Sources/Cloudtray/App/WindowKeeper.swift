import AppKit
import SwiftUI

/// Closing a window must not stop its transfers: the last window, and any window that is still transferring, is hidden
/// instead of closed. A click on the Dock icon brings hidden windows back.
@MainActor
final class WindowKeeper: NSObject, NSWindowDelegate {
    private static var keepers: [ObjectIdentifier: WindowKeeper] = [:]

    private weak var window: NSWindow?
    /// SwiftUI's own delegate; everything not handled here goes to it.
    private nonisolated(unsafe) weak var original: (any NSWindowDelegate)?
    private var delegateObservation: NSKeyValueObservation?
    private var isHidden = false
    private var hidesAfterFullScreen = false
    private var hasActiveTransfers: () -> Bool = { false }
    private var onClose: () -> Void = {}

    static func attach(to window: NSWindow, hasActiveTransfers: @escaping () -> Bool, onClose: @escaping () -> Void) {
        let keeper = keepers[ObjectIdentifier(window)] ?? WindowKeeper(window)
        keepers[ObjectIdentifier(window)] = keeper
        keeper.hasActiveTransfers = hasActiveTransfers
        keeper.onClose = onClose
    }

    /// Shows hidden windows again.
    /// - Returns: `false` when there was none.
    static func showHidden() -> Bool {
        let hidden = keepers.values.filter(\.isHidden)
        for keeper in hidden {
            keeper.isHidden = false
            keeper.window?.makeKeyAndOrderFront(nil)
        }
        return !hidden.isEmpty
    }

    private init(_ window: NSWindow) {
        self.window = window
        super.init()
        takeOver()
        // SwiftUI may set its delegate after the content appeared.
        delegateObservation = window.observe(\.delegate) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.takeOver() }
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(closed), name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(leftFullScreen), name: NSWindow.didExitFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(becameKey), name: NSWindow.didBecomeKeyNotification, object: window)
    }

    private func takeOver() {
        guard let window, window.delegate !== self else { return }
        original = window.delegate
        window.delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard Self.keepers.count == 1 || hasActiveTransfers() else { return original?.windowShouldClose?(sender) ?? true }
        if sender.styleMask.contains(.fullScreen) {
            // A full-screen window that is ordered out leaves an empty black space behind.
            hidesAfterFullScreen = true
            sender.toggleFullScreen(nil)
        } else {
            hide()
        }
        return false
    }

    private func hide() {
        isHidden = true
        window?.orderOut(nil)
    }

    @objc private func leftFullScreen() {
        guard hidesAfterFullScreen else { return }
        hidesAfterFullScreen = false
        hide()
    }

    @objc private func becameKey() { isHidden = false }

    @objc private func closed() {
        guard let window else { return }
        delegateObservation = nil
        Self.keepers[ObjectIdentifier(window)] = nil
        onClose()
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? { original }
}

/// Finds the window a view is in.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    final class Probe: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onWindow = onWindow
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {}
}
