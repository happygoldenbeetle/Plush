import Foundation
import Observation

/// Which of a title's sources have the film or episode that's playing, for the player's Source
/// menu. Each source is asked with a small lookup (no video), all at once, and the answers are
/// remembered for half an hour so reopening the same episode doesn't ask again.
@MainActor @Observable final class SourceAvailability {
    enum State: Equatable { case checking, available, missing }

    private(set) var states: [String: State] = [:]
    @ObservationIgnored private var media: StreamMedia?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Answers by title, episode and source, kept across players while the app runs.
    private static var remembered: [String: (available: Bool, at: Date)] = [:]
    private static let memory: TimeInterval = 30 * 60
    /// KissKH needs a hidden web page to look anything up, so it's listed without a check.
    private static let unchecked: Set<String> = ["KissKH"]

    /// Whether answers for `media` are still coming in.
    func checking(_ media: StreamMedia) -> Bool {
        self.media.map(Self.key) == Self.key(media) && states.values.contains(.checking)
    }

    /// The sources to list for `media`, in its usual order: the one playing and those that have it.
    func listed(_ media: StreamMedia, current: String) -> [String] {
        let known = self.media.map(Self.key) == Self.key(media)
        return media.providers.filter { $0 == current || (known && states[$0] == .available) }
    }

    /// Lists what's already known for `media` without asking anyone: the one playing, sources
    /// that aren't checked, and answers from the last half hour. Returns the sources still to ask.
    @discardableResult
    func showKnown(_ media: StreamMedia, current: String) -> [String] {
        if let old = self.media, Self.key(old) != Self.key(media) { cancel(); states = [:] }
        self.media = media
        states[current] = .available
        Self.remember(media, current, available: true)
        var unknown: [String] = []
        for provider in media.providers where provider != current {
            if Self.unchecked.contains(provider) { states[provider] = .available; continue }
            if let known = Self.recall(media, provider) { states[provider] = known ? .available : .missing; continue }
            if states[provider] != .checking { unknown.append(provider) }
        }
        return unknown
    }

    /// Starts checking `media`'s other sources, unless they're already known. `current` is the one
    /// playing, which plainly has it.
    func check(_ media: StreamMedia, current: String) {
        let pending = showKnown(media, current: current)
        for provider in pending { states[provider] = .checking }
        guard !pending.isEmpty else { return }
        let title = media.type == "tv" ? "\(media.title) S\(media.season) E\(media.episode)" : media.title
        let previous = task
        task = Task { [weak self] in
            await previous?.value
            await withTaskGroup(of: (String, Bool?, Double).self) { group in
                for provider in pending {
                    group.addTask {
                        let started = Date.now
                        let found = try? await Self.lookup(provider, media)
                        return (provider, found, Date.now.timeIntervalSince(started))
                    }
                }
                for await (provider, found, seconds) in group {
                    guard let self, !Task.isCancelled, let current = self.media, Self.key(current) == Self.key(media) else { continue }
                    let time = String(format: "%.1f", seconds)
                    if let found {
                        self.states[provider] = found ? .available : .missing
                        Self.remember(media, provider, available: found)
                        RemoteLog.info("sources", "\(title): \(provider) \(found ? "has it" : "doesn't have it") (\(time) s)")
                    } else {
                        // Couldn't tell (no connection, timed out): hidden for now, asked again next time.
                        self.states[provider] = .missing
                        RemoteLog.info("sources", "\(title): couldn't check \(provider) (\(time) s)")
                    }
                }
            }
        }
    }

    /// A source that has the title but wouldn't play it: off the list until it's asked again.
    func markMissing(_ provider: String) {
        guard let media else { return }
        states[provider] = .missing
        Self.remembered[Self.key(media) + "|" + provider] = nil
    }

    func cancel() {
        task?.cancel()
        task = nil
        for (provider, state) in states where state == .checking { states[provider] = nil }
    }

    /// One source's answer, within 15 seconds; throws when it can't tell.
    nonisolated private static func lookup(_ provider: String, _ media: StreamMedia) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                switch provider {
                case "VixSrc": return try await VixStreamProvider.isAvailable(media)
                case "MovieBox": return try await MovieBoxStreamProvider().isAvailable(media)
                case "NetMirror": return try await NetMirrorStreamProvider.shared.isAvailable(media)
                case "VidSrc": return try await VidSrcStreamProvider().isAvailable(media)
                default: return true
                }
            }
            group.addTask { try await Task.sleep(for: .seconds(15)); throw StreamFailure("Timed out") }
            defer { group.cancelAll() }
            guard let found = try await group.next() else { throw StreamFailure() }
            return found
        }
    }

    private static func key(_ media: StreamMedia) -> String {
        "\(media.type)-\(media.id)-\(media.season)-\(media.episode)"
    }

    private static func recall(_ media: StreamMedia, _ provider: String) -> Bool? {
        guard let entry = remembered[key(media) + "|" + provider], Date.now.timeIntervalSince(entry.at) < memory else { return nil }
        return entry.available
    }

    private static func remember(_ media: StreamMedia, _ provider: String, available: Bool) {
        remembered[key(media) + "|" + provider] = (available, .now)
    }
}
