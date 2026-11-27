import Foundation
import Network

/// A playback-scoped HTTP relay bound exclusively to the phone's loopback interface.
/// The serial queue owns every mutable property. Video bodies are streamed with backpressure.
final class MediaRelay: @unchecked Sendable {
    struct Started: Sendable { let url: URL; let qualityURLs: [Int: URL] }
    struct Resource {
        var url: URL
        var kind: StreamResourceKind
        var headers: [String: String]
        var cached: Data? = nil
        var generated: String? = nil
        var qualityRoot = false
        /// A provider's separate subtitle file, timed from the start of playback.
        var sidecar = false
    }
    fileprivate let queue = DispatchQueue(label: "Plush.MediaRelay", qos: .userInitiated)
    private let listener: NWListener
    private let source: StreamSource
    private var offlineDirectory: URL?
    private var offlineEntry: String?
    private var download: DownloadPlayback?
    private let prefix = "/" + UUID().uuidString + "/"
    private var resources: [String: Resource] = [:]
    private var paths: [String: String] = [:]
    private var connections: [UUID: RelayConnection] = [:]
    private var ready: CheckedContinuation<Started, any Error>?
    private var stopped = false
    private var root = ""
    private var startupTimeout: DispatchWorkItem?
    /// Where the video's own clock starts, read from its first segment when subtitles are first asked for.
    private var videoStart: Task<Int64, Never>?
    private var offlineStart: Int64?
    /// The first requests a partly downloaded video's player makes, logged to see where it waits.
    private var noted = 0
    private func note(_ line: String) {
        guard noted < 40 else { return }
        noted += 1
        Task { @MainActor in RemoteLog.info("relay", "partial download request: " + line) }
    }

