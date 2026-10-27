import Foundation
import WebKit
import UIKit

enum KissStreamProvider {
    static func resolve(_ media: StreamMedia) async throws -> StreamSource {
        let origin = "https://kisskh.co"
        let headers = ["Referer": origin + "/"]
        let queries = StreamTitleSearch.queries(media, suffix: media.season > 1 ? " Season \(media.season)" : "")
        var matches: [StreamJSON] = []
        var lastError: (any Error)?
        for query in queries {
            try Task.checkCancellation()
            let found: StreamJSON
            do {
                found = try await StreamTools.json(StreamTools.url(origin + "/api/DramaList/Search", ["q": query, "type": "0"]), headers: headers)
            } catch { try Task.checkCancellation(); lastError = error; continue }
            matches = found.array.filter {
                let title = $0["title"].string
                let namedSeason = StreamTools.capture(#"\b(?:season|s)\s*(\d+)\b"#, in: title).flatMap(Int.init)
                guard media.season > 1 ? namedSeason == media.season : namedSeason == nil || namedSeason == 1 else { return false }
                return StreamTitleSearch.matches(title, media: media)
            }
            if !matches.isEmpty { break }
        }
        if let lastError { throw lastError }
        for match in matches.prefix(4) {
            let detail = try await StreamTools.json(StreamTools.url(origin + "/api/DramaList/Drama/" + match["id"].string, ["isq": "false"]), headers: headers)
            if (media.language == "ko" || media.countries.contains("KR")) && detail["country"].string != "South Korea" { continue }
            guard let ep = detail["episodes"].array.first(where: { $0["number"].double == Double(media.episode) }) else { continue }
            let slug = detail["title"].string.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
            let page = try StreamTools.url(origin + "/Drama/\(slug)/Episode-\(media.episode)", ["id": detail["id"].string, "ep": ep["id"].string, "page": "0", "pageSize": "100"])
            let result = try await KissTokenPage.resolve(page: page, episodeID: ep["id"].string)
            var urls = Set<String>()
            for key in ["Video", "Video_tmp", "ThirdParty"] {
                let value = result.video[key].string
                guard value.contains(".m3u8"), urls.insert(value).inserted, let url = try? StreamTools.mediaURL(value) else { continue }
                do {
                    var source = try await StreamTools.verifyHLS(StreamSource(provider: "KissKH", url: url, hls: true, headers: headers))
                    source.subtitles = result.subtitles.filter { $0["label"].string.localizedCaseInsensitiveContains("english") }.prefix(1).compactMap {
                        guard let url = try? StreamTools.mediaURL($0["src"].string) else { return nil }
                        return StreamSubtitle(language: "en", label: "English", url: url, headers: headers)
                    }
                    return source
                } catch { try Task.checkCancellation() }
            }
        }
        throw StreamFailure()
    }
}

/// Token generation only. Network rules block media, even if a page script tries to autoplay.
@MainActor final class KissTokenPage: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    struct Result: Sendable { var video: StreamJSON; var subtitles: [StreamJSON] }
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<Result, any Error>?
    private var timeout: Task<Void, Never>?
    private var settle: Task<Void, Never>?
    private var video: StreamJSON?
    private var subtitles: [StreamJSON] = []
    private let episodeID: String
    private var done = false
    private static var rules: WKContentRuleList?

