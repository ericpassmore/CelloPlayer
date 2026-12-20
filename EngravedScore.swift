import SwiftUI
import WebKit

struct EngravedScoreView: NSViewRepresentable {
    let part: Part
    let revision: Int
    let highlight: Int?
    let editEvent: (EventLocation) -> Void
    let playMeasure: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(part: part, revision: revision) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: Coordinator.measureMessage)
        config.userContentController.add(context.coordinator, name: Coordinator.eventMessage)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        if let document = Bundle.main.url(forResource: "score", withExtension: "html", subdirectory: "Notation") {
            context.coordinator.documentURL = document
            view.loadFileURL(document, allowingReadAccessTo: document.deletingLastPathComponent())
        } else {
            view.loadHTMLString("<p>The local notation resources are missing. Use the Notes tab to follow playback.</p>", baseURL: nil)
        }
        return view
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.playMeasure = playMeasure
        context.coordinator.editEvent = editEvent
        context.coordinator.updatePart(part, revision: revision, in: webView)
        context.coordinator.updateHighlight(highlight, in: webView)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.measureMessage)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.eventMessage)
        webView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        static let measureMessage = "engravedMeasure"
        static let eventMessage = "engravedEvent"
        private var part: Part
        private var revision: Int
        private var visibleRevision: Int?
        private var highlight: Int?
        private var pageLoaded = false
        var documentURL: URL?
        var playMeasure: ((Int) -> Void)?
        var editEvent: ((EventLocation) -> Void)?

        init(part: Part, revision: Int) {
            self.part = part
            self.revision = revision
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let expected = documentURL?.standardizedFileURL
            let requested = navigationAction.request.url?.standardizedFileURL
            decisionHandler(expected == requested || requested?.absoluteString == "about:blank" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard documentURL != nil else { return }
            pageLoaded = true
            draw(in: webView)
        }

        func updatePart(_ newPart: Part, revision: Int, in webView: WKWebView) {
            guard revision != self.revision else { return }
            self.revision = revision
            part = newPart
            if pageLoaded { draw(in: webView) }
        }

        private func draw(in webView: WKWebView) {
            let requested = revision
            let labels: [[String: Any]] = part.measures.map { ["number": $0.number, "playable": $0.isPlayable] }
            webView.callAsyncJavaScript("return await window.engravedScore.load(xml, labels)",
                                        arguments: ["xml": part.notationXML, "labels": labels], in: nil, in: .page, completionHandler: { [weak self, weak webView] result in
                guard let self, let webView, self.revision == requested else { return }
                switch result {
                case .success:
                    self.visibleRevision = requested
                    self.showHighlight(in: webView)
                case .failure:
                    webView.evaluateJavaScript("document.getElementById('status').textContent = 'Couldn’t draw this score. Use the Notes tab to follow playback.'")
                }
            })
        }

        func updateHighlight(_ value: Int?, in webView: WKWebView) {
            guard value != highlight else { return }
            highlight = value
            if pageLoaded { showHighlight(in: webView) }
        }

        private func showHighlight(in webView: WKWebView) {
            let argument: Any = highlight.map { $0 as Any } ?? NSNull()
            webView.callAsyncJavaScript("window.engravedScore.highlight(index)", arguments: ["index": argument],
                                        in: nil, in: .page, completionHandler: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard visibleRevision == revision, message.frameInfo.isMainFrame else { return }
            switch message.name {
            case Self.measureMessage:
                guard let id = message.body as? Int, part.measures.indices.contains(id), part.measures[id].isPlayable else { return }
                playMeasure?(id)
            case Self.eventMessage:
                guard let pair = message.body as? [Int], pair.count == 2, part.measures.indices.contains(pair[0]), pair[1] >= 0 else { return }
                editEvent?(EventLocation(measure: pair[0], event: pair[1]))
            default: break
            }
        }
    }
}
