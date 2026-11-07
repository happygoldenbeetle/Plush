import Foundation
import Security

/// An optional account (Settings › Account) that keeps My List, Watched, the Watchlist's folders
/// and Continue Watching in Firebase, so they survive a reinstall and follow you to another phone.
/// Talks to Firebase's web APIs directly rather than through its SDK, which is far bigger than
/// this needs. Everything is one JSON document per account, at `users/<account id>`, which the
/// database's rules let only that account read or write.
@MainActor @Observable
final class AccountSync {
    static let shared = AccountSync()

    // Not secrets: they only say which Firebase project this is. The database rules protect the data.
    private static let apiKey = "AIzaSyDHotS1r5S51QEfMzYcZ1hHPUhqfOH8scU"
    private static let database = URL(string: "https://velvet-ios-app-default-rtdb.asia-southeast1.firebasedatabase.app")!

    enum Status: Equatable {
        case idle
        case syncing
        case synced(Date)
        case failed(String)
    }

    private(set) var email: String?
    private(set) var status: Status = .idle
    var isSignedIn: Bool { userID != nil }

    @ObservationIgnored private var userID: String?
    @ObservationIgnored private var idToken: String?
    @ObservationIgnored private var tokenExpiry = Date.distantPast
    /// Set while a downloaded library is being put in place, so that doesn't count as a change.
    @ObservationIgnored private var applying = false
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var syncAgain = false
    @ObservationIgnored private var listenTask: Task<Void, Never>?

    private static let emailKey = "PlushAccountEmail"
    private static let userKey = "PlushAccountUser"
    private static let refreshKey = "PlushAccountRefresh"
    /// When this phone last matched the account (the document's `updated`), and whether it has
    /// changes the account doesn't have yet.
    private static let syncedKey = "PlushAccountSynced"
    private static let dirtyKey = "PlushAccountDirty"

    private var lastSynced: Double {
        get { UserDefaults.standard.double(forKey: Self.syncedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.syncedKey) }
    }

    private var dirty: Bool {
        get { UserDefaults.standard.bool(forKey: Self.dirtyKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.dirtyKey) }
    }

    private init() {
        userID = UserDefaults.standard.string(forKey: Self.userKey)
        email = UserDefaults.standard.string(forKey: Self.emailKey)
        if Keychain.get(Self.refreshKey) == nil { userID = nil; email = nil }
    }

    // MARK: Signing in

    func signIn(email: String, password: String, creating: Bool) async throws {
        let endpoint = creating ? "accounts:signUp" : "accounts:signInWithPassword"
        let reply: AuthReply = try await post(
            URL(string: "https://identitytoolkit.googleapis.com/v1/\(endpoint)?key=\(Self.apiKey)")!,
            json: ["email": email, "password": password, "returnSecureToken": true]
        )
        Keychain.set(reply.refreshToken, for: Self.refreshKey)
        UserDefaults.standard.set(reply.localId, forKey: Self.userKey)
        UserDefaults.standard.set(reply.email ?? email, forKey: Self.emailKey)
        userID = reply.localId
        self.email = reply.email ?? email
        idToken = reply.idToken
        tokenExpiry = .now.addingTimeInterval(Double(reply.expiresIn) ?? 3600)
        // A new phone (or account): what's here and what's in the account are combined.
        lastSynced = 0
        dirty = false
        await sync()
        listen()
    }

    func sendPasswordReset(to email: String) async throws {
        let _: Empty = try await post(
            URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:sendOobCode?key=\(Self.apiKey)")!,
            json: ["requestType": "PASSWORD_RESET", "email": email]
        )
    }

    /// Signs out; what's on the phone stays.
    func signOut() {
        pushTask?.cancel()
        stopListening()
        Keychain.set(nil, for: Self.refreshKey)
        UserDefaults.standard.removeObject(forKey: Self.userKey)
        UserDefaults.standard.removeObject(forKey: Self.emailKey)
        userID = nil
        email = nil
        idToken = nil
        lastSynced = 0
        dirty = false
        status = .idle
    }

