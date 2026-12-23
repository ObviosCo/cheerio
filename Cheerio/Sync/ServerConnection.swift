import AuthenticationServices
import CheerioKit
import Foundation
import Security

struct Account: Codable, Sendable {
    let subject: String
    let team: String
    let name: String
}

struct ServerMeeting: Decodable, Sendable {
    let meeting: MeetingExport
    let version: Int
}

struct MeetingPage: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let uuid: UUID
        let title: String
        let startedAt: Date
        let version: Int
    }

    let meetings: [Row]
    let total: Int
}

struct TeamVoice: Decodable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let duration: Double
    let mine: Bool
}

struct ServerConnection: Codable, Sendable {
    let config: ServerConfiguration
    let account: Account
    let sessionID: UUID
    let access: String
    let refresh: String?

    private struct Token: Decodable, Sendable {
        let accessToken: String
        let refreshToken: String?
        let tokenType: String
    }

    @MainActor
    static func signIn(config: ServerConfiguration, code: String, verifier: String, whileIdle: () -> Bool) async throws -> Self {
        guard whileIdle() else { throw SyncError.busy }
        let token = try await exchange(
            config: config,
            fields: [
                "grant_type": "authorization_code", "code": code,
                "redirect_uri": ServerAuthorization.callback, "code_verifier": verifier,
            ])
        guard whileIdle() else { throw SyncError.busy }
        let account = try await identity(api: config.resource, access: token.accessToken)
        return Self(config: config, account: account, sessionID: UUID(), access: token.accessToken, refresh: token.refreshToken)
    }

    private static func exchange(config: ServerConfiguration, fields: [String: String]) async throws -> Token {
        var values = fields
        values["client_id"] = config.clientId
        values["resource"] = config.resource.absoluteString
        var request = URLRequest(url: config.tokenEndpoint)
        request.httpMethod = "POST"
        request.httpBody = ServerAuthorization.form(values)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let data: Data
        do {
            data = try await ServerHTTP.send(request, maximum: 64 * 1024)
        } catch SyncError.rejected {
            throw SyncError.signIn
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let token = try decoder.decode(Token.self, from: data)
        guard token.tokenType.lowercased() == "bearer", !token.accessToken.isEmpty,
            token.accessToken.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw SyncError.signIn }
        return token
    }

    private static func identity(api: URL, access: String) async throws -> Account {
        var request = URLRequest(url: api.appending(path: "me"))
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        let data = try await ServerHTTP.send(request, maximum: 64 * 1024)
        let account = try JSONDecoder().decode(Account.self, from: data)
        guard !account.subject.isEmpty, !account.team.isEmpty else { throw SyncError.invalidResponse }
        return account
    }

    private func checkIdentity() async throws {
        let current = try await Self.identity(api: config.resource, access: access)
        guard current.subject == account.subject, current.team == account.team else { throw SyncError.identityChanged }
    }

    /// The stored account is always the expected identity. Every batch, even
    /// after restart, must verify it before using a credential for data access.
    @MainActor
    func verified(whileIdle: () -> Bool, saveRotation: (Self) throws -> Void) async throws -> Self {
        guard whileIdle() else { throw SyncError.busy }
        do {
            try await checkIdentity()
            return self
        } catch SyncError.signIn {
            guard let refresh, !refresh.isEmpty else { throw SyncError.signIn }
            guard whileIdle() else { throw SyncError.busy }
            let token = try await Self.exchange(config: config, fields: ["grant_type": "refresh_token", "refresh_token": refresh])
            // A provider can revoke the old refresh token immediately. Save
            // its replacement before another suspension, even if capture began
            // or the identity service just went offline. Never adopt a new user.
            let rotated = Self(
                config: config, account: account, sessionID: sessionID, access: token.accessToken,
                refresh: token.refreshToken ?? refresh)
            try saveRotation(rotated)
            guard whileIdle() else { throw SyncError.busy }
            try await rotated.checkIdentity()
            return rotated
        }
    }

    func renewing(with fresh: Self) throws -> Self {
        guard config.resource == fresh.config.resource, config.issuer == fresh.config.issuer,
            config.clientId == fresh.config.clientId, account.subject == fresh.account.subject, account.team == fresh.account.team
        else { throw SyncError.identityChanged }
        return Self(config: fresh.config, account: fresh.account, sessionID: sessionID, access: fresh.access, refresh: fresh.refresh)
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: config.resource.appending(path: path))
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func json<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await ServerHTTP.send(request, maximum: 10 * 1024 * 1024)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: data)
    }

    func meetings(offset: Int) async throws -> MeetingPage {
        var page = request("meetings")
        page.url?.append(queryItems: [URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "limit", value: "30")])
        return try await json(page)
    }

    func meeting(_ id: UUID) async throws -> ServerMeeting {
        let result: ServerMeeting = try await json(request("meetings/" + id.uuidString))
        guard result.meeting.uuid == id, result.version > 0, result.meeting.kind == .meeting, result.meeting.endedAt != nil else {
            throw SyncError.invalidResponse
        }
        return result
    }

    func upload(_ meeting: MeetingExport, version: Int) async throws -> Int {
        struct Upload: Encodable {
            let meeting: MeetingExport
            let version: Int
        }
        guard meeting.kind == .meeting, meeting.endedAt != nil else { throw SyncError.invalidResponse }
        let encoder = MeetingExport.makeJSONEncoder()
        let body = try encoder.encode(Upload(meeting: meeting, version: version))
        guard body.count <= 8 * 1024 * 1024 else { throw SyncError.tooLarge }
        let result: ServerMeeting = try await json(request("meetings/" + meeting.uuid.uuidString, method: "PUT", body: body))
        guard result.version > 0, result.version >= version,
            try encoder.encode(result.meeting) == encoder.encode(meeting)
        else { throw SyncError.invalidResponse }
        return result.version
    }

    func voices() async throws -> [TeamVoice] {
        struct Roster: Decodable { let voices: [TeamVoice] }
        let roster: Roster = try await json(request("voices"))
        return roster.voices
    }

    func downloadVoice(_ id: UUID) async throws -> Data {
        let bytes = try await ServerHTTP.send(
            request("voices/" + id.uuidString), maximum: TeamSample.maximumBytes, contentType: "application/octet-stream")
        try TeamSample.validate(bytes)
        return bytes
    }

    func share(name: String, pcm: Data) async throws -> TeamVoice {
        struct Enrollment: Encodable {
            let consent = true
            let name: String
            let pcm: Data
        }
        try TeamSample.validate(pcm)
        let body = try JSONEncoder().encode(Enrollment(name: name, pcm: pcm))
        let result: TeamVoice = try await json(request("voices/me", method: "PUT", body: body))
        guard result.mine else { throw SyncError.invalidResponse }
        return result
    }

    func withdraw() async throws {
        _ = try await ServerHTTP.send(request("voices/me", method: "DELETE"), maximum: 0)
    }
}

