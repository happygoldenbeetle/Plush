import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A prepared provider session is available to guests as well as signed-in users.
/// This request never reads account credentials or sends an account token.
enum NetMirrorSessionBroker {
    typealias Transport = @Sendable (URLRequest, Int, Bool) async throws -> (Data, HTTPURLResponse)

    private static var configuredURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "NetMirrorSessionBroker") as? String).flatMap(URL.init(string:))
    }

    static func fetch(url: URL? = configuredURL,
                      timeout: Duration = .seconds(4),
                      load: @escaping Transport = { try await StreamHTTP.load($0, limit: $1, followRedirects: $2) }) async -> Data? {
        guard let url, url.scheme == "https", url.host?.hasSuffix(".workers.dev") == true else { return nil }
        return await withTaskGroup(of: Data?.self) { group in
            group.addTask {
                do {
                    try Task.checkCancellation()
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
                    request.setValue("Plush/1.0", forHTTPHeaderField: "User-Agent")
                    let (data, response) = try await load(request, 32 * 1024, false)
                    return response.statusCode == 200 ? data : nil
                } catch { return nil }
            }
            group.addTask { try? await Task.sleep(for: timeout); return nil }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