    private init(episodeID: String) { self.episodeID = episodeID }
    static func resolve(page: URL, episodeID: String) async throws -> Result {
        let worker = KissTokenPage(episodeID: episodeID)
        let rules: WKContentRuleList
        if let cached = Self.rules { rules = cached }
        else {
            // WebKit's url-filter has no alternation (a|b): a rule using it fails the whole list
            // (WKError 6), so each media extension is its own rule.
            guard let compiled = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "PlushTokensWithoutMedia-v2", encodedContentRuleList: #"""
            [
              {"trigger":{"url-filter":".*","resource-type":["media","image","font"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"\\.m3u8([?].*)?$"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"\\.mp4([?].*)?$"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"\\.m4s([?].*)?$"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"\\.ts([?].*)?$"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"\\.mp3([?].*)?$"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"\\.aac([?].*)?$"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://","unless-domain":["kisskh.co","*.kisskh.co","cloudflare.com","*.cloudflare.com"]},"action":{"type":"block"}}
            ]
            """#) else { throw StreamFailure("The provider could not be opened safely.") }
            rules = compiled
            Self.rules = rules
        }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                worker.continuation = continuation
                worker.start(page, rules: rules)
            }
        } onCancel: { Task { @MainActor in worker.finish(.failure(CancellationError())) } }
    }
    private func start(_ page: URL, rules: WKContentRuleList) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsInlineMediaPlayback = false
        config.allowsAirPlayForMediaPlayback = false
        config.userContentController.add(rules)
        config.userContentController.add(self, name: "plushToken")
        config.userContentController.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: -4, y: -4, width: 2, height: 2), configuration: config)
        web.customUserAgent = StreamTools.userAgent
        web.navigationDelegate = self
        web.isUserInteractionEnabled = false
        // A live view avoids WebKit suspending the page before it can return its API response.
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.addSubview(web)
        webView = web
        web.load(URLRequest(url: page))
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(18))
            guard !Task.isCancelled else { return }
            self?.finish(.failure(StreamFailure("This provider could not resolve a stream without embedded playback.")))
        }
    }
    private func finish(_ result: Swift.Result<Result, any Error>) {
        guard !done else { return }; done = true
        timeout?.cancel(); timeout = nil; settle?.cancel(); settle = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "plushToken")
        webView?.configuration.userContentController.removeAllUserScripts()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview(); webView = nil
        let continuation = continuation; self.continuation = nil
        continuation?.resume(with: result)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !done, message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == "kisskh.co",
              let body = message.body as? [String: String], let url = body["url"], let text = body["text"], text.utf8.count <= 512 * 1024,
              let data = text.data(using: .utf8), let value = try? StreamJSON(data: data) else { return }
        if url.contains("/api/Sub/\(episodeID)") { subtitles = value.array }
        if url.contains("/api/DramaList/Episode/\(episodeID).png"), !value["Video"].string.isEmpty || !value["Video_tmp"].string.isEmpty {
            video = value
            if settle == nil {
                settle = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled, let self, let video = self.video else { return }
                    self.finish(.success(Result(video: video, subtitles: self.subtitles)))
                }
            }
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = navigationAction.request.url
        let allowed = url?.scheme == "https" && ["kisskh.co", "challenges.cloudflare.com"].contains(url?.host ?? "")
        return allowed && navigationAction.targetFrame != nil ? .allow : .cancel
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(.failure(error)) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(StreamFailure())) }

    // Capture JSON responses, never play video to discover a URL or extract a token.
    private static let script = #"""
    (() => {
      const deny = () => Promise.reject(new Error('Embedded playback disabled'));
      Object.defineProperty(HTMLMediaElement.prototype, 'play', {value: deny, configurable: false});
      if (window.MediaSource) Object.defineProperty(MediaSource.prototype, 'addSourceBuffer', {value: () => {throw Error('Embedded media disabled')}, configurable: false});
      window.open = () => null;
      const blocked = u => /\.(m3u8|mp4|m4s|ts|mp3|aac)(?:\?|$)/i.test(String(u));
      const report = (url, text) => {
        if (/\/api\/(DramaList\/Episode|Sub)\//.test(url) && text.length < 524288)
          window.webkit.messageHandlers.plushToken.postMessage({url, text});
      };
      const originalFetch = window.fetch;
      window.fetch = async function(input, init) {
        const url = typeof input === 'string' ? input : input.url;
        if (blocked(url)) throw Error('Embedded media disabled');
        const r = await originalFetch.apply(this, arguments);
        if (/\/api\/(DramaList\/Episode|Sub)\//.test(r.url)) r.clone().text().then(t => report(r.url,t)).catch(() => {});
        return r;
      };
      const open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        if (blocked(url)) throw Error('Embedded media disabled');
        this.addEventListener('load', () => {try {
          report(this.responseURL, this.responseType === 'json' ? JSON.stringify(this.response) : this.responseText);
        } catch (_) {}});
        return open.apply(this, arguments);
      };
    })();
    """#
}
