#if canImport(WebKit)
import Foundation
import WebKit
import UIKit

/// Opens NetMirror's sign-in handshake in a web view, for when its server puts the address behind a
/// Cloudflare check that a plain request can't pass. Nothing is read from the page: once the check
/// passes, the server redirects to an advertising site, which means the sign-in was registered, and
/// that site is never loaded.
///
/// The page starts out of sight. If the check hasn't passed after a few seconds it is shown in a
/// small card so it can be tapped, unless a video is playing or the card was just dismissed.
@MainActor final class NetMirrorHandshakePage: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var overlay: UIView?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var timeout: Task<Void, Never>?
    private let host: String
    private var done = false
    private static var rules: WKContentRuleList?
    /// Not Now keeps the card away for a while; the hidden attempt still runs.
    private static var quietUntil = Date.distantPast
    private static let hiddenWait: Duration = .seconds(8)
    private static let shownWait: Duration = .seconds(120)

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

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow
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
        Self.window?.addSubview(web)
        webView = web
        web.load(URLRequest(url: url))
        timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.hiddenWait)
            guard !Task.isCancelled, let self else { return }
            let shown = self.showCard()
            try? await Task.sleep(for: shown ? Self.shownWait : .seconds(22))
            guard !Task.isCancelled else { return }
            let title = (try? await self.webView?.evaluateJavaScript("document.title") as? String) ?? ""
            let waited = shown ? "after it was shown for two minutes" : "in 30 seconds"
            self.finish(.failure(StreamFailure("NetMirror's Cloudflare check didn't pass \(waited) (page: \(title.isEmpty ? "untitled" : title)).")))
        }
    }

    /// Puts the page in a card over the app so the check can be tapped. Returns whether it's showing.
    private func showCard() -> Bool {
        guard !done, let web = webView, let window = Self.window else { return false }
        if PlayerPresence.shared.open {
            RemoteLog.info("netmirror", "Cloudflare check not shown: a video is open")
            return false
        }
        if Self.quietUntil > .now {
            RemoteLog.info("netmirror", "Cloudflare check not shown: Not Now was tapped recently")
            return false
        }
        let dim = UIView(frame: window.bounds)
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.6)

        let width = min(window.bounds.width - 32, 380), height = min(window.bounds.height - 160, 520)
        let card = UIView(frame: CGRect(x: (window.bounds.width - width) / 2, y: (window.bounds.height - height) / 2, width: width, height: height))
        card.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.overrideUserInterfaceStyle = .dark

        let title = UILabel(frame: CGRect(x: 20, y: 18, width: width - 40, height: 24))
        title.text = "NetMirror needs a quick check"
        title.font = .preferredFont(forTextStyle: .headline)
        title.textColor = .label
        let note = UILabel(frame: CGRect(x: 20, y: 44, width: width - 40, height: 40))
        note.text = "Tap the box if one appears. It keeps NetMirror working for about 12 hours."
        note.font = .preferredFont(forTextStyle: .footnote)
        note.textColor = .secondaryLabel
        note.numberOfLines = 2

        let later = UIButton(type: .system)
        later.setTitle("Not Now", for: .normal)
        later.titleLabel?.font = .preferredFont(forTextStyle: .body)
        later.tintColor = .white
        later.frame = CGRect(x: 0, y: height - 52, width: width, height: 52)
        later.addAction(UIAction { [weak self] _ in
            Self.quietUntil = .now.addingTimeInterval(30 * 60)
            RemoteLog.info("netmirror", "Cloudflare check dismissed with Not Now")
            self?.finish(.failure(StreamFailure("NetMirror's Cloudflare check was skipped.")))
        }, for: .touchUpInside)

        web.removeFromSuperview()
        web.frame = CGRect(x: 0, y: 92, width: width, height: height - 92 - 52)
        web.alpha = 1
        web.isUserInteractionEnabled = true
        web.backgroundColor = .white
        for view in [title, note, web, later] { card.addSubview(view) }
        dim.addSubview(card)
        window.addSubview(dim)
        overlay = dim
        RemoteLog.info("netmirror", "Showing NetMirror's Cloudflare check")
        return true
    }

    private func finish(_ result: Result<Void, any Error>) {
        guard !done else { return }; done = true
        timeout?.cancel(); timeout = nil
        if overlay != nil, case .success = result { RemoteLog.info("netmirror", "Cloudflare check passed in the card") }
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview(); webView = nil
        overlay?.removeFromSuperview(); overlay = nil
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
