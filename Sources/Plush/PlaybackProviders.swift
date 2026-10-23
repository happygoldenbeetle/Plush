import Foundation
import Observation

/// Availability belongs to one exact movie or episode, not an entire provider's catalog.
/// Verified sources stay in memory briefly; signed URLs are never persisted or logged.
@MainActor @Observable final class PlaybackProviders {
    enum Status { case unchecked, checking, available, unverified }
    struct Option {
        let name: String
        let detail: String
    }
    struct Verified {
        let media: StreamMedia
        let source: StreamSource
        let checked: Date
    }
    private(set) var media: StreamMedia?
    private(set) var current = ""
    private(set) var statuses: [String: Status] = [:]
    private(set) var checking = false
    private var hasDownload = false
    private var cache: [String: Verified] = [:]
    private var generation = 0
    private let resolve: @Sendable (String, StreamMedia) async throws -> StreamSource
    private let now: @Sendable () -> Date
    private let ttl: TimeInterval

    init(ttl: TimeInterval = 60, now: @escaping @Sendable () -> Date = { .now },
         resolve: @escaping @Sendable (String, StreamMedia) async throws -> StreamSource) {
        self.ttl = ttl
        self.now = now
        self.resolve = resolve
    }

    var options: [Option] {
        let names = (hasDownload ? ["Downloaded"] : []) + (media?.providers ?? [])
        return names.map { name in
            let detail: String
            if name == current { detail = "Current" }
            else if name == "Downloaded" { detail = "Saved on this device" }
            else {
                switch statuses[name] ?? .unchecked {
                case .unchecked: detail = "Not checked"
                case .checking: detail = "Checking…"
                case .unverified: detail = "Couldn't verify · tap to retry"
                case .available:
                    if let verified = cached(name), verified.media.isKorean, !verified.source.hasNativeEnglishSubtitles {
                        detail = "Available · no native English subtitles"
                    } else { detail = cached(name) == nil ? "Check again" : "Available" }
                }
            }
            return Option(name: name, detail: detail)
        }
    }

    func configure(media: StreamMedia?, current: String) {
        if let media {
            if let old = self.media, Self.identity(old) != Self.identity(media) {
                cancelChecks()
                cache.removeAll()
                statuses.removeAll()
                hasDownload = false
            }
            self.media = media
        }
        self.current = current
        if current == "Downloaded" { hasDownload = true }
        statuses[current] = .available
    }

    private static func identity(_ media: StreamMedia) -> String {
        "\(media.type):\(media.id):\(media.season):\(media.episode)"
    }

    func cached(_ provider: String) -> Verified? {
        guard let value = cache[provider], now().timeIntervalSince(value.checked) < ttl else { return nil }
        return value
    }

    func cancelChecks() {
        generation += 1
        checking = false
        for name in statuses.keys where statuses[name] == .checking { statuses[name] = .unchecked }
    }

    func invalidate(_ provider: String) {
        cache[provider] = nil
        statuses[provider] = .unverified
    }

    /// Sequential, bounded resolver probes only after the viewer opens settings.
    func check() async {
        guard !checking, let media else { return }
        checking = true
        let id = generation
        defer { if generation == id { checking = false } }
        for name in media.providers where name != current {
            guard !Task.isCancelled, generation == id else { return }
            if cached(name) != nil { continue }
            statuses[name] = .checking
            do {
                let source = try await resolve(name, media)
                try Task.checkCancellation()
                guard generation == id else { return }
                cache[name] = Verified(media: media, source: source, checked: now())
                statuses[name] = .available
            } catch {
                guard generation == id else { return }
                if Task.isCancelled { statuses[name] = .unchecked; return }
                cache[name] = nil
                statuses[name] = .unverified
            }
        }
    }
}
