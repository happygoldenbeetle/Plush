import SwiftUI

/// A problem talking to the update server, worded for the person holding the phone.
struct UpdateError: Error, Equatable {
    let title: String
    let detail: String

    static let noServer = UpdateError(
        title: "No update server set",
        detail: "Enter your laptop's address under Settings → Update server."
    )

    static let sideStoreMissing = UpdateError(
        title: "Couldn't open SideStore",
        detail: "Make sure SideStore is installed on this iPhone, then try again."
    )

    /// Turns a networking/decoding failure while fetching `file` into a readable message.
    static func from(_ error: Error, file: String, host: String) -> UpdateError {
        if let error = error as? UpdateError { return error }

        if error is DecodingError {
            return UpdateError(title: "\(file) has a mistake", detail: "It isn't in the format Velvet expects. Re-run publish.sh.")
        }

        if let error = error as? URLError {
            switch error.code {
            case .cannotConnectToHost:
                return UpdateError(
                    title: "Your computer isn't answering",
                    detail: "Nothing is listening at \(host). Start serve.ps1 on the laptop and allow Python through Windows Firewall."
                )
            case .timedOut:
                return UpdateError(
                    title: "Your computer took too long",
                    detail: "\(host) didn't reply in time. Check both devices are on the same Wi-Fi and that Windows Firewall allows Python."
                )
            case .notConnectedToInternet:
                return UpdateError(
                    title: "Can't reach the local network",
                    detail: "Turn on Wi-Fi, and allow Velvet in Settings → Privacy & Security → Local Network."
                )
            case .cannotFindHost, .dnsLookupFailed:
                return UpdateError(
                    title: "Server address not found",
                    detail: "\(host) doesn't exist on this network. Your laptop's IP may have changed — update it below."
                )
            case .networkConnectionLost:
                return UpdateError(
                    title: "Connection dropped",
                    detail: "The Wi-Fi connection to \(host) was interrupted. Try again."
                )
            default:
                return UpdateError(title: "Network error", detail: error.localizedDescription)
            }
        }

        return UpdateError(title: "Something went wrong", detail: error.localizedDescription)
    }

    static func httpStatus(_ code: Int, file: String) -> UpdateError {
        switch code {
        case 404:
            UpdateError(title: "No published build", detail: "\(file) isn't on the server yet. Run publish.sh on the laptop.")
        default:
            UpdateError(title: "Server error", detail: "The server answered \(code) for \(file).")
        }
    }
}

/// Talks to the update server running on the laptop (see serve.ps1 / publish.sh).
/// `version.json` describes the latest published build; newer builds are installed through SideStore.
@MainActor
@Observable
final class UpdateService {
    struct RemoteVersion: Decodable {
        let build: Int
        let version: String
        let notes: String?
        let ipa: String
    }

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, build: Int, notes: String?)
        case failed(UpdateError)
    }

    private(set) var status: Status = .idle
    /// Set when handing the update to SideStore fails; the UI shows it as an alert.
    var installError: UpdateError?
    /// The build whose "Update available" popup was answered with Later, so it isn't asked again.
    var dismissedBuild: Int?
    /// File name of the latest .ipa on the server, from version.json.
    private var latestIPA: String?

    /// Address in use: the one typed in Settings, else the one publish.sh baked into the build.
    private(set) var serverURL: URL?
    /// Address publish.sh baked into Info.plist (HGUpdateServer).
    let defaultServerURL: URL?
    /// True when the user typed their own address in Settings.
    var isUsingCustomServer: Bool { UserDefaults.standard.string(forKey: Self.serverKey) != nil }
    let currentBuild: Int
    let currentVersion: String

    /// Also where RemoteLog sends the app's logs.
    static let serverKey = "HGServerOverride"
    /// Settings › App › Check Automatically: look for a new build each time the app opens (on by default).
    static let autoCheckKey = "VelvetAutoUpdateCheck"
    static var checksAutomatically: Bool { UserDefaults.standard.object(forKey: autoCheckKey) as? Bool ?? true }
    private static let defaultPort = 8080

    private var host: String { serverURL.map(Self.displayAddress) ?? "your computer" }

    init(bundle: Bundle = .main) {
        let info = bundle.infoDictionary ?? [:]
        defaultServerURL = (info["HGUpdateServer"] as? String).flatMap(URL.init(string:))
        serverURL = UserDefaults.standard.string(forKey: Self.serverKey).flatMap(URL.init(string:)) ?? defaultServerURL
        currentBuild = Int(info["CFBundleVersion"] as? String ?? "") ?? 0
        currentVersion = info["CFBundleShortVersionString"] as? String ?? "?"
    }

    /// "192.168.1.6:8080" style text for showing/editing an address.
    static func displayAddress(_ url: URL) -> String {
        guard let host = url.host() else { return url.absoluteString }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    /// Accepts "192.168.1.6", "192.168.1.6:8080" or "http://192.168.1.6:8080"; returns nil if it isn't usable.
    static func parseAddress(_ text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard var components = URLComponents(string: text),
              components.scheme == "http" || components.scheme == "https",
              let host = components.host, !host.isEmpty, !host.contains(" ") else { return nil }
        if components.port == nil { components.port = defaultPort }
        components.path = ""
        components.query = nil
        return components.url
    }

    /// Switches to a typed address (or back to the build's default when `text` is nil) and re-checks.
    /// Returns false when the text isn't a valid address.
    @discardableResult
    func setServer(_ text: String?) async -> Bool {
        if let text {
            guard let url = Self.parseAddress(text) else { return false }
            UserDefaults.standard.set(url.absoluteString, forKey: Self.serverKey)
            serverURL = url
        } else {
            UserDefaults.standard.removeObject(forKey: Self.serverKey)
            serverURL = defaultServerURL
        }
        latestIPA = nil
        await checkForUpdates()
        return true
    }

    /// `manual` is Settings' Check for Updates: it asks again about a build that got a Later.
    func checkForUpdates(manual: Bool = false) async {
        if manual { dismissedBuild = nil }
        guard let serverURL else {
            status = .failed(.noServer)
            return
        }
        status = .checking
        do {
            let remote = try await fetch(RemoteVersion.self, file: "version.json", from: serverURL)
            latestIPA = remote.ipa
            if remote.build > currentBuild {
                status = .available(version: remote.version, build: remote.build, notes: remote.notes)
            } else {
                status = .upToDate
            }
        } catch {
            status = .failed(.from(error, file: "version.json", host: host))
        }
    }

    /// Hands the latest .ipa to SideStore, which downloads and installs it over this app.
    /// SideStore expects the file name (minus .ipa) to equal the bundle ID, so publish.sh names it that way.
    func installUpdate(build: Int) async {
        guard let serverURL else {
            installError = .noServer
            return
        }
        let ipaName = latestIPA ?? "\(Bundle.main.bundleIdentifier ?? "Velvet").ipa"
        let ipaURL = serverURL.appending(path: ipaName).absoluteString + "?build=\(build)"
        let encoded = ipaURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ipaURL
        guard let url = URL(string: "sidestore://install?url=\(encoded)"),
              await UIApplication.shared.open(url) else {
            installError = .sideStoreMissing
            return
        }
    }

    private func fetch<T: Decodable>(_ type: T.Type, file: String, from serverURL: URL) async throws -> T {
        let request = URLRequest(
            url: serverURL.appending(path: file),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 5
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        if let code = (response as? HTTPURLResponse)?.statusCode, code != 200 {
            throw UpdateError.httpStatus(code, file: file)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
