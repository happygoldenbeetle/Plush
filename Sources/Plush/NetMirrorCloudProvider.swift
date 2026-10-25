import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Cloud rebuilds the generated playlist graph; metadata matching remains on this device.
/// No account, provider session, or administrative credential is sent to the Worker.
actor NetMirrorCloudProvider {
    typealias Transport = @Sendable (URLRequest, Int, Bool) async throws -> (Data, HTTPURLResponse)
    static let shared = NetMirrorCloudProvider()
    private let url: URL
    private let load: Transport
    private let verify: @Sendable (StreamSource) async throws -> StreamSource
    private var unavailableUntil: [String: Date] = [:]

    init(url: URL = URL(string: "https://plush-netmirror-session.plush-abdullah1215x.workers.dev/v1/rebuild")!,
         load: @escaping Transport = { try await StreamHTTP.load($0, limit: $1, followRedirects: $2) },
         verify: @escaping @Sendable (StreamSource) async throws -> StreamSource = { try await NetMirrorCloudProvider.verifyVideo($0) }) {
        self.url = url; self.load = load; self.verify = verify
    }

    private struct Input: Encodable { let id: String; let catalog: String; let master: String }
    private struct Output: Decodable {
        struct Quality: Decodable { let height: Int; let url: String; let master: String }
        let version: Int; let id: String; let catalog: String; let duration: Double
        let url: String; let master: String; let qualities: [Quality]; let playlists: [String: String]
    }

    func resolve(id: String, catalog: String, master: String) async throws -> StreamSource? {
        guard url.scheme == "https", url.host?.hasSuffix(".workers.dev") == true,
              let first = master.components(separatedBy: .newlines).first(where: { $0.contains("TYPE=AUDIO") }),
              let uri = StreamTools.capture(#"URI="([^"]+)""#, in: first), let host = URL(string: uri)?.host,
              (unavailableUntil[host] ?? .distantPast) <= .now else { return nil }
        let started = Date.now
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
            let data = try encoder.encode(Input(id: id, catalog: catalog, master: master))
            guard data.count <= 128 * 1024 else { return nil }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 9)
            request.httpMethod = "POST"; request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Plush/1.0", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await load(request, 4 * 1024 * 1024, false)
            try Task.checkCancellation()
            guard response.statusCode == 200 else { throw StreamFailure("Cloud rebuild unavailable") }
            let source = try Self.decode(bytes, id: id, catalog: catalog)
            let checked = try await verify(source)
            try Task.checkCancellation()
            unavailableUntil[host] = nil
            log("Cloud reconstruction ready in \(String(format: "%.1f", Date.now.timeIntervalSince(started))) seconds; device video sample verified")
            return checked
        } catch {
            try Task.checkCancellation()
            if unavailableUntil.count >= 64 { unavailableUntil.removeAll() }
            unavailableUntil[host] = .now.addingTimeInterval(60)
            log("Cloud reconstruction unavailable for this CDN; keeping device reconstruction")
            return nil
        }
    }

    static func decode(_ bytes: Data, id: String, catalog: String) throws -> StreamSource {
        let output = try JSONDecoder().decode(Output.self, from: bytes)
        let root = "https://plush.invalid/netmirror/\(catalog)/\(id)/"
        guard output.version == 1, output.id == id, output.catalog == catalog,
              output.url == root + "master.m3u8", output.master.hasPrefix("#EXTM3U"),
              output.duration.isFinite, output.duration > 300, output.duration <= 300_000,
              !output.qualities.isEmpty, output.qualities.count <= 3, output.playlists.count <= 30,
              Set(output.qualities.map(\.height)).count == output.qualities.count else { throw StreamFailure() }
        let headers = ["User-Agent": NetMirrorCDNProvider.userAgent, "Referer": "https://net52.cc/", "Accept": "*/*"]
        var playlists: [URL: String] = [:]
        for (address, text) in output.playlists {
            let url = try StreamTools.mediaURL(address)
            let virtual = address.hasPrefix(root) && ["480-video.m3u8", "720-video.m3u8", "1080-video.m3u8"].contains(url.lastPathComponent)
            let audio = url.host?.range(of: #"^(?:[sf][0-9]+\.)?freecdn[0-9]+\.top$"#, options: .regularExpression) != nil
                && url.path.range(of: "^/(?:[sf][0-9]+\\.freecdn[0-9]+\\.top/)?files/\(id)/a/[0-9]+/[0-9]+\\.m3u8$", options: .regularExpression) != nil
            guard (virtual || audio), text.hasPrefix("#EXTM3U"), text.contains("#EXT-X-ENDLIST"), text.utf8.count <= 2 * 1024 * 1024 else { throw StreamFailure() }
            playlists[url] = text
        }
        let qualities = try output.qualities.map { quality -> StreamQuality in
            guard [480, 720, 1080].contains(quality.height), quality.url == root + "\(quality.height)-master.m3u8",
                  quality.master.hasPrefix("#EXTM3U"), quality.master.contains(root + "\(quality.height)-video.m3u8"),
                  playlists[URL(string: root + "\(quality.height)-video.m3u8")!] != nil else { throw StreamFailure() }
            return StreamQuality(height: quality.height, url: try StreamTools.mediaURL(quality.url), headers: headers, master: quality.master)
        }.sorted { $0.height < $1.height }
        return StreamSource(provider: "NetMirror", url: try StreamTools.mediaURL(output.url), hls: true,
                            headers: headers, master: output.master, duration: output.duration, qualities: qualities, playlists: playlists)
    }

    private static func verifyVideo(_ source: StreamSource) async throws -> StreamSource {
        guard let quality = source.qualities.last(where: { $0.height <= 720 }) ?? source.qualities.first else { throw StreamFailure() }
        let video = quality.url.deletingLastPathComponent().appendingPathComponent("\(quality.height)-video.m3u8")
        guard let text = source.playlists[video],
              let segment = text.components(separatedBy: .newlines).first(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else { throw StreamFailure() }
        let bytes = try await StreamTools.sample(StreamTools.mediaURL(segment), headers: source.headers)
        guard NetMirrorCDNProvider.isTransportStream(bytes) else { throw StreamFailure() }
        return source
    }

    private func log(_ message: String) {
        #if canImport(UIKit)
        Task { @MainActor in RemoteLog.info("netmirror", message) }
        #endif
    }
}
