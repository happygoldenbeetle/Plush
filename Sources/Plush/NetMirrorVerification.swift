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
    private(set) var pageLoading = false
    /// When the last check saved a session; the sheet closes itself on it.
    private(set) var savedAt: Date?
    private var root: WKWebView?
    private var challenge: WKWebView?
    /// A sign-in window opened by the page, only for a page on the laptop's extra list.
    private var popup: WKWebView?
    private var policy = NetMirrorVerificationPolicy()
    private var agent = ""
    private var provider: NetMirrorStreamProvider?
    private var acceptedSession: Data?
    private var job: Task<Void, Never>?
    private var warming: Task<Void, Never>?
    private var attempt = UUID()
    private var requestsInFlight = 0
    private var requestCatalog = ""
    private var resolving = false
    private var processFailed = false
    private var rootIsQuiet = false
    private var stage = "opening"
    private var loadFailure: BrowserProblem?
    private struct BrowserProblem: Error { let message: String }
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
                self.savedAt = .now
                RemoteLog.info("netmirror", "Device browser session passed signed HLS and media validation")
            } catch {
                guard self.attempt == ticket else { return }
                self.working = false
                self.stopBrowser()
                self.message = (error as? BrowserProblem)?.message ?? (error is CancellationError ? "Verification canceled." :
                    "NetMirror did not confirm a playable session. You can retry. Other playback sources remain available."
                )
                RemoteLog.info("netmirror", "Device browser verification ended during \(self.stage); no session accepted",
                               details: error is CancellationError ? nil : String(describing: error))
            }
        }
    }

    func cancel() {
        guard working else { return }
        RemoteLog.info("netmirror", "Device browser verification canceled during \(stage)")
        attempt = UUID()
        job?.cancel(); job = nil
        working = false
        stopBrowser()
        message = "Verification canceled."
    }

    /// No browser navigation at launch. A saved session is restored only for a real playback request.
    /// Gets the hidden NetMirror browser ready while a show's page is open, so Play can search
    /// straight away. The same for every title; it does nothing without a saved session.
    func warmUp() {
        guard warming == nil, !working, !resolving, provider == nil || processFailed,
              (readyUntil ?? .distantPast) > .now else { return }
        warming = Task { [weak self] in
            guard let self else { return }
            self.resolving = true
            do { _ = try await self.prepareBrowser() }
            catch { if !self.rootIsQuiet || self.processFailed { self.stopBrowser() } }
            self.resolving = false
            self.warming = nil
        }
    }

    func resolveIfReady(_ media: StreamMedia) async throws -> StreamSource? {
        // Play pressed while the show page's warm-up is still running: finish that instead.
        if let warming { await warming.value }
        guard !working, !resolving else { return nil }
        resolving = true
        defer { resolving = false }
        do {
            guard try await prepareBrowser() else { return nil }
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

    /// False when there's no usable saved session.
    private func prepareBrowser() async throws -> Bool {
        guard let data = NetMirrorSessionStore.browser.read() ?? acceptedSession,
              let saved = try? JSONDecoder().decode(NetMirrorBrowserSession.self, from: data), saved.usable(),
              let origin = URL(string: saved.origin), let site = NetMirrorBrowserSite.matching(origin) else {
            readyUntil = nil; acceptedSession = nil
            return false
        }
        if provider == nil || processFailed {
            let started = ContinuousClock.now
            stopBrowser()
            let view = try await makeRoot()
            guard saved.userAgent == agent else {
                NetMirrorSessionStore.browser.write(nil); readyUntil = nil; acceptedSession = nil
                stopBrowser()
                return false
            }
            // WebKit persists HttpOnly and clearance cookies itself. Do not overwrite those
            // attributes with the provider's deliberately smaller Keychain representation.
            let current = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
            let savedToken = saved.cookies.first { $0.name == "t_hash_t" }?.value
            guard current.contains(where: { $0.name == "t_hash_t" && $0.value == savedToken && !$0.value.isEmpty &&
                $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == site.origin.host &&
                ($0.expiresDate == nil || $0.expiresDate! > .now) }) else {
                NetMirrorSessionStore.browser.write(nil); readyUntil = nil; acceptedSession = nil
                stopBrowser()
                return false
            }
            try await park(view, site: site)
            provider = makeProvider(site: site)
            RemoteLog.info("netmirror", "step session page ready: \(NetMirrorStreamProvider.milliseconds(since: started)) ms")
        }
        return true
    }

    private func check(_ ticket: UUID) throws {
        try Task.checkCancellation()
        guard attempt == ticket else { throw CancellationError() }
        if let loadFailure { throw loadFailure }
        guard !processFailed else { throw BrowserProblem(message: "The verification browser stopped. Please retry.") }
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
        loadFailure = nil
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
        // The addresses NetMirror's check may visit, from the Plush worker (the saved list if it doesn't answer).
        let fetched = await NetMirrorBrowserRoutes.refresh()
        let routes = NetMirrorBrowserRoutes.current
        RemoteLog.info("netmirror", "Check addresses \(fetched ? "from the worker" : "saved, worker unreachable"): \(routes.webHosts.joined(separator: ", "))")
        try check(ticket)
        let view = try await makeRoot()
        try check(ticket)
        browser = view
        stage = "home page"
        RemoteLog.info("netmirror", "Loading device verification home with iPhone WebKit identity")
        var home = URLRequest(url: NetMirrorBrowserSite.mobile.home)
        home.setValue("", forHTTPHeaderField: "X-Requested-With")
        home.timeoutInterval = 30
        view.load(home)
        let deadline = Date.now.addingTimeInterval(180)
        var hash = ""
        var lastReport = Date.distantPast
        while Date.now < deadline {
            try check(ticket)
            let document = (try? await view.evaluateJavaScript("({origin: location.origin, ready: document.readyState, title: document.title})")) as? [String: String]
            // Every ten seconds of waiting: where the page is and which cookies it has (names only).
            if Date.now.timeIntervalSince(lastReport) >= 10 {
                lastReport = .now
                let names = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
                    .filter { NetMirrorBrowserSite.all.map(\.origin.host).contains($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
                    .map { "\($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))/\($0.name)" }.sorted()
                RemoteLog.info("netmirror", "Verification waiting at \(view.url.map { "\($0.host ?? "?")\($0.path)" } ?? "no page") (\(document?["ready"] ?? "?")); cookies: \(names.isEmpty ? "none" : names.joined(separator: ", "))")
            }
            // A usable document can precede completion of slow advertising subresources.
            let documentReady = ["interactive", "complete"].contains(document?["ready"] ?? "")
            // The provider redirects iPhones to its web site. Its web session is issued by the
            // website after the visible check, and must use that origin's API and cookies.
            if documentReady, let origin = document?["origin"].flatMap(URL.init(string:)),
               let site = NetMirrorBrowserSite.matching(origin), site.isWeb, origin.absoluteString == site.origin.absoluteString {
                if stage != "iPhone web verification" {
                    stage = "iPhone web verification"
                    message = "Complete NetMirror's iPhone browser check below."
                    RemoteLog.info("netmirror", "Following provider iPhone redirect to \(site.origin.host ?? "web site") verification")
                }
                let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
                let title = document?["title"] ?? ""
                if cookies.contains(where: { $0.name == "t_hash_t" && !$0.value.isEmpty &&
                    $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == site.origin.host &&
                    ($0.expiresDate == nil || $0.expiresDate! > .now) }),
                    !title.localizedCaseInsensitiveContains("just a moment") {
                    try await accept(view, site: site, ticket: ticket)
                    return
                }
                try await Task.sleep(for: .seconds(1))
                continue
            }
            // Once signed in, NetMirror often skips its check and opens the site straight away with
            // a session already issued. Without this the screen just showed the site until the
            // three-minute limit and saved nothing.
            if documentReady, document?["origin"] == NetMirrorBrowserSite.mobile.origin.absoluteString,
               !(document?["title"] ?? "").localizedCaseInsensitiveContains("just a moment"),
               let html = try? await view.evaluateJavaScript("document.documentElement.outerHTML") as? String,
               StreamTools.capture(#"data-addhash\s*=\s*["']([^"']+)"#, in: html) == nil {
                let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
                if cookies.contains(where: { $0.name == "t_hash_t" && !$0.value.isEmpty &&
                    $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == NetMirrorBrowserSite.mobile.origin.host &&
                    ($0.expiresDate == nil || $0.expiresDate! > .now) }) {
                    RemoteLog.info("netmirror", "NetMirror opened without a check; validating the session it already issued")
                    try await accept(view, site: .mobile, ticket: ticket)
                    return
                }
            }
            if documentReady, document?["origin"] == NetMirrorBrowserSite.mobile.origin.absoluteString,
               let html = try? await view.evaluateJavaScript("document.documentElement.outerHTML") as? String,
               let found = StreamTools.capture(#"data-addhash\s*=\s*["']([^"']+)"#, in: html),
               let query = StreamTools.capture(#"\bQury\s*=\s*["']([^"']+)"#, in: html),
               let server = StreamTools.capture(#"\bVsite2\s*=\s*["']([^"']+)"#, in: html),
               NetMirrorVerificationPolicy.validHandshakeHost(server + "." + NetMirrorDomains.mobileHost) {
                hash = found
                let host = server + "." + NetMirrorDomains.mobileHost
                policy.handshakeHost = host
                stage = "challenge"
                let url = try StreamTools.url("https://\(host)/", [query: found, "a": "y",
                    "t": String(Int(Date.now.timeIntervalSince1970 * 1000))])
                showChallenge(url, configuration: nil)
                break
            }
            try await Task.sleep(for: .seconds(1))
        }
        guard !hash.isEmpty else { throw BrowserProblem(message: "NetMirror did not finish loading its verification page. Check your connection and try again.") }
        message = "Complete the check below. Waiting for NetMirror to confirm it."
        var accepted = false
        var lastAnswer = ""
        while Date.now < deadline {
            try check(ticket)
            try await Task.sleep(for: .seconds(2))
            var request = URLRequest(url: NetMirrorBrowserSite.mobile.origin.appending(path: "mobile/verify2.php"))
            request.httpMethod = "POST"
            var form = URLComponents()
            form.queryItems = [URLQueryItem(name: "verify", value: hash)]
            request.httpBody = form.percentEncodedQuery?.data(using: .utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            // The original page may reload after its own poll; try again when it settles.
            let answer: String
            do {
                let (data, _) = try await fetch(request, limit: 32 * 1024)
                let status = (try? StreamJSON(data: data))?["statusup"].string ?? ""
                answer = status.isEmpty ? "no status (\(data.count) bytes)" : status
                if status == "All Done" { accepted = true }
            } catch {
                try Task.checkCancellation()
                answer = "request failed; page at \(root.map(locationLabel) ?? "none")"
            }
            if answer != lastAnswer {
                lastAnswer = answer
                RemoteLog.info("netmirror", "Verification poll: \(answer)")
            }
            guard accepted else { continue }
            accepted = true
            break
        }
        guard accepted else { throw BrowserProblem(message: "NetMirror did not confirm the check before it timed out. You can try again.") }
        try await accept(view, site: .mobile, ticket: ticket)
    }

    private func accept(_ view: WKWebView, site: NetMirrorBrowserSite, ticket: UUID) async throws {
        try check(ticket)
        for view in [challenge, popup].compactMap({ $0 }) { retire(view) }
        challenge = nil; popup = nil; browser = nil
        message = "Checking the issued session with a real playlist and video sample."
        stage = "playback validation"
        try await park(view, site: site) // End the website's ad timers before accepting any session.
        try check(ticket)
        let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard let token = cookies.first(where: { $0.name == "t_hash_t" && !$0.value.isEmpty &&
            $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == site.origin.host }) else { throw StreamFailure() }
        let expires = min(token.expiresDate ?? .now.addingTimeInterval(12 * 3600), .now.addingTimeInterval(12 * 3600))
        let snapshot = NetMirrorBrowserSession(origin: site.origin.absoluteString, userAgent: agent, expires: expires,
            cookies: cookies.filter { $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == site.origin.host }.map {
                .init(name: $0.name, value: $0.value, domain: $0.domain, path: $0.path, secure: $0.isSecure, expires: $0.expiresDate)
            })
        guard snapshot.usable() else { throw StreamFailure() }
        let candidate = makeProvider(site: site, sampleMedia: true)
        let data = try JSONEncoder().encode(snapshot)
        _ = try await candidate.acceptBrowserSession(data, checking: Self.sample)
        try check(ticket)
        // Plays after this use the playlist-only check; the session is in the store now.
        provider = makeProvider(site: site); readyUntil = expires; acceptedSession = data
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
        request.setValue(NetMirrorBrowserSite.mobile.home.absoluteString, forHTTPHeaderField: "Referer")
        view.load(request)
    }

    private func park(_ view: WKWebView, site: NetMirrorBrowserSite) async throws {
        // A JSON document keeps the first party origin and cookies, without home page ad scripts.
        view.stopLoading()
        rootIsQuiet = false
        var request = URLRequest(url: try StreamTools.url(site.origin.absoluteString + site.playlistPath, ["id": "950149",
            "t": String(Int(Date.now.timeIntervalSince1970))]))
        request.setValue("", forHTTPHeaderField: "X-Requested-With")
        view.load(request)
        let deadline = Date.now.addingTimeInterval(12)
        repeat {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(100))
            if let loadFailure { throw loadFailure }
            if !view.isLoading, view.url?.host == site.origin.host, view.url?.path == site.playlistPath {
                // A challenge HTML response must never remain running invisibly.
                let contentType = try await view.evaluateJavaScript("document.contentType") as? String ?? ""
                guard !contentType.lowercased().contains("html") else { throw StreamFailure() }
                rootIsQuiet = true
                return
            }
        } while Date.now < deadline && !processFailed
        throw StreamFailure()
    }

    /// Verification samples real video to prove a new session; playback with that session then
    /// only checks the playlist, since downloading a piece took about a second before Play.
    private func makeProvider(site: NetMirrorBrowserSite, sampleMedia: Bool = false) -> NetMirrorStreamProvider {
        NetMirrorStreamProvider(origin: site.origin, apiPrefix: site.apiPrefix, store: .browser, sessionUserAgent: agent, requestedWith: "", load: { [weak self] request, limit, follow in
            guard let url = request.url else { throw StreamFailure() }
            if url.host == site.origin.host {
                guard let self else { throw StreamFailure() }
                return try await self.fetch(request, limit: limit)
            }
            // The provider attaches secret cookies only to its own origin.
            return try await StreamHTTP.load(request, limit: limit, followRedirects: follow)
        }, verify: { try await StreamTools.verifyHLS($0, sampleMedia: sampleMedia) })
    }

    private func fetch(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, NetMirrorVerificationPolicy.permitsMetadata(url),
              let site = NetMirrorBrowserSite.matching(url), let view = root, view.url?.host == url.host else { throw StreamFailure() }
        // Catalog selection is public state. HttpOnly authentication stays in WebKit's cookie jar.
        let publicCookies = (request.value(forHTTPHeaderField: "Cookie") ?? "").components(separatedBy: ";")
        // The catalog is a cookie shared by the whole browser, so requests for the same catalog
        // run together and another catalog waits until they finish.
        let catalog = publicCookies.lazy.map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("ott=") }.map { String($0.dropFirst(4)) } ?? ""
        while requestsInFlight > 0 && requestCatalog != catalog { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        requestCatalog = catalog
        requestsInFlight += 1
        defer { requestsInFlight -= 1 }
        for pair in publicCookies {
            let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, (parts[0] == "ott" && ["nf", "pv", "hs"].contains(parts[1])) ||
                (parts[0] == "hd" && parts[1] == "on") else { continue }
            if let cookie = HTTPCookie(properties: [.name: parts[0], .value: parts[1], .domain: "." + site.origin.host!, .path: "/", .secure: "TRUE"]) {
                await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            }
        }
        let headers = ["Accept": "*/*", "X-Requested-With": request.value(forHTTPHeaderField: "X-Requested-With") ?? "",
            "Content-Type": request.value(forHTTPHeaderField: "Content-Type") ?? "application/x-www-form-urlencoded"]
        let arguments: [String: Any] = ["url": url.absoluteString,
            "method": request.httpMethod ?? "GET", "body": request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "",
            "headers": headers, "referrer": site.home.absoluteString, "limit": min(limit, 512 * 1024)]
        var result: Any?
        // A request that times out or drops is tried once more. If it still fails it's reported as
        // "didn't answer", not "couldn't be reached": the provider reads that as NetMirror turning
        // the session away, and one slow search was throwing out good sessions.
        for attempt in 1...2 where result == nil {
            do { result = try await view.callAsyncJavaScript(Self.fetchScript, arguments: arguments, in: nil, contentWorld: .page) as Any }
            catch {
                try Task.checkCancellation()
                RemoteLog.info("netmirror", "Request to \(url.path) didn't answer (try \(attempt) of 2)")
            }
        }
        guard let result else { throw StreamFailure("NetMirror didn't answer in time.") }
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
                referrer});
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
        for view in [root, challenge, popup].compactMap({ $0 }) {
            retire(view)
            view.removeFromSuperview()
        }
        root = nil; challenge = nil; popup = nil; browser = nil
        pageLoading = false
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
        // NetMirror moved its mobile site to another netNN.cc address: follow it there. A session
        // saved on the old address is dropped; the check saves a new one on the new address.
        if main, working, url.scheme == "https", url.path.hasPrefix("/mobile/"), let host = url.host,
           NetMirrorDomains.moveMobile(to: host) {
            RemoteLog.info("netmirror", "NetMirror's mobile site moved to \(host); following it")
            NetMirrorSessionStore.browser.write(nil); readyUntil = nil; acceptedSession = nil
        }
        guard policy.permits(url, mainFrame: main) else {
            if main { RemoteLog.info("netmirror", "Blocked browser navigation outside verification routes: \(Self.destination(url))") }
            decisionHandler(.cancel); return
        }
        let parking = NetMirrorBrowserSite.matching(url).map { url.path == $0.playlistPath } ?? false
        if !working && (webView !== root || (main && !parking)) {
            decisionHandler(.cancel); return
        }
        // target=_blank never escapes into another app. Only the expected challenge may appear.
        if action.targetFrame == nil {
            RemoteLog.info("netmirror", "Browser link opens a new window: \(Self.destination(url))")
            showChallenge(url, configuration: nil)
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    /// Host and path only: queries can carry sign-in tokens.
    private static func destination(_ url: URL) -> String {
        "\(url.scheme ?? "?")://\(url.host ?? "?")\(url.path)"
    }

    private func locationLabel(_ view: WKWebView) -> String {
        guard let url = view.url else { return "initial page" }
        if let site = NetMirrorBrowserSite.matching(url) { return site.isWeb ? "iPhone web site (\(site.origin.host ?? "?"))" : "mobile site" }
        return "verification host"
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard owns(webView) else { return }
        if webView === browser { pageLoading = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard owns(webView) else { return }
        if webView === browser { pageLoading = false }
        RemoteLog.info("netmirror", "Browser document loaded at \(locationLabel(webView))")
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse,
           owns(webView) {
            // A 403 can contain the real human challenge and must remain visible.
            RemoteLog.info("netmirror", "Browser main document HTTP \(http.statusCode) at \(locationLabel(webView))")
            if http.statusCode == 404 || http.statusCode >= 500 {
                loadFailure = BrowserProblem(message: "NetMirror's verification page returned HTTP \(http.statusCode). Try again later.")
            }
        }
        decisionHandler(.allow)
    }

    private func navigationFailed(_ view: WKWebView, error: any Error) {
        guard owns(view) else { return }
        let error = error as NSError
        guard !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled),
              !(error.domain == "WebKitErrorDomain" && error.code == 102) else { return }
        let kind = error.domain == NSURLErrorDomain ? "network" : "browser"
        loadFailure = BrowserProblem(message: "NetMirror's page could not load (\(kind) error \(error.code)). Check your connection and retry.")
        pageLoading = false
        // NSError descriptions and userInfo can contain complete URLs. Log only the category/code.
        RemoteLog.error("netmirror", "Verification \(kind) error \(error.code) at \(locationLabel(view))")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        navigationFailed(webView, error: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        navigationFailed(webView, error: error)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Navigation is handled in the existing verification sheet; never create ad windows.
        guard let url = navigationAction.request.url else { return nil }
        RemoteLog.info("netmirror", "Browser asked for a new window: \(Self.destination(url))")
        // A sign-in window is returned to the page (it reports back through window.opener) and
        // shown in place of the page that opened it until it closes.
        if working, popup == nil, policy.permitsExtra(url) {
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.customUserAgent = agent
            view.navigationDelegate = self; view.uiDelegate = self
            view.allowsLinkPreview = false
            popup = view; browser = view
            return view
        }
        showChallenge(url, configuration: nil)
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard webView === popup else { return }
        retire(webView)
        popup = nil; browser = challenge ?? root
        RemoteLog.info("netmirror", "Sign-in window closed")
    }

    private func owns(_ view: WKWebView) -> Bool { view === root || view === challenge || view === popup }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard owns(webView) else { return }
        processFailed = true
        provider = nil
        loadFailure = BrowserProblem(message: "The verification browser stopped. Please retry.")
        RemoteLog.error("netmirror", "Verification web content process terminated")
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
    /// A session saved before this sheet opened doesn't close it.
    @State private var opened = Date.now
    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text(session.message).font(.callout).padding(.horizontal)
                if session.pageLoading { ProgressView().accessibilityLabel("Loading verification page") }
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
        // Saved: close by itself, after a moment to show the message.
        .task(id: session.savedAt) {
            guard let saved = session.savedAt, saved > opened else { return }
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { dismiss() }
        }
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