/// No redirects, shared cookies, persistent caches or ambient authentication.
final class ServerHTTP: NSObject, URLSessionTaskDelegate {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config, delegate: ServerHTTP(), delegateQueue: nil)
    }()

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    static func discover(_ api: URL) async throws -> ServerConfiguration {
        let data = try await send(URLRequest(url: api.appending(path: "config")), maximum: 64 * 1024)
        guard let config = try? JSONDecoder().decode(ServerConfiguration.self, from: data) else { throw SyncError.invalidServer }
        try config.validate(api: api)
        return config
    }

    static func send(_ request: URLRequest, maximum: Int, contentType: String = "application/json") async throws -> Data {
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw SyncError.invalidResponse }
        switch http.statusCode {
        case 400, 422: throw SyncError.rejected
        case 401: throw SyncError.signIn
        case 403: throw SyncError.forbidden
        case 409: throw SyncError.conflict
        case 413: throw SyncError.tooLarge
        case 204 where maximum == 0: return Data()
        case 200 where maximum > 0 && http.mimeType == contentType: break
        default: throw SyncError.unavailable
        }
        guard response.expectedContentLength <= maximum else { throw SyncError.tooLarge }
        var data = Data()
        for try await byte in stream {
            guard data.count < maximum else { throw SyncError.tooLarge }
            data.append(byte)
        }
        return data
    }
}

@MainActor
final class ServerLogin: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var browser: ASWebAuthenticationSession?
    private weak var window: NSWindow?
    private var waiting: CheckedContinuation<URL, Error>?

    private func complete(_ url: URL?, state: String) {
        guard state == activeState, let waiting else { return }
        self.waiting = nil
        activeState = nil
        browser = nil
        if let url {
            waiting.resume(returning: url)
        } else {
            waiting.resume(throwing: SyncError.signIn)
        }
    }

    private var activeState: String?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window ?? ASPresentationAnchor()
    }

    func connect(_ address: String, whileIdle: () -> Bool) async throws -> ServerConnection {
        guard whileIdle() else { throw SyncError.busy }
        window = NSApp.keyWindow
        let api = try ServerConfiguration.api(for: address)
        let config = try await ServerHTTP.discover(api)
        guard whileIdle() else { throw SyncError.busy }
        let flow = ServerAuthorization()
        let start = try flow.start(config)
        let result: URL = try await withCheckedThrowingContinuation { continuation in
            activeState = flow.state
            waiting = continuation
            let session = ASWebAuthenticationSession(url: start, callback: .customScheme(ServerAuthorization.scheme)) {
                [weak self] url, _ in
                Task { @MainActor in self?.complete(url, state: flow.state) }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            browser = session
            if !session.start() { complete(nil, state: flow.state) }
        }
        let code = try flow.code(from: result, issuer: config.issuer)
        return try await ServerConnection.signIn(config: config, code: code, verifier: flow.verifier, whileIdle: whileIdle)
    }
}

enum ServerKeychain {
    private static var query: [String: Any] {
        // Use the local macOS Keychain for Developer ID builds. The item's
        // access policy follows that Keychain and does not require an access group.
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? AudioStorage.appBundleIdentifier) + ".server",
            kSecAttrAccount as String: "current",
            kSecAttrSynchronizable as String: false,
        ]
    }

    static func load() throws -> ServerConnection {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            throw SyncError.storage
        }
        let connection = try JSONDecoder().decode(ServerConnection.self, from: data)
        guard let host = URLComponents(url: connection.config.resource, resolvingAgainstBaseURL: false) else {
            throw SyncError.storage
        }
        var origin = host
        origin.path = ""
        try connection.config.validate(api: ServerConfiguration.api(for: origin.string ?? ""))
        return connection
    }

    static func save(_ connection: ServerConnection) throws {
        let data = try JSONEncoder().encode(connection)
        let update = [kSecValueData as String: data] as CFDictionary
        let status = SecItemUpdate(query as CFDictionary, update)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw SyncError.storage }
        } else if status != errSecSuccess {
            throw SyncError.storage
        }
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SyncError.storage }
    }
}