    init(source: StreamSource) throws {
        self.source = source
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }
    /// Saved HLS is served exclusively from disk; no upstream fallback or signed URL survives.
    convenience init(offlineDirectory: URL, entry: String) throws {
        let file = try DownloadFiles.file(entry, in: offlineDirectory)
        try self.init(source: StreamSource(provider: "Downloaded", url: file, hls: true, headers: [:]))
        self.offlineDirectory = offlineDirectory
        offlineEntry = entry
    }
    convenience init(download: DownloadPlayback) throws {
        try self.init(source: StreamSource(provider: "Downloaded", url: URL(fileURLWithPath: "/" + download.entry), hls: download.hls, headers: [:]))
        self.download = download; offlineEntry = download.entry
    }
    deinit {
        listener.cancel()
        let remaining = Array(connections.values)
        queue.async { for client in remaining { client.close() } }
    }
    func start() async throws -> Started {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !stopped else { continuation.resume(throwing: CancellationError()); return }
                    ready = continuation
                    listener.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                    let timeout = DispatchWorkItem { [weak self] in self?.shutdown(StreamFailure("The local player could not start.")) }
                    startupTimeout = timeout; queue.asyncAfter(deadline: .now() + 5, execute: timeout)
                    listener.start(queue: queue)
                }
            }
        } onCancel: { self.stop() }
    }
    func stop() { queue.async { [self] in shutdown(CancellationError()) } }
    private func stateChanged(_ state: NWListener.State) {
        guard !stopped else { return }
        switch state {
        case .ready:
            do {
                guard let port = listener.port else { throw StreamFailure() }
                let base = URL(string: "http://127.0.0.1:\(port.rawValue)")!
                if let offlineEntry { root = prefix + (offlineEntry.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? offlineEntry) } else { root = try prepare() }
                var qualityURLs: [Int: URL] = [:]
                for quality in source.qualities {
                    let path: String
                    if source.hls, let master = quality.master {
                        path = try prepareHLS(master, base: quality.url)
                    } else {
                        path = try register(quality.url, kind: source.hls ? .playlist : .video, headers: quality.headers)
                        if source.hls { resources[path]?.qualityRoot = true }
                    }
                    qualityURLs[quality.height] = URL(string: path, relativeTo: base)!.absoluteURL
                }
                let continuation = ready; ready = nil
                startupTimeout?.cancel(); startupTimeout = nil
                continuation?.resume(returning: Started(url: URL(string: root, relativeTo: base)!.absoluteURL, qualityURLs: qualityURLs))
            } catch { shutdown(error) }
        case .failed(let error): shutdown(error)
        default: break
        }
    }
    private func register(_ url: URL, kind: StreamResourceKind, headers: [String: String]? = nil) throws -> String {
        _ = try StreamTools.mediaURL(url.absoluteString)
        let key = kind.rawValue + ":" + url.absoluteString
        if let path = paths[key] { return path }
        guard resources.count < 20000 else { throw StreamFailure("This stream has too many resources.") }
        let extensionName = url.pathExtension.lowercased()
        let suffix = kind == .playlist ? "m3u8" : kind == .subtitle ? "vtt" : kind == .key ? "bin"
            : kind == .video ? "mp4" : ["mp4", "m4s", "cmfv", "cmfa"].contains(extensionName) ? extensionName : "ts"
        let path = prefix + UUID().uuidString + "." + suffix
        paths[key] = path; resources[path] = Resource(url: url, kind: kind, headers: headers ?? source.headers)
        if kind == .playlist, let generated = source.playlists[url] {
            // Rewrite on demand: registering a master must not eagerly expand every
            // language and quality into thousands of unused segment resources.
            resources[path]?.generated = generated
        }
        return path
    }
    private func prepare() throws -> String {
        guard source.hls else { return try register(source.url, kind: .video) }
        if !source.playlists.isEmpty,
           let chosen = source.qualities.sorted(by: { $0.height < $1.height }).last(where: { $0.height <= 720 }) ?? source.qualities.min(by: { $0.height < $1.height }),
           let master = chosen.master {
            return try prepareHLS(master, base: chosen.url)
        }
        guard let original = source.master else { throw StreamFailure() }
        return try prepareHLS(original, base: source.url)
    }
    private func prepareHLS(_ original: String, base: URL) throws -> String {
        var master = try rewrite(original, base: base)
        let mediaPath = try register(base, kind: .playlist)
        resources[mediaPath]?.cached = Data(master.utf8)
        if !source.subtitles.isEmpty, source.duration > 0 {
            var tracks: [String] = []
            for (i, sub) in source.subtitles.prefix(3).enumerated() {
                let path = try register(sub.url, kind: .subtitle, headers: sub.headers)
                resources[path]?.sidecar = true
                let virtual = URL(string: "https://plush.invalid/\(prefix)sub-\(i).m3u8")!
                let playlist = try register(virtual, kind: .playlist)
                let duration = source.duration
                resources[playlist]?.cached = Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(Int(ceil(duration)))\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:\(duration),\n\(path)\n#EXT-X-ENDLIST\n".utf8)
                let label = sub.label.replacingOccurrences(of: #"["\r\n]"#, with: "", options: .regularExpression)
                tracks.append("#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"plush-subs\",NAME=\"\(label)\",LANGUAGE=\"\(sub.language)\",DEFAULT=NO,AUTOSELECT=YES,URI=\"\(playlist)\"")
            }
            if !master.contains("#EXT-X-STREAM-INF:") { master = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-STREAM-INF:BANDWIDTH=3000000\n\(mediaPath)\n" }
            master = master.components(separatedBy: "\n").map {
                $0.hasPrefix("#EXT-X-STREAM-INF:") ? $0.replacingOccurrences(of: #",?SUBTITLES="[^"]*""#, with: "", options: .regularExpression) + ",SUBTITLES=\"plush-subs\"" : $0
            }.joined(separator: "\n")
            master = master.replacingOccurrences(of: "#EXTM3U", with: "#EXTM3U\n" + tracks.joined(separator: "\n"))
            let root = try register(URL(string: "https://plush.invalid/\(prefix)master-\(UUID().uuidString).m3u8")!, kind: .playlist)
            resources[root]?.cached = Data(master.utf8); return root
        }
        return mediaPath
    }
    /// Reads the first video segment once and shares the answer with every subtitle track.
    private func videoStartTask() -> Task<Int64, Never> {
        if let videoStart { return videoStart }
        let segment = source.firstSegment, headers = source.headers, provider = source.provider
        let task = Task<Int64, Never> {
            guard let segment else {
                await RemoteLog.info("subtitles", "\(provider): video start unknown (no plain segment); subtitles keep their file's times")
                return 0
            }
            do {
                let data = try await StreamTools.sample(segment, headers: headers, bytes: 64 * 1024)
                if let pts = StreamTools.firstPTS(data) {
                    await RemoteLog.info("subtitles", "\(provider): video clock starts at \(String(format: "%.3f", Double(pts) / 90_000)) s; subtitles aligned to it")
                    return pts
                }
                await RemoteLog.info("subtitles", "\(provider): first segment isn't MPEG-TS; subtitles keep their file's times")
            } catch {
                await RemoteLog.warning("subtitles", "\(provider): couldn't read the first video segment; subtitles keep their file's times", details: String(describing: error))
            }
            return 0
        }
        videoStart = task
        return task
    }
    /// For a download's separate subtitle file, the start of its saved video's clock.
    private func offlineSidecarStart(_ name: String, in directory: URL) -> Int64? {
        func read(_ name: String) -> String? {
            (try? DownloadFiles.file(name, in: directory)).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        func uris(_ text: String) -> [String] {
            text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }.map { $0.removingPercentEncoding ?? $0 }
        }
        guard let sidecar = read("sidecar.m3u8"), uris(sidecar).first == name else { return nil }
        if let offlineStart { return offlineStart }
        var start: Int64 = 0
        if let entry = offlineEntry, let master = read(entry.removingPercentEncoding ?? entry) {
            let playlist = master.contains("#EXT-X-STREAM-INF:") ? uris(master).first.flatMap(read) : master
            if let playlist,
               !playlist.components(separatedBy: .newlines).contains(where: { $0.hasPrefix("#EXT-X-KEY:") && !$0.contains("METHOD=NONE") }),
               let first = uris(playlist).first, let file = try? DownloadFiles.file(first, in: directory),
               let handle = try? FileHandle(forReadingFrom: file) {
                defer { try? handle.close() }
                start = (try? handle.read(upToCount: 64 * 1024)).flatMap { StreamTools.firstPTS($0) } ?? 0
            }
        }
        offlineStart = start
        return start
    }
    private func rewrite(_ text: String, base: URL) throws -> String {
        try StreamPlaylist.rewrite(text, base: base) { try self.register($0, kind: $1) }
    }
    private func accept(_ connection: NWConnection) {
        guard !stopped, connections.count < 24 else { connection.cancel(); return }
        let client = RelayConnection(connection: connection, relay: self)
        connections[client.id] = client
        client.start()
    }
    fileprivate func remove(_ id: UUID) { connections.removeValue(forKey: id) }
    private func shutdown(_ error: any Error) {
        guard !stopped else { return }; stopped = true
        startupTimeout?.cancel(); startupTimeout = nil
        videoStart?.cancel(); videoStart = nil
        let continuation = ready; ready = nil; continuation?.resume(throwing: error)
        listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil; listener.cancel()
        for client in Array(connections.values) { client.close() }
        download?.close(); download = nil
        connections.removeAll(); resources.removeAll(); paths.removeAll()
    }
    fileprivate func serve(_ path: String, client: RelayConnection, method: String, range: String?) {
        if let download {
            guard !stopped, path.hasPrefix(prefix) else { client.reply(404); return }
            let name = String(path.dropFirst(prefix.count))
            if let data = download.document(name) {
                note("playlist \(name) (\(data.count) bytes, \(String(decoding: data, as: UTF8.self).components(separatedBy: "#EXTINF").count - 1) pieces\(String(decoding: data, as: UTF8.self).contains("#EXT-X-ENDLIST") ? ", ended" : ""))")
                client.reply(200, type: "application/vnd.apple.mpegurl", data: data, head: method == "HEAD")
            } else if let file = download.file(name) {
                note("file \(name)\(range.map { " range \($0)" } ?? "")")
                client.streamFile(file.url, method: method, range: range, growing: download.hls ? nil : download)
            } else { note("missing \(name)"); client.reply(404) }
            return
        }
        if let offlineDirectory {
            guard !stopped, path.hasPrefix(prefix), let file = try? DownloadFiles.file(String(path.dropFirst(prefix.count)), in: offlineDirectory),
                  file.lastPathComponent != "plan.json", FileManager.default.fileExists(atPath: file.path) else { client.reply(404); return }
            if file.pathExtension.lowercased() == "vtt", let start = offlineSidecarStart(file.lastPathComponent, in: offlineDirectory),
               let text = try? String(contentsOf: file, encoding: .utf8) {
                client.reply(200, type: "text/vtt; charset=utf-8", data: Data(StreamPlaylist.remap(text, start: start).utf8), head: method == "HEAD")
                return
            }
            client.streamFile(file, method: method, range: range); return
        }
        guard !stopped, let resource = resources[path] else { client.reply(404); return }
        if resource.kind == .playlist || resource.kind == .subtitle {
            let mime = resource.kind == .playlist ? "application/vnd.apple.mpegurl" : "text/vtt; charset=utf-8"
            if let data = resource.cached { client.reply(200, type: mime, data: data, head: method == "HEAD"); return }
            if let generated = resource.generated {
                do {
                    let data = Data(try rewrite(generated, base: resource.url).utf8)
                    resources[path]?.cached = data
                    resources[path]?.generated = nil
                    client.reply(200, type: mime, data: data, head: method == "HEAD")
                } catch { client.reply(502) }
                return
            }
            let clock = resource.sidecar ? videoStartTask() : nil
            client.work = Task { [weak self, weak client] in
                do {
                    let raw = try await StreamTools.text(resource.url, headers: resource.headers)
                    let start = await clock?.value ?? 0
                    try Task.checkCancellation()
                    self?.queue.async { [weak self, weak client] in
                        guard let self, let client, !client.closed, !self.stopped else { return }
                        do {
                            let text: String
                            if resource.qualityRoot && raw.contains("#EXT-X-STREAM-INF:") {
                                let root = try self.prepareHLS(raw, base: resource.url)
                                guard let body = self.resources[root]?.cached else { throw StreamFailure() }
                                text = String(decoding: body, as: UTF8.self)
                            } else {
                                text = try resource.kind == .subtitle ? StreamPlaylist.webVTT(raw, start: start) : self.rewrite(raw, base: resource.url)
                            }
                            if resource.kind == .playlist && !raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") { throw StreamFailure() }
                            let data = Data(text.utf8)
                            if resource.kind == .subtitle || raw.contains("#EXT-X-ENDLIST") || raw.contains("#EXT-X-STREAM-INF:") { self.resources[path]?.cached = data }
                            client.reply(200, type: mime, data: data, head: method == "HEAD")
                        } catch { client.reply(502) }
                    }
                } catch { self?.queue.async { [weak client] in client?.reply(502) } }
            }
        } else {
            client.stream(resource, method: method, range: range)
        }
    }
}

/// Each HTTP request has one upstream task. Suspends between writes to prevent read-ahead.
private final class RelayConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let id = UUID()
    private let connection: NWConnection
    private weak var relay: MediaRelay?
    private let queue: DispatchQueue
    fileprivate var closed = false
    fileprivate var work: Task<Void, Never>?
    private var input = Data()
    private var session: URLSession?
    private var upstream: URLSessionDataTask?
    private var method = "GET"
    private var mime = "application/octet-stream"
    private var sentHeaders = false
    private var pendingWrites = 0
    private var pendingBytes = 0
    private var upstreamDone = false
    private var timer: DispatchWorkItem?
    private var file: FileHandle?
    private var fileRemaining: Int64 = 0
    private var growing: DownloadPlayback?
    private var fileOffset: Int64 = 0
    init(connection: NWConnection, relay: MediaRelay) { self.connection = connection; self.relay = relay; queue = relay.queue }
    fileprivate func start() {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }; if case .cancelled = state { self?.close() }
        }
        connection.start(queue: queue)
        let timer = DispatchWorkItem { [weak self] in self?.close() }; self.timer = timer
        queue.asyncAfter(deadline: .now() + 10, execute: timer)
        receive()
    }
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if let data { self.input.append(data) }
            guard self.input.count <= 16384 else { self.reply(431); return }
            if let end = self.input.range(of: Data("\r\n\r\n".utf8)) {
                self.timer?.cancel(); self.timer = nil
                let text = String(decoding: self.input[..<end.lowerBound], as: UTF8.self)
                self.input.removeAll(keepingCapacity: false)
                self.handle(text)
                self.monitorDisconnect()
            } else if complete || error != nil { self.close() } else { self.receive() }
        }
    }
    private func monitorDisconnect() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in self?.close() }
    }
    private func handle(_ text: String) {
        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count == 3, ["GET", "HEAD"].contains(String(first[0])) else { reply(405); return }
        method = String(first[0])
        guard let path = String(first[1]).removingPercentEncoding else { reply(404); return }
        guard path.hasPrefix("/"), !path.contains("?"), !path.contains("..") else { reply(404); return }
        var range: String?
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            guard range == nil else { reply(416); return }
            range = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }
        if let range, range.range(of: #"^bytes=(?:\d+-\d*|-\d+)$"#, options: .regularExpression) == nil { reply(416); return }
        relay?.serve(path, client: self, method: method, range: range)
    }
    fileprivate func reply(_ code: Int, type: String = "text/plain", data: Data = Data(), head: Bool = false) {
        guard !closed, !sentHeaders else { close(); return }
        sentHeaders = true
        let header = "HTTP/1.1 \(code) \(Self.reason(code))\r\nContent-Type: \(type)\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + (head ? Data() : data), completion: .contentProcessed { [weak self] _ in self?.close() })
    }
    fileprivate func stream(_ resource: MediaRelay.Resource, method: String, range: String?) {
        var request = URLRequest(url: resource.url)
        request.httpMethod = method; request.allHTTPHeaderFields = resource.headers
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(StreamTools.userAgent, forHTTPHeaderField: "User-Agent")
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        request.timeoutInterval = 30
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.timeoutIntervalForResource = 6 * 60 * 60
        let delegates = OperationQueue(); delegates.maxConcurrentOperationCount = 1; delegates.underlyingQueue = queue
        let session = URLSession(configuration: config, delegate: self, delegateQueue: delegates)
        self.session = session
        mime = resource.kind == .key ? "application/octet-stream" : resource.kind == .video || ["mp4", "m4s", "cmfv", "cmfa"].contains(resource.url.pathExtension.lowercased()) ? "video/mp4" : "video/mp2t"
        let task = session.dataTask(with: request); upstream = task; task.resume()
    }
    /// One 64 KB chunk per completed socket write; seeking uses ordinary HTTP byte ranges.
    fileprivate func streamFile(_ url: URL, method: String, range: String?, growing: DownloadPlayback? = nil) {
        self.growing = growing
        let length = growing?.file(url.lastPathComponent)?.total ?? DownloadFiles.size(url)
        guard let selected = DownloadFiles.range(range, length: length) else {
            let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(length)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sentHeaders = true
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] _ in self?.close() }); return
        }
        do {
            let handle = try FileHandle(forReadingFrom: url); file = handle
            try handle.seek(toOffset: UInt64(selected.start)); fileRemaining = selected.count
            fileOffset = selected.start
            let ext = url.pathExtension.lowercased()
            let type = ext == "m3u8" ? "application/vnd.apple.mpegurl" : ext == "vtt" ? "text/vtt; charset=utf-8"
                : ext == "key" ? "application/octet-stream" : ext == "aac" ? "audio/aac" : ["mp4", "m4s", "cmfa", "cmfv"].contains(ext) ? "video/mp4" : "video/mp2t"
            let status = range == nil ? 200 : 206
            var header = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Type: \(type)\r\nContent-Length: \(selected.count)\r\nAccept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n"
            if range != nil { header += "Content-Range: bytes \(selected.start)-\(selected.start + selected.count - 1)/\(length)\r\n" }
            header += "\r\n"; sentHeaders = true
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if error != nil || method == "HEAD" { self.close() } else { self.sendFileChunk() }
            })
        } catch { close() }
    }
    private func sendFileChunk() {
        guard !closed, fileRemaining > 0, let file else { close(); return }
        do {
            let available = growing?.file(growing?.entry ?? "")?.available ?? (fileOffset + fileRemaining)
            if growing != nil && fileOffset >= available {
                let timer = DispatchWorkItem { [weak self] in self?.sendFileChunk() }
                self.timer = timer; queue.asyncAfter(deadline: .now() + 0.25, execute: timer)
                return
            }
            let data = try file.read(upToCount: Int(min(64 * 1024, fileRemaining, available - fileOffset))) ?? Data()
            guard !data.isEmpty else { close(); return }
            fileRemaining -= Int64(data.count)
            fileOffset += Int64(data.count)
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if error != nil { self.close() } else { self.sendFileChunk() }
            })
        } catch { close() }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard !closed, let response = response as? HTTPURLResponse, [200, 206, 416].contains(response.statusCode) else { completionHandler(.cancel); reply(502); return }
        var header = "HTTP/1.1 \(response.statusCode) \(Self.reason(response.statusCode))\r\nContent-Type: \(mime)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        for name in ["Content-Length", "Content-Range", "Accept-Ranges"] {
            if let value = response.value(forHTTPHeaderField: name), !value.contains("\r"), !value.contains("\n") { header += "\(name): \(value)\r\n" }
        }
        header += "\r\n"; sentHeaders = true
        send(Data(header.utf8))
        if method == "HEAD" || response.statusCode == 416 { upstreamDone = true; completionHandler(.cancel) }
        else { completionHandler(.allow) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !closed else { return }
        // The delegate can have a few callbacks already queued when suspension takes effect.
        guard pendingBytes + data.count <= 1024 * 1024 else { close(); return }
        dataTask.suspend(); send(data, resume: dataTask)
    }
    private func send(_ data: Data, resume task: URLSessionDataTask? = nil) {
        pendingWrites += 1; pendingBytes += data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            self.pendingWrites -= 1; self.pendingBytes -= data.count
            if error != nil { self.close(); return }
            task?.resume()
            if self.upstreamDone && self.pendingWrites == 0 { self.close() }
        })
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        upstreamDone = true
        if !sentHeaders, !closed { reply(502); return }
        if pendingWrites == 0 { close() }
    }
    fileprivate func close() {
        guard !closed else { return }; closed = true
        timer?.cancel(); timer = nil; work?.cancel(); work = nil
        upstream?.cancel(); upstream = nil
        session?.invalidateAndCancel(); session = nil
        try? file?.close(); file = nil
        growing = nil
        connection.stateUpdateHandler = nil; connection.cancel()
        relay?.remove(id)
    }
    private static func reason(_ code: Int) -> String {
        switch code { case 200: "OK"; case 206: "Partial Content"; case 404: "Not Found"; case 405: "Method Not Allowed"; case 416: "Range Not Satisfiable"; case 431: "Request Header Fields Too Large"; default: "Bad Gateway" }
    }
}
