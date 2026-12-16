import AppKit
import QuickLookUI
import SwiftUI

/// Feeds `QLPreviewPanel` with the current selection.
@MainActor
final class QuickLookCoordinator: NSObject {
    static let shared = QuickLookCoordinator()

    private(set) var urls: [URL] = []

    /// Spacebar behavior: opens the panel for `urls`, or closes it if already showing them.
    func toggle(urls newURLs: [URL]) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible && newURLs == urls {
            panel.orderOut(nil)
            return
        }
        show(urls: newURLs)
    }

    func show(urls newURLs: [URL]) {
        guard !newURLs.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        urls = newURLs
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.makeKeyAndOrderFront(nil)
    }

    /// Keeps an open panel in sync with selection changes.
    func updateIfVisible(urls newURLs: [URL]) {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(), panel.isVisible,
              !newURLs.isEmpty, newURLs != urls else { return }
        urls = newURLs
        panel.reloadData()
    }

    func attach(to panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
    }

    func detach(from panel: QLPreviewPanel) {
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
    }
}

extension QuickLookCoordinator: @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        urls.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard urls.indices.contains(index) else { return nil }
        return urls[index] as NSURL
    }
}

/// Responder inserted after the window so `QLPreviewPanel` finds a controller in the
/// responder chain, as AppKit expects.
@MainActor
final class QuickLookResponder: NSResponder {
    /// One long-lived instance; window responder chains do not retain it.
    static let shared = QuickLookResponder()

    // These come from an informal NSObject category, so they are nonisolated; AppKit calls
    // them on the main thread.
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookCoordinator.shared.attach(to: panel)
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookCoordinator.shared.detach(from: panel)
        }
    }
}

/// Zero-size view that installs `QuickLookResponder` into its window's responder chain.
/// Add it with `.background(QuickLookBridge())` on views that trigger Quick Look.
struct QuickLookBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> BridgeView {
        BridgeView()
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {}

    final class BridgeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            var cursor: NSResponder? = window.nextResponder
            while let current = cursor {
                if current is QuickLookResponder { return }
                cursor = current.nextResponder
            }
            let responder = QuickLookResponder.shared
            responder.nextResponder = window.nextResponder
            window.nextResponder = responder
        }
    }
}
