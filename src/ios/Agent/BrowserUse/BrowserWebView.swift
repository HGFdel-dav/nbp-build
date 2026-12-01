import SwiftUI
import WebKit

/// A stable host swaps actual engine surfaces when a local resource preview
/// switches to/from a network Gecko page. It never displays a stand-in WK page.
struct BrowserWebView: UIViewRepresentable {
    @ObservedObject var manager: BrowserUseManager

    func makeUIView(context: Context) -> UIView {
        let host = UIView(); attach(to: host); return host
    }
    func updateUIView(_ host: UIView, context: Context) { attach(to: host) }
    private func attach(to host: UIView) {
        let surface = manager.browserSurface
        if surface.superview !== host {
            for child in host.subviews { child.removeFromSuperview() }
            surface.removeFromSuperview(); surface.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(surface)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                surface.topAnchor.constraint(equalTo: host.topAnchor),
                surface.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            ])
        }
    }
}
