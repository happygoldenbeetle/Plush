import Foundation

/// NSError context is useful remotely; signed addresses, cookies and resume blobs are not.
enum DownloadDiagnostics {
    static func error(_ error: any Error, depth: Int = 0) -> String {
        let ns = error as NSError
        guard depth < 6 else { return "\(ns.domain) \(ns.code)" }
        let info = ns.userInfo.sorted { $0.key < $1.key }.map { key, value in
            let sensitive = ["authorization", "cookie", "token", "password", "secret", "resumedata"].contains { key.lowercased().contains($0) }
            let rendered: String
            if sensitive { rendered = "<redacted>" }
            else if let underlying = value as? NSError { rendered = self.error(underlying, depth: depth + 1) }
            else if let data = value as? Data { rendered = "<\(data.count) bytes>" }
            else { rendered = redact(String(describing: value)) }
            return "\(key): \(rendered)"
        }.joined(separator: "\n")
        return "\(ns.domain) (\(ns.code)): \(redact(ns.localizedDescription))\n\(info)"
    }
    private static func redact(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>\"\)]+"#) else { return text }
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result), var url = URLComponents(string: String(result[range])), url.query != nil else { continue }
            url.query = "redacted"; url.fragment = nil
            result.replaceSubrange(range, with: url.string ?? "<redacted URL>")
        }
        return result
    }
}

/// Codable's synthesized decode normally requires a new nonoptional field even with a default.
@propertyWrapper struct DownloadEstimateFlag: Codable, Sendable {
    var wrappedValue: Bool
    init(wrappedValue: Bool = false) { self.wrappedValue = wrappedValue }
    init(from decoder: any Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Bool.self) }
    func encode(to encoder: any Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(wrappedValue) }
}
extension KeyedDecodingContainer {
    func decode(_ type: DownloadEstimateFlag.Type, forKey key: Key) throws -> DownloadEstimateFlag {
        try decodeIfPresent(type, forKey: key) ?? DownloadEstimateFlag()
    }
}
