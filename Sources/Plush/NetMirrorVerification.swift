import SwiftUI
import WebKit
import Observation

/// Only Settings starts verification. Playback can consume an accepted session but cannot open UI.
/// Keep protected requests in the issuing browser, rather than copying clearance into URLSession.
@MainActor @Observable final class NetMirrorVerification: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = NetMirrorVerification()
    private(set) var browser: WKWebView?
    private(set) var working = false
    private(set) var message = "Complete NetMirror's check to save a session on this device."
    private(set) var readyUntil: Date?
    private var root: WKWebView?
    private var challenge: WKWebView?
    private var policy = NetMirrorVerificationPolicy()
    private var agent = ""
    private var provider: NetMirrorStreamProvider?
    private var acceptedSession: Data?
    private var job: Task<Void, Never>?
    private var attempt = UUID()
    private var requestBusy = false
    private var resolving = false
    private var processFailed = false
    private var rootIsQuiet = false
    private var stage = "opening"
    private static let sample = StreamMedia(type: "movie", id: 807, title: "Se7en", aliases: ["Seven"],
        year: 1995, language: "en", countries: [], anime: false, season: 1, episode: 1)

    override private init() {
        if let data = NetMirrorSessionStore.browser.read(),
           let saved = try? JSONDecoder().decode(NetMirrorBrowserSession.self, from: data), saved.usable() {
            readyUntil = saved.expires
            acceptedSession = data
        }
        super.init()
    }

    func begin() {
        guard !working, !resolving else { return }
        stopBrowser()
        provider = nil
        working = true
        stage = "opening"
        message = "Opening NetMirror. Complete the check below if one appears."
        let ticket = UUID()
        attempt = ticket
        job = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.verify(ticket)
                try self.check(ticket)
                self.working = false
                self.browser = nil
                self.message = "Session saved. Playback will reuse it until it expires or NetMirror rejects it."
                RemoteLog.info("netmirror", "Device browser session passed signed HLS and media validation")
            } catch {
                guard self.attempt == ticket else { return }
                self.working = false
                self.stopBrowser()
                self.message = error is CancellationError ? "Verification canceled." :
                    "NetMirror did not confirm a playable session. You can retry. Other playback sources remain available."
                RemoteLog.info("netmirror", "Device browser verification ended during \(self.stage); no session accepted")
            }
        }
    }

    func cancel() {
        guard working else { return }
        attempt = UUID()
        job?.cancel(); job = nil
        working = false
        stopBrowser()
        message = "Verification canceled."
    }

    /// No browser navigation at launch. A saved session is restored only for a real playback request.
    func resolveIfReady(_ media: StreamMedia) async throws -> StreamSource? {
        guard !working, !resolving else { return nil }
        guard let data = NetMirrorSessionStore.browser.read() ?? acceptedSession,
              let saved = try? JSONDecoder().decode(NetMirrorBrowserSession.self, from: data), saved.usable() else {
            readyUntil = nil; acceptedSession = nil
            return nil
        }
        resolving = true
        defer { resolving = false }
        do {
            if provider == nil || processFailed {
                stopBrowser()
                let view = try await makeRoot()
                guard saved.userAgent == agent else {
                    NetMirrorSessionStore.browser.write(nil); readyUntil = nil; acceptedSession = nil
                    stopBrowser()
                    return nil
                }
                // WebKit persists HttpOnly and clearance cookies itself. Do not overwrite those
                // attributes with the provider's deliberately smaller Keychain representation.
                let current = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
                let savedToken = saved.cookies.first { $0.name == "t_hash_t" }?.value
                guard current.contains(where: { $0.name == "t_hash_t" && $0.value == savedToken && !$0.value.isEmpty &&
                    $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "net52.cc" &&
                    ($0.expiresDate == nil || $0.expiresDate! > .now) }) else {
                    NetMirrorSessionStore.browser.write(nil); readyUntil = nil; acceptedSession = nil
                    stopBrowser()
                    return nil
                }
                try await park(view)
                provider = makeProvider()
            }
            let result = try await provider?.resolveBrowserSession(media)
            if await provider?.hasBrowserSession() != true { readyUntil = nil; acceptedSession = nil }
            return result
        } catch {
            if let provider, await provider.hasBrowserSession() == false {
                readyUntil = nil; acceptedSession = nil; self.provider = nil
            }
            if !rootIsQuiet || processFailed { stopBrowser() }
            throw error
        }
    }

    private func check(_ ticket: UUID) throws {
        try Task.checkCancellation()
        guard attempt == ticket, !processFailed else { throw CancellationError() }
    }

    private func makeRoot() async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self; view.uiDelegate = self
        view.allowsLinkPreview = false
        root = view; processFailed = false
        rootIsQuiet = false
        let actual = try await view.evaluateJavaScript("navigator.userAgent") as? String
        try Task.checkCancellation()
        guard root === view else { throw CancellationError() }
        guard let actual, !actual.isEmpty else { throw StreamFailure() }
        agent = actual + " /OS.Gatu v3.1"
        view.customUserAgent = agent
        return view
    }

    private func verify(_ ticket: UUID) async throws {
        let view = try await makeRoot()
        try check(ticket)
        browser = view
        stage = "home page"
        var home = URLRequest(url: URL(string: "https://net52.cc/mobile/home?app=1")!)
        home.setValue("", forHTTPHeaderField: "X-Requested-With")
        view.load(home)
        let deadline = Date.now.addingTimeInterval(180)
        var hash = ""
        while Date.now < deadline {
            try check(ticket)
            if !view.isLoading, let html = try? await view.evaluateJavaScript("document.documentElement.outerHTML") as? String,
               let found = StreamTools.capture(#"data-addhash\s*=\s*["']([^"']+)"#, in: html),
               let query = StreamTools.capture(#"\bQury\s*=\s*["']([^"']+)"#, in: html),
               let server = StreamTools.capture(#"\bVsite2\s*=\s*["']([^"']+)"#, in: html),
               NetMirrorVerificationPolicy.validHandshakeHost(server + ".net52.cc") {
                hash = found
                let host = server + ".net52.cc"
                policy.handshakeHost = host
                stage = "challenge"
                let url = try StreamTools.url("https://\(host)/", [query: found, "a": "y",
                    "t": String(Int(Date.now.timeIntervalSince1970 * 1000))])
                showChallenge(url, configuration: nil)
                break
            }
            try await Task.sleep(for: .seconds(1))
        }
        guard !hash.isEmpty else { throw StreamFailure() }
        message = "Complete the check below. Waiting for NetMirror to confirm it."
        var accepted = false
        while Date.now < deadline {
            try check(ticket)
            try await Task.sleep(for: .seconds(2))
            var request = URLRequest(url: URL(string: "https://net52.cc/mobile/verify2.php")!)
            request.httpMethod = "POST"
            var form = URLComponents()
            form.queryItems = [URLQueryItem(name: "verify", value: hash)]
            request.httpBody = form.percentEncodedQuery?.data(using: .utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            // The original page may reload after its own poll; try again when it settles.
            guard let (data, _) = try? await fetch(request, limit: 32 * 1024),
                  let result = try? StreamJSON(data: data), result["statusup"].string == "All Done" else { continue }
            accepted = true
            break
        }
        guard accepted else { throw StreamFailure() }
        try check(ticket)
        if let challenge { retire(challenge) }
        challenge = nil; browser = nil
        message = "Checking the issued session with a real playlist and video sample."
        stage = "playback validation"
        try await park(view) // End the website's ad timers before accepting any session.
        try check(ticket)
        let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard let token = cookies.first(where: { $0.name == "t_hash_t" && !$0.value.isEmpty &&
            $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "net52.cc" }) else { throw StreamFailure() }
        let expires = min(token.expiresDate ?? .now.addingTimeInterval(12 * 3600), .now.addingTimeInterval(12 * 3600))
        let snapshot = NetMirrorBrowserSession(origin: "https://net52.cc", userAgent: agent, expires: expires,
            cookies: cookies.filter { $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "net52.cc" }.map {
                .init(name: $0.name, value: $0.value, domain: $0.domain, path: $0.path, secure: $0.isSecure, expires: $0.expiresDate)
            })
        guard snapshot.usable() else { throw StreamFailure() }
        let candidate = makeProvider()
        let data = try JSONEncoder().encode(snapshot)
        _ = try await candidate.acceptBrowserSession(data, checking: Self.sample)
        try check(ticket)
        provider = candidate; readyUntil = expires; acceptedSession = data
    }

    private func showChallenge(_ url: URL, configuration: WKWebViewConfiguration?) {
        guard working, challenge == nil, url.host == policy.handshakeHost, policy.permits(url, mainFrame: true) else { return }
        let config = configuration ?? WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = agent
        view.navigationDelegate = self; view.uiDelegate = self
        view.allowsLinkPreview = false
        challenge = view; browser = view
        var request = URLRequest(url: url)
        request.setValue("", forHTTPHeaderField: "X-Requested-With")
        request.setValue("https://net52.cc/mobile/home?app=1", forHTTPHeaderField: "Referer")
        view.load(request)
    }

    private func park(_ view: WKWebView) async throws {
        // A JSON document keeps the first party origin and cookies, without home page ad scripts.
        view.stopLoading()
        rootIsQuiet = false
        var request = URLRequest(url: try StreamTools.url("https://net52.cc/mobile/playlist.php", ["id": "950149",
            "t": String(Int(Date.now.timeIntervalSince1970))]))
        request.setValue("", forHTTPHeaderField: "X-Requested-With")
        view.load(request)
        let deadline = Date.now.addingTimeInterval(12)
        repeat {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(100))
            if !view.isLoading, view.url?.host == "net52.cc", view.url?.path == "/mobile/playlist.php" {
                // A challenge HTML response must never remain running invisibly.
                let contentType = try await view.evaluateJavaScript("document.contentType") as? String ?? ""
                guard !contentType.lowercased().contains("html") else { throw StreamFailure() }
                rootIsQuiet = true
                return
            }
        } while Date.now < deadline && !processFailed
        throw StreamFailure()
    }

    private func makeProvider() -> NetMirrorStreamProvider {
        NetMirrorStreamProvider(store: .browser, sessionUserAgent: agent, requestedWith: "", load: { [weak self] request, limit, follow in
            guard let url = request.url else { throw StreamFailure() }
            if url.host == "net52.cc" {
                guard let self else { throw StreamFailure() }
                return try await self.fetch(request, limit: limit)
            }
            // The provider attaches secret cookies only to its own origin.
            return try await StreamHTTP.load(request, limit: limit, followRedirects: follow)
        })
    }

    private func fetch(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, NetMirrorVerificationPolicy.permitsMetadata(url), let view = root else { throw StreamFailure() }
        while requestBusy { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        requestBusy = true
        defer { requestBusy = false }
        // Catalog selection is public state. HttpOnly authentication stays in WebKit's cookie jar.
        let publicCookies = (request.value(forHTTPHeaderField: "Cookie") ?? "").components(separatedBy: ";")
        for pair in publicCookies {
            let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, (parts[0] == "ott" && ["nf", "pv", "hs"].contains(parts[1])) ||
                (parts[0] == "hd" && parts[1] == "on") else { continue }
            if let cookie = HTTPCookie(properties: [.name: parts[0], .value: parts[1], .domain: ".net52.cc", .path: "/", .secure: "TRUE"]) {
                await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            }
        }
        let headers = ["Accept": "*/*", "X-Requested-With": request.value(forHTTPHeaderField: "X-Requested-With") ?? "",
            "Content-Type": request.value(forHTTPHeaderField: "Content-Type") ?? "application/x-www-form-urlencoded"]
        let result: Any
        do {
            result = try await view.callAsyncJavaScript(Self.fetchScript, arguments: ["url": url.absoluteString,
                "method": request.httpMethod ?? "GET", "body": request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "",
                "headers": headers, "limit": min(limit, 512 * 1024)], in: nil, contentWorld: .page) as Any
        } catch {
            try Task.checkCancellation()
            throw StreamFailure("The video source could not be reached.")
        }
        try Task.checkCancellation()
        guard let object = result as? [String: Any], let status = object["status"] as? Int,
              (200..<300).contains(status), let text = object["text"] as? String,
              let data = text.data(using: .utf8), data.count <= limit,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            throw StreamFailure("The video source could not be reached.")
        }
        return (data, response)
    }

    private static let fetchScript = #"""
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 8000);
        try {
            const response = await fetch(url, {method, headers, body: method === 'POST' ? body : undefined,
                credentials: 'include', cache: 'no-store', redirect: 'error', signal: controller.signal,
                referrer: 'https://net52.cc/mobile/home?app=1'});
            const reader = response.body.getReader();
            const decoder = new TextDecoder(); let text = ''; let count = 0;
            while (true) {
                const part = await reader.read(); if (part.done) break;
                count += part.value.byteLength;
                if (count > limit) { controller.abort(); throw new Error('response limit'); }
                text += decoder.decode(part.value, {stream: true});
            }
            text += decoder.decode();
            return {status: response.status, text};
        } finally { clearTimeout(timer); }
        """#

    private func stopBrowser() {
        for view in [root, challenge].compactMap({ $0 }) {
            retire(view)
            view.removeFromSuperview()
        }
        root = nil; challenge = nil; browser = nil
        provider = nil; rootIsQuiet = false
        policy = NetMirrorVerificationPolicy()
    }

    private func retire(_ view: WKWebView) {
        view.stopLoading()
        // stopLoading alone does not terminate a loaded document's timers. Keep the navigation
        // delegate attached until the view dies so a retiring page cannot open another app.
        view.loadHTMLString("", baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if action.targetFrame != nil && url.absoluteString == "about:blank" { decisionHandler(.allow); return }
        let main = action.targetFrame?.isMainFrame ?? true
        guard policy.permits(url, mainFrame: main) else { decisionHandler(.cancel); return }
        if !working && (webView !== root || (main && url.path != "/mobile/playlist.php")) {
            decisionHandler(.cancel); return
        }
        // target=_blank never escapes into another app. Only the expected challenge may appear.
        if action.targetFrame == nil {
            showChallenge(url, configuration: nil)
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Navigation is handled in the existing verification sheet; never create ad windows.
        if let url = navigationAction.request.url { showChallenge(url, configuration: nil) }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === root || webView === challenge else { return }
        processFailed = true
        provider = nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        completionHandler(false)
    }
}

struct NetMirrorVerificationView: View {
    @Environment(\.dismiss) private var dismiss
    private var session: NetMirrorVerification { .shared }
    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text(session.message).font(.callout).padding(.horizontal)
                if let browser = session.browser {
                    NetMirrorBrowserView(browser: browser)
                } else {
                    Spacer()
                    if session.working { ProgressView() }
                    else { Button("Verify NetMirror") { session.begin() }.buttonStyle(.borderedProminent) }
                    Spacer()
                }
            }
            .padding(.top)
            .background(Color.plushBackground)
            .navigationTitle("NetMirror Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button(session.working ? "Cancel" : "Done") { session.cancel(); dismiss() }
            } }
        }
        .interactiveDismissDisabled(session.working)
        .onDisappear { session.cancel() }
    }
}

private struct NetMirrorBrowserView: UIViewRepresentable {
    let browser: WKWebView
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ container: UIView, context: Context) {
        guard browser.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        browser.removeFromSuperview()
        browser.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(browser)
        NSLayoutConstraint.activate([browser.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            browser.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            browser.topAnchor.constraint(equalTo: container.topAnchor), browser.bottomAnchor.constraint(equalTo: container.bottomAnchor)])
    }
}