    /// A fresh ID token (they last an hour), refreshed with the saved refresh token.
    private func token() async throws -> String {
        if let idToken, tokenExpiry.timeIntervalSinceNow > 60 { return idToken }
        guard let refresh = Keychain.get(Self.refreshKey) else { throw SyncError.signedOut }
        var request = URLRequest(url: URL(string: "https://securetoken.googleapis.com/v1/token?key=\(Self.apiKey)")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let encoded = refresh.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? refresh
        request.httpBody = Data("grant_type=refresh_token&refresh_token=\(encoded)".utf8)
        let reply: RefreshReply = try await send(request)
        Keychain.set(reply.refresh_token, for: Self.refreshKey)
        idToken = reply.id_token
        tokenExpiry = .now.addingTimeInterval(Double(reply.expires_in) ?? 3600)
        return reply.id_token
    }

    // MARK: Syncing

    /// Called by My List and Continue Watching whenever they change: sends the library a few
    /// seconds later, so a burst of changes goes up as one.
    func noteChange() {
        guard !applying, isSignedIn else { return }
        dirty = true
        guard pushTask == nil else { return }
        pushTask = Task {
            try? await Task.sleep(for: .seconds(3))
            pushTask = nil
            guard !Task.isCancelled else { return }
            await sync()
        }
    }

    /// Brings the phone and the account into step: takes the account's copy if another phone
    /// changed it, sends this phone's if it changed, and combines the two if both did.
    func sync() async {
        guard isSignedIn else { return }
        // One at a time; asked again meanwhile (another phone's change arriving), it runs once more.
        if let syncTask {
            syncAgain = true
            return await syncTask.value
        }
        repeat {
            syncAgain = false
            let task = Task { await runSync() }
            syncTask = task
            await task.value
            syncTask = nil
        } while syncAgain && isSignedIn
    }

    // MARK: Listening

    /// Keeps a stream open to the account's document while the app is open: Firebase sends an
    /// event whenever it changes (another phone saved something), and this phone syncs at once.
    /// iOS closes it in the background; opening the app syncs and listens again.
    func listen() {
        guard isSignedIn, listenTask == nil else { return }
        listenTask = Task {
            while !Task.isCancelled, isSignedIn {
                do { try await stream() } catch {}
                guard !Task.isCancelled else { return }
                // Dropped (no signal, or the token ran out): wait a little and reconnect.
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stopListening() {
        listenTask?.cancel()
        listenTask = nil
    }

    /// One connection, read until it ends. Firebase's events are Server-Sent Events: an
    /// "event: …" line, then a "data: …" line. The first "put" is the document as it is now.
    private func stream() async throws {
        guard let userID else { throw SyncError.signedOut }
        let token = try await token()
        var request = URLRequest(url: Self.database.appending(path: "users/\(userID).json").appending(queryItems: [URLQueryItem(name: "auth", value: token)]))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // Firebase sends a keep-alive every 30 seconds, so silence for longer means it's gone.
        request.timeoutInterval = 75
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SyncError.firebase("Stream refused") }
        var event = ""
        for try await line in bytes.lines {
            if line.hasPrefix("event:") {
                event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                switch event {
                case "put", "patch":
                    Task { await sync() }
                case "auth_revoked", "cancel":
                    // The hour's token ran out (or access was lost): reconnect with a new one.
                    idToken = nil
                    return
                default:
                    break
                }
            }
        }
    }

    private func runSync() async {
        status = .syncing
        do {
            let remote = try await fetch()
            if let remote, remote.updated > lastSynced, let library = try? JSONDecoder().decode(Library.self, from: Data(remote.library.utf8)) {
                if dirty || lastSynced == 0 {
                    apply(Library.current.merged(with: library))
                    try await push()
                } else {
                    apply(library)
                    lastSynced = remote.updated
                }
            } else if dirty || remote == nil {
                try await push()
            }
            status = .synced(.now)
        } catch {
            status = .failed((error as? SyncError)?.message ?? error.localizedDescription)
            // Only the message: a network error's full description includes the address, and with it the sign-in token.
            RemoteLog.error("account", "Sync failed", details: (error as? SyncError)?.message ?? error.localizedDescription)
        }
    }

    private func fetch() async throws -> Document? {
        guard let userID else { throw SyncError.signedOut }
        let token = try await token()
        let url = Self.database.appending(path: "users/\(userID).json").appending(queryItems: [URLQueryItem(name: "auth", value: token)])
        let (data, response) = try await URLSession.shared.data(from: url)
        try Self.check(data, response)
        return try? JSONDecoder().decode(Document.self, from: data)
    }

    private func push() async throws {
        guard let userID else { throw SyncError.signedOut }
        let token = try await token()
        let library = String(decoding: try JSONEncoder().encode(Library.current), as: UTF8.self)
        let document = Document(updated: Date.now.timeIntervalSince1970 * 1000, library: library)
        var request = URLRequest(url: Self.database.appending(path: "users/\(userID).json").appending(queryItems: [URLQueryItem(name: "auth", value: token)]))
        request.httpMethod = "PUT"
        request.httpBody = try JSONEncoder().encode(document)
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(data, response)
        lastSynced = document.updated
        dirty = false
    }

    private func apply(_ library: Library) {
        applying = true
        MyList.shared.replace(items: library.items, watched: library.watched, folders: library.folders, layout: library.layout)
        WatchProgress.shared.replace(library.progress)
        applying = false
    }

    // MARK: Data

    /// The account's document: the library as a JSON string (the database drops empty lists, which
    /// would break decoding), and when it was last written, in milliseconds.
    private struct Document: Codable {
        let updated: Double
        let library: String
    }

    struct Library: Codable {
        var items: [MediaItem]
        var watched: [MediaItem]
        var folders: [ListFolder]
        var layout: [ListSlot]
        var progress: [WatchProgress.Entry]

        @MainActor static var current: Library {
            let list = MyList.shared
            return Library(items: list.items, watched: list.watched, folders: list.folders,
                           layout: list.layout, progress: WatchProgress.shared.entries)
        }

        /// Both phones' titles (this one's order first), each title in one place, and the newer
        /// progress for each title.
        func merged(with other: Library) -> Library {
            func union(_ a: [MediaItem], _ b: [MediaItem]) -> [MediaItem] {
                let ids = Set(a.map(\.id))
                return a + b.filter { !ids.contains($0.id) }
            }
            let watched = union(watched, other.watched)
            let watchedIDs = Set(watched.map(\.id))
            let folderIDs = Set(folders.map(\.id))
            var progress: [String: WatchProgress.Entry] = [:]
            for entry in self.progress + other.progress where (progress[entry.id]?.updated ?? .distantPast) < entry.updated {
                progress[entry.id] = entry
            }
            return Library(
                items: union(items, other.items).filter { !watchedIDs.contains($0.id) },
                watched: watched,
                folders: folders + other.folders.filter { !folderIDs.contains($0.id) },
                layout: layout + other.layout.filter { !layout.contains($0) },
                progress: progress.values.sorted { $0.updated > $1.updated }
            )
        }
    }

    // MARK: Requests

    private struct AuthReply: Decodable {
        let idToken: String
        let refreshToken: String
        let localId: String
        let email: String?
        let expiresIn: String
    }

    private struct RefreshReply: Decodable {
        let id_token: String
        let refresh_token: String
        let expires_in: String
    }

    private struct Empty: Decodable {}

    enum SyncError: Error {
        case signedOut
        case firebase(String)

        var message: String {
            switch self {
            case .signedOut: "Signed out. Sign in again to sync."
            case .firebase(let code): Self.messages[code] ?? Self.messages[code.components(separatedBy: " ").first ?? code] ?? code
            }
        }

        private static let messages = [
            "EMAIL_EXISTS": "There's already an account with this email. Sign in instead.",
            "EMAIL_NOT_FOUND": "No account with this email.",
            "INVALID_PASSWORD": "Wrong password.",
            "INVALID_LOGIN_CREDENTIALS": "Wrong email or password.",
            "INVALID_EMAIL": "That email address doesn't look right.",
            "WEAK_PASSWORD": "Use a password of at least 6 characters.",
            "MISSING_PASSWORD": "Enter a password.",
            "USER_DISABLED": "This account has been turned off.",
            "TOO_MANY_ATTEMPTS_TRY_LATER": "Too many tries. Wait a little and try again.",
            "TOKEN_EXPIRED": "Signed out. Sign in again to sync.",
            "INVALID_REFRESH_TOKEN": "Signed out. Sign in again to sync.",
            "Permission denied": "The account's data couldn't be read (permission denied).",
        ]
    }

    private func post<Reply: Decodable>(_ url: URL, json: [String: Any]) async throws -> Reply {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await send(request)
    }

    private func send<Reply: Decodable>(_ request: URLRequest) async throws -> Reply {
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(data, response)
        return try JSONDecoder().decode(Reply.self, from: data)
    }

    /// Turns Firebase's error replies ({"error": {"message": …}} or {"error": "…"}) into a `SyncError`.
    private static func check(_ data: Data, _ response: URLResponse) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) else { return }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let message = (object?["error"] as? [String: Any])?["message"] as? String ?? object?["error"] as? String
        throw SyncError.firebase(message ?? "Error \(status)")
    }
}

/// Secrets kept in the Keychain (encrypted, and left out of backups) rather than in plain settings:
/// the account's refresh token and the assistant's OpenRouter key. The password itself is never stored.
enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Plush", kSecAttrAccount as String: key]
    }

    static func set(_ value: String?, for key: String) {
        SecItemDelete(query(key) as CFDictionary)
        guard let value else { return }
        var add = query(key)
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        var lookup = query(key)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
