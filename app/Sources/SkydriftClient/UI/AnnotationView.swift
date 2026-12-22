import SwiftUI
import WebKit

/// Hosts a local JSON Render catalog inside the existing click-through panel.
struct AnnotationView: NSViewRepresentable {
    struct Reply {
        let text: String
        let frame: CGRect
        let below: Bool
    }

    let circles: [BuddyModel.Ink]
    let labels: [(ink: BuddyModel.Ink, place: CalloutLayout.Caption)]
    let reply: Reply?
    let origin: CGPoint
    let color: OverlayColor

    static var page: URL? {
        let packaged = Bundle.main.url(forResource: "Skydrift_SkydriftClient", withExtension: "bundle")
            .flatMap { Bundle(url: $0) }
        return (packaged ?? Bundle.module).url(forResource: "index", withExtension: "html", subdirectory: "Annotations")
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        view.underPageBackgroundColor = .clear
        view.navigationDelegate = context.coordinator
        context.coordinator.load(view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        var elements: [String: [String: Any]] = [:]
        var children: [String] = []
        func append(_ type: String, key: String, props: [String: Any]) {
            children.append(key)
            elements[key] = ["type": type, "props": props, "children": [] as [String]]
        }
        let tint = String(format: "#%06X", color.hex)
        for item in circles where !item.rect.isEmpty && !item.rect.isInfinite {
            let rect = item.rect
            let props: [String: Any] = [
                "x": rect.minX - origin.x, "y": rect.minY - origin.y,
                "width": rect.width, "height": rect.height,
                "color": tint, "stroke": color.stroke,
            ]
            append("Circle", key: item.id.uuidString, props: props)
        }
        for (ink, place) in labels {
            append("Label", key: ink.id.uuidString, props: [
                "text": ink.text ?? "", "x": place.frame.minX, "y": place.frame.minY,
                "width": place.frame.width, "fromX": place.start.x, "fromY": place.start.y,
                "targetX": place.target.x, "targetY": place.target.y, "color": tint,
            ])
        }
        if let reply {
            append("Reply", key: "reply", props: [
                "text": reply.text, "x": reply.frame.minX, "y": reply.frame.minY,
                "width": reply.frame.width, "height": reply.frame.height, "below": reply.below,
            ])
        }
        elements["overlay"] = ["type": "Overlay", "props": [:] as [String: Any], "children": children]
        context.coordinator.update(["root": "overlay", "elements": elements], in: view)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private var ready = false
        private var spec = NSDictionary()

        func load(_ view: WKWebView) {
            ready = false
            guard let page = AnnotationView.page else { return }
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }

        func update(_ next: [String: Any], in view: WKWebView) {
            guard !spec.isEqual(to: next) else { return }
            spec = next as NSDictionary
            if ready { render(in: view) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            render(in: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            load(webView)
        }

        private func render(in view: WKWebView) {
            Task { @MainActor [weak self, weak view] in
                guard let self, self.ready, let view else { return }
                do {
                    _ = try await view.callAsyncJavaScript("window.renderAnnotations(spec); return true;",
                                                           arguments: ["spec": self.spec], contentWorld: .page)
                } catch {
                    AppLog.shared.write("Could not render screen annotations: \(error.localizedDescription)")
                }
            }
        }
    }
}
