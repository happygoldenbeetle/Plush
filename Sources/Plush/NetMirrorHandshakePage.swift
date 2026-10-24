#if canImport(WebKit)
import Foundation
import WebKit
import UIKit

/// Opens NetMirror's sign-in handshake in a web view, for when its server puts the address behind a
/// Cloudflare check that a plain request can't pass. Nothing is read from the page: once the check
/// passes, the server redirects to an advertising site, which means the sign-in was registered, and
/// that site is never loaded.
@MainActor final class NetMirrorHandshakePage: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var timeout: Task<Void, Never>?
    private let host: String
    private var done = false
    private static var rules: WKContentRuleList?

    private init(host: String) { self.host = host }

    static func open(_ url: URL) async throws {
        guard url.scheme == "https", let host = url.host, host.hasSuffix(".net52.cc") else { throw StreamFailure() }
        let page = NetMirrorHandshakePage(host: host)
        let rules: WKContentRuleList
        if let cached = Self.rules { rules = cached }
        else {
            guard let compiled = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "PlushHandshakeWithoutMedia-v1", encodedContentRuleList: #"""
            [{"trigger":{"url-filter":".*","resource-type":["media","image","font"]},"action":{"type":"block"}}]
            """#) else { throw StreamFailure("NetMirror's sign-in page could not be opened safely.") }
            rules = compiled
            Self.rules = rules
        }
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                page.continuation = continuation
                page.start(url, rules: rules)
            }
        } onCancel: { Task { @MainActor in page.finish(.failure(CancellationError())) } }
    }

    private func start(_ url: URL, rules: WKContentRuleList) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsInlineMediaPlayback = false
        config.allowsAirPlayForMediaPlayback = false
        config.userContentController.add(rules)
        // Phone sized and all but transparent: a check can tell a page with no size, or one
        // WebKit has paused for being hidden, from a real one.
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 640), configuration: config)
        web.alpha = 0.01
        web.navigationDelegate = self
        web.isUserInteractionEnabled = false
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.addSubview(web)
        webView = web
        web.load(URLRequest(url: url))
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            let title = (try? await self.webView?.evaluateJavaScript("document.title") as? String) ?? ""
            self.finish(.failure(StreamFailure("NetMirror's Cloudflare check didn't pass in 30 seconds (page: \(title.isEmpty ? "untitled" : title)).")))
        }
    }

    private func finish(_ result: Result<Void, any Error>) {
        guard !done else { return }; done = true
        timeout?.cancel(); timeout = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview(); webView = nil
        let continuation = continuation; self.continuation = nil
        continuation?.resume(with: result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url, let frame = navigationAction.targetFrame else { return .cancel }
        let target = url.host ?? ""
        if frame.isMainFrame, url.scheme == "https", target != host, target != "challenges.cloudflare.com" {
            // The redirect to the advertising site: the handshake went through.
            finish(.success(()))
            return .cancel
        }
        return url.scheme == "https" && (target == host || target == "challenges.cloudflare.com") ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        // Cancelling the advertising redirect lands here after success; other failures are real.
        if (error as? URLError)?.code == .cancelled || (error as NSError).code == NSURLErrorCancelled { return }
        if (error as NSError).domain == "WebKitErrorDomain", (error as NSError).code == 102 { return }
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(StreamFailure())) }
}
#endif
