import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main struct DownloadRecoveryChecks {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static func main() async throws {
        let now = Date(timeIntervalSince1970: 100)
        for code in [-1001, -1005, -1009] {
            var state = DownloadRecovery()
            let failure = DownloadFailure(error: NSError(domain: NSURLErrorDomain, code: code))
            for (i, delay) in [2.0, 8.0, 30.0].enumerated() {
                try expect(state.receive(failure, resource: "file.ts", background: false, now: now) == .retry, "transient error must retry")
                try expect(state.retries["file.ts"]?.count == i + 1 && state.retries["file.ts"]?.notBefore == now.addingTimeInterval(delay), "bounded exponential delay")
            }
            try expect(state.receive(failure, resource: "file.ts", background: true) == .waitForForeground, "background retry exhaustion preserves the record")
            state.activate()
            try expect(state.retries.isEmpty && !state.waitingForForeground, "foreground resumes a parked record")
        }
        for status in [408, 429, 500, 502, 503, 504] {
            var state = DownloadRecovery()
            try expect(state.receive(.init(status: status, retryAfter: 12), resource: "file.ts", background: true, now: now) == .retry, "HTTP transient recovery")
            try expect(state.retries["file.ts"]?.notBefore == now.addingTimeInterval(12), "honor Retry-After")
            state.succeeded("file.ts"); try expect(state.retries.isEmpty, "successful resource clears its retry budget")
        }
        for status in [401, 403, 410] {
            var state = DownloadRecovery()
            try expect(state.receive(.init(status: status), resource: "file.ts", background: true) == .waitForForeground && state.needsRefresh, "expired signing must wait for a safe source refresh")
            let saved = try JSONDecoder().decode(DownloadRecovery.self, from: JSONEncoder().encode(state))
            try expect(saved.needsRefresh && saved.waitingForForeground && saved.lastFailure?.status == status, "refresh intent and diagnostics survive relaunch")
            state.activate()
            try expect(state.receive(.init(status: status), resource: "file.ts", background: false) == .refresh, "foreground refresh")
            _ = state.receive(.init(status: status), resource: "file.ts", background: false)
            try expect(state.receive(.init(status: status), resource: "file.ts", background: false) == .fail, "persistent auth failure is bounded")
        }
        var permanent = DownloadRecovery()
        try expect(permanent.receive(.init(status: 404), resource: "file.ts", background: false) == .fail, "do not loop on permanent missing files")
        let interrupted = DownloadFailure(error: NSError(domain: NSURLErrorDomain, code: -997))
        try expect(permanent.receive(interrupted, resource: "file.ts", background: true) == .waitForForeground, "daemon disconnection is not a failed record")
        try expect(DownloadRecovery.retryAfter("9999") == 300 && DownloadRecovery.retryAfter("nonsense") == nil, "cap server retry hints")
        for lang in ["en", "ko", "ja", "es", "fr", "de", "pt"] {
            try expect(DownloadRecovery.audioLanguage(type: "movie", original: lang, override: nil) == lang, "film original language preference")
        }
        try expect(DownloadRecovery.audioLanguage(type: "tv", original: "es", override: nil) == "en", "other TV behavior unchanged")
        try expect(DownloadRecovery.audioLanguage(type: "movie", original: "es", override: "en") == "en", "explicit override wins")

        let old = DownloadPlan(entry: "index.m3u8", hls: true, height: 720, playlists: ["index.m3u8": "#EXTM3U\nfile0.ts"], resources: [.init(name: "file0.ts", url: URL(string: "https://cdn.example/a.ts?token=old&expires=1&rendition=720")!, headers: [:], kind: .segment)])
        let fresh = DownloadPlan(entry: old.entry, hls: true, height: 720, playlists: old.playlists, resources: [.init(name: "file0.ts", url: URL(string: "https://cdn.example/a.ts?rendition=720&expires=2&token=fresh")!, headers: [:], kind: .segment)])
        try expect(fresh.canReuseFiles(from: old), "new signing preserves compatible file identity")
        let other = DownloadPlan(entry: fresh.entry, hls: true, height: 720, playlists: fresh.playlists, resources: [.init(name: "file0.ts", url: URL(string: "https://cdn.example/new-encode.ts?token=fresh")!, headers: [:], kind: .segment)])
        try expect(!other.canReuseFiles(from: old), "different encodes must not reuse saved segments")
        var shifted = fresh; shifted.playlists["index.m3u8"] = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:9\nfile0.ts"
        try expect(!shifted.canReuseFiles(from: old), "different timeline must not reuse saved segments")
        try await MainActor.run {
            let events = DownloadBackgroundEvents(); var called = 0
            events.attach { called += 1 }; events.didFinish(); try expect(called == 1, "normal background completion")
            events.didFinish(); events.attach { called += 1 }; try expect(called == 2, "event before handler race")
            events.attach { called += 1 }; events.attach { called += 1 }; events.didFinish(); try expect(called == 4, "every attached completion invoked once")
        }
        print("PASS: transient backoff, auth refresh, background parking/relaunch, bounded retries, safe plan identity, original film audio, completion handler ordering")
    }
}
