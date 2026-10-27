import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// swiftc StreamSupport.swift VidSrcDecoder.swift VidSrcStreamProvider.swift VidSrcChecks.swift
/// --live samples remote HLS; --captured PATH compares an optional local research capture.
@main struct VidSrcChecks {
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static func rejects(_ message: String, _ action: () throws -> Void) throws {
        do { try action() } catch { return }
        throw StreamFailure("CHECK FAILED: accepted " + message)
    }
    static func leb(_ value: Int) -> [UInt8] {
        var value = value, result: [UInt8] = []
        repeat { let byte = UInt8(value & 127); value >>= 7; result.append(byte | (value > 0 ? 128 : 0)) } while value > 0
        return result
    }
    static func signed(_ value: Int) -> [UInt8] {
        var value = value, result: [UInt8] = []
        while true {
            let byte = UInt8(value & 127); value >>= 7
            let done = (value == 0 && byte & 64 == 0) || (value == -1 && byte & 64 != 0)
            result.append(byte | (done ? 0 : 128)); if done { return result }
        }
    }
    static func module(key: [UInt8], maskAt: Int) -> Data {
        let mask = Array(UInt8(32)...UInt8(63)), hidden = zip(key, mask).map { $0 ^ $1 }
        var body: [UInt8] = [1, 16, 0x7f]
        for (index, value) in [1634760805, 857760878, 2036477234, 1797285236].enumerated() {
            body += [0x41] + signed(value) + [0x21, UInt8(index + 2)]
        }
        for index in 0..<8 {
            body += [0x41] + signed(index * 4) + [0x28, 2, 0]
            body += [0x41] + signed(maskAt + index * 4) + [0x28, 2, 0, 0x73, 0x21, UInt8(index + 6)]
        }
        body += [0x0b]
        let code = [UInt8(1)] + leb(body.count) + body
        var data = [UInt8(2), 0, 0x41, 0, 0x0b, 32] + hidden
        data += [0, 0x41] + signed(maskAt) + [0x0b, 32] + mask
        return Data([0, 97, 115, 109, 1, 0, 0, 0, 10] + leb(code.count) + code + [11] + leb(data.count) + data)
    }
    static let media = StreamMedia(type: "tv", id: 1396, title: "Breaking Bad", aliases: ["Breaking Bad"], year: 2008,
                                   language: "en", countries: ["US"], anime: false, season: 1, episode: 1)

    actor Fixture {
        var calls: [String] = [], checked = 0
        let mode: Int
        init(_ mode: Int = 0) { self.mode = mode }
        func load(_ request: URLRequest, _ limit: Int) throws -> Data {
            let url = request.url!, path = url.path
            calls.append(path)
            if CommandLine.arguments.contains("--trace") { print("FIXTURE HTTP: " + path) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems ?? []
            func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
            let object: [String: Any]
            switch path {
            case "/vs_src.php":
                try require(value("type") == "tv" && value("id") == "1396" && value("season") == "1" && value("episode") == "1", "exact episode lookup")
                object = ["src": "https://player.example/embed/tv/1396/1/1?vs=fixture"]
            case "/embed/tv/1396/1/1":
                let player = mode == 1 ? "https://other.example/embed/player/tv/1396/1/1" : "/embed/player/tv/1396/1/1?vs=fixture"
                return Data(("window.CFG = " + String(decoding: try JSONSerialization.data(withJSONObject: ["playerUrl": player]), as: UTF8.self) + ";").utf8)
            case "/embed/player/tv/1396/1/1":
                let config: [String: Any] = ["mediaType": "tv", "tmdb": "1396", "season": 1, "episode": mode == 2 ? 2 : 1,
                                              "streamBase": "https://data.vidsrc.sh/api.php?type=tv&tmdb=1396", "apiToken": "once"]
                return Data(("window.CONFIG = " + String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self) + ";").utf8)
            case "/api.php":
                try require(value("api_token") == "once", "single use API token forwarded")
                try require(value("season") == "1" && value("episode") == "1" && value("stream_urls") != nil, "TV streamBase expanded to the requested episode")
                let key = [UInt8](repeating: 0, count: 32), nonce = [UInt8](repeating: 0, count: 12)
                let urls = "https://cdn.example/broken.m3u8?token=__TOKEN__\nhttps://cdn.example/master.m3u8?token=__TOKEN__\n"
                let encrypted = try VidSrcDecoder.chacha20(Array(urls.utf8), key: key, nonce: nonce)
                object = ["status_code": "200", "data": ["stream_urls": Data(nonce + encrypted).base64EncodedString()],
                          "default_subs": [["code": "eng", "lang": "English", "url": "https://captions.example/en.vtt"]],
                          "vs": ["wasm": module(key: key, maskAt: 4096).base64EncodedString()]]
            case "/generate.php": object = ["token": "fixture-token"]
            default: throw StreamFailure("Unexpected fixture request")
            }
            let data = try JSONSerialization.data(withJSONObject: object)
            try require(data.count <= limit, "bounded response")
            return data
        }
        func verify(_ source: StreamSource) throws -> StreamSource {
            checked += 1
            try require(source.hls && source.provider == "VidSrc", "native HLS source")
            try require(source.headers["Referer"] == "https://player.example/" && source.headers["Origin"] == "https://player.example", "CDN headers preserved")
            try require(source.url.query == "token=fixture-token", "CDN token applied")
            if source.url.path == "/broken.m3u8" { throw StreamFailure() }
            return source
        }
        func counts() -> (Int, Int) { (calls.filter { $0 == "/generate.php" }.count, checked) }
    }

