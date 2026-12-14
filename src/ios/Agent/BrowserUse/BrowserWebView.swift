import SwiftUI
import WebKit

/// The actual engine surface stays owned by the manager. Window-aware slots
/// move WK tabs back to the hidden anchor on cancellation/dismissal, never reload.
@MainActor
struct BrowserWebView: UIViewRepresentable {
    @ObservedObject var manager: BrowserUseManager

    func makeUIView(context: Context) -> BrowserWindowSlotView {
        let slot = BrowserWindowSlotView()
        attach(to: slot)
        return slot
    }
    func updateUIView(_ slot: BrowserWindowSlotView, context: Context) { attach(to: slot) }

    private func attach(to slot: BrowserWindowSlotView) {
        let surface = manager.browserSurface
        if surface === manager.webView {
            manager.ensureBrowserWindow()
            if let owner = manager.browserWindowPlacement { slot.bind(owner) }
            else { slot.dismantle() } // Closed tabs cannot be reattached by an old update.
        } else {
            slot.bindLegacySurface(surface) // Existing Gecko compile-time branch only.
        }
    }
    static func dismantleUIView(_ slot: BrowserWindowSlotView, coordinator: ()) {
        slot.dismantle()
    }
}
