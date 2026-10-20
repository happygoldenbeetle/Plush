import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Private, durable recovery state. Never put signed addresses in diagnostics or the UI record.
struct DownloadFailure: Codable, Sendable {
    var status: Int?
    var domain: String?
    var code: Int?
    var retryAfter: TimeInterval?
    var detail: String?
    var details: String?

    init(status: Int, retryAfter: TimeInterval? = nil) { self.status = status; self.retryAfter = retryAfter }
    init(error: any Error) {
        let error = error as NSError
        details = DownloadDiagnostics.error(error)
        domain = error.domain; code = error.code
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSURLErrorDomain {
            domain = underlying.domain; code = underlying.code
        }
    }
    init(detail: String) { self.detail = detail }
    var expired: Bool { status.map { [401, 403, 410].contains($0) } ?? false }
    var transient: Bool {
        if let status { return [408, 425, 429].contains(status) || (500...599).contains(status) }
        return domain == NSURLErrorDomain && [-1001, -1003, -1004, -1005, -1006, -1009, -1018, -1019, -1020].contains(code ?? 0)
    }
    var interrupted: Bool { domain == NSURLErrorDomain && [-997, -999].contains(code ?? 0) }
    var message: String {
        if let detail { return detail }
        if let status { return "The source returned HTTP \(status)." }
        return "The transfer stopped (\(domain ?? "network") \(code ?? 0))."
    }
}

struct DownloadRecovery: Codable, Sendable {
    struct Retry: Codable, Sendable { var count: Int; var notBefore: Date }
    enum Action: Equatable { case retry, refresh, waitForForeground, fail }
    var retries: [String: Retry] = [:]
    var expiryCounts: [String: Int] = [:]
    var needsRefresh = false
    var waitingForForeground = false
    var refreshFailures = 0
    var refreshNotBefore: Date?
    var lastFailure: DownloadFailure?

    /// A delayed URLSession task, not an in-process sleep, owns a transfer retry in background.
    mutating func receive(_ failure: DownloadFailure, resource: String, background: Bool, now: Date = .now) -> Action {
        lastFailure = failure
        if failure.expired {
            expiryCounts[resource, default: 0] += 1
            guard expiryCounts[resource, default: 0] <= 3 else { return .fail }
            needsRefresh = true
            waitingForForeground = background
            return background ? .waitForForeground : .refresh
        }
        if failure.interrupted && background { waitingForForeground = true; return .waitForForeground }
        if failure.transient || failure.interrupted {
            let count = retries[resource, default: Retry(count: 0, notBefore: now)].count + 1
            if count <= 3 {
                let delays: [TimeInterval] = [2, 8, 30]
                let delay = max(delays[count - 1], min(300, failure.retryAfter ?? 0))
                retries[resource] = Retry(count: count, notBefore: now.addingTimeInterval(delay))
                return .retry
            }
            if background { waitingForForeground = true; return .waitForForeground }
        }
        return .fail
    }
    mutating func succeeded(_ resource: String) { retries[resource] = nil; expiryCounts[resource] = nil }
    mutating func activate() {
        if waitingForForeground { retries = [:]; refreshFailures = 0; refreshNotBefore = nil }
        waitingForForeground = false
    }
    static func audioLanguage(type: String, original: String, override: String?) -> String {
        if let override, !override.isEmpty { return override }
        if ["ko", "ja"].contains(original) || type == "movie" && !original.isEmpty { return original }
        return "en"
    }
    static func retryAfter(_ value: String?, now: Date = .now) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value) { return max(0, min(300, seconds)) }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, min(300, $0.timeIntervalSince(now))) }
    }
}

/// handles both event orderings and delivers each UIKit completion exactly once.
@MainActor final class DownloadBackgroundEvents {
    private var finished = false
    private var completions: [() -> Void] = []
    func attach(_ completion: @escaping () -> Void) { completions.append(completion); drain() }
    func didFinish() { finished = true; drain() }
    private func drain() {
        guard finished, !completions.isEmpty else { return }
        finished = false
        let callbacks = completions; completions = []
        for completion in callbacks { completion() }
    }
}