    static func main() async {
        do { try await run() }
        catch {
            if let error = error as? StreamFailure { print(error.message) }
            else { print("FAIL: \(type(of: error))") }
            exit(1)
        }
    }
    static func run() async throws {
        let zeros = [UInt8](repeating: 0, count: 32)
        let block = try VidSrcDecoder.chacha20([UInt8](repeating: 0, count: 64), key: zeros, nonce: Array(zeros.prefix(12)))
        let hex = block.map { String(format: "%02x", $0) }.joined()
        try require(hex == "76b8e0ada0f13d90405d6ae55386bd28bdd219b8a08ded1aa836efcc8b770dc7da41597c5157488d7724e03fb8d84a376a43b8f41518a11cc387b669b2ee6586", "RFC 8439 zero key test vector")
        let key = Array(UInt8(0)...UInt8(31))
        for at in [512, 2688, 4096] {
            if CommandLine.arguments.contains("--trace") { print("DECODER TABLE: \(at)") }
            try require(VidSrcDecoder.key(module(key: key, maskAt: at)) == key, "rotating mask table position")
        }
        let wasm = module(key: key, maskAt: 512)
        for count in 0..<wasm.count { try rejects("truncated module") { _ = try VidSrcDecoder.key(wasm.prefix(count)) } }
        if CommandLine.arguments.contains("--trace") { print("DECODER TRUNCATION PASS") }
        try rejects("oversize module") { _ = try VidSrcDecoder.key(Data(repeating: 0, count: 131073)) }
        try rejects("invalid ciphertext") { _ = try VidSrcDecoder.decode("invalid", module: wasm) }
        try rejects("HTML token") { _ = try VidSrcStreamProvider.token(Data("<html>blocked</html>".utf8)) }
        try require(VidSrcStreamProvider.token(Data("\"token123\"".utf8)) == "token123", "JSON string CDN token")
        print("PASS: ChaCha20 vector and decoder input checks")
        let fixture = Fixture()
        let source = try await VidSrcStreamProvider(load: { try await fixture.load($0, $1) }, verify: { try await fixture.verify($0) }).resolve(media)
        try require(source.url.path == "/master.m3u8", "failed CDN source falls back")
        try require(source.subtitles.first?.language == "en", "provider subtitle sidecars preserved")
        let counts = await fixture.counts()
        try require(counts == (1, 2), "same host token reused while each source is verified")
        for mode in 1...2 {
            let fixture = Fixture(mode)
            do {
                _ = try await VidSrcStreamProvider(load: { try await fixture.load($0, $1) }).resolve(media)
                throw StreamFailure("CHECK FAILED: accepted wrong player host or episode")
            } catch let error as StreamFailure { try require(!error.message.hasPrefix("CHECK FAILED:"), error.message) }
        }
        let pending = Task {
            try await VidSrcStreamProvider(load: { _, _ in try await Task.sleep(for: .seconds(10)); throw StreamFailure() }).resolve(media)
        }
        try await Task.sleep(for: .milliseconds(20)); let canceled = Date.now; pending.cancel()
        do { _ = try await pending.value; throw StreamFailure("CHECK FAILED: ignored cancellation") }
        catch is CancellationError {}
        try require(Date.now.timeIntervalSince(canceled) < 1, "cancellation releases resolution promptly")
        print("PASS: ChaCha20 vector, rotating decoder tables, malformed input, native source flow, exact episode, token reuse, CDN fallback, cancellation")

        if let index = CommandLine.arguments.firstIndex(of: "--captured") {
            let root = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let response = try StreamJSON(data: Data(contentsOf: root.appendingPathComponent("streams.json")))
            let urls = try VidSrcDecoder.decode(response["data"]["stream_urls"].string, module: Data(contentsOf: root.appendingPathComponent("decoder.wasm")))
            let expected = try StreamJSON(data: Data(contentsOf: root.appendingPathComponent("decoded.json")))["data"]["stream_urls"].array.map(\.string)
            try require(urls == expected, "native decoder matches real provider WebAssembly output")
            print("PASS: native decoder matches captured provider output")
        }
        if CommandLine.arguments.contains("--live") {
            var cases = [media]
            var movie = media; movie.type = "movie"; movie.id = 27205; movie.title = "Inception"; cases.insert(movie, at: 0)
            var anime = media; anime.id = 127532; anime.title = "Solo Leveling"; cases.append(anime)
            var failed = 0
            for target in cases {
                let start = Date.now
                do {
                    let provider = VidSrcStreamProvider(load: { request, limit in
                        let data = try await StreamHTTP.load(request, limit: limit).0
                        if CommandLine.arguments.contains("--trace") { print("LIVE HTTP: \(request.url!.host ?? "")\(request.url!.path), \(data.count) bytes") }
                        return data
                    })
                    let source = try await provider.resolve(target)
                    let master = source.master ?? ""
                    try require(master.hasPrefix("#EXTM3U") && source.duration > 300, "real HLS and full episode duration")
                    let heights = master.components(separatedBy: "\n").compactMap { StreamTools.capture(#"RESOLUTION=\d+x(\d+)"#, in: $0) }
                    print("PASS LIVE: \(target.title), HLS heights \(heights.joined(separator: ",")), \(Int(source.duration)) seconds, \(String(format: "%.1f", Date.now.timeIntervalSince(start))) seconds to resolve")
                } catch {
                    failed += 1
                    // Network errors can carry signed URLs; print only the error type.
                    print("FAIL LIVE: \(target.title), \(type(of: error)), \(String(format: "%.1f", Date.now.timeIntervalSince(start))) seconds")
                    if let failure = error as? StreamFailure { print(failure.message) }
                }
            }
            try require(failed == 0, "live native stream samples")
        }
    }
}
