import SwiftUI
import UIKit

/// Hosts the renderer's CAMetalLayer.
struct PreviewView: UIViewRepresentable {
    let renderer: PreviewRenderer

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.renderer = renderer
        view.layer.addSublayer(renderer.layer)
        // Hidden; it only tells the rotation coordinator the interface orientation.
        renderer.orientationLayer.isHidden = true
        view.layer.addSublayer(renderer.orientationLayer)
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {}

    final class HostView: UIView {
        var renderer: PreviewRenderer?
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let renderer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            renderer.layer.frame = bounds
            renderer.layer.contentsScale = window?.screen.scale ?? traitCollection.displayScale
            CATransaction.commit()
            let scale = renderer.layer.contentsScale
            renderer.setDrawableSize(CGSize(width: bounds.width * scale, height: bounds.height * scale))
        }
    }
}
