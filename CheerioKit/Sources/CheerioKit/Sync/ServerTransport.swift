import Foundation

public struct ServerAccount: Codable, Sendable {
    public let subject: String
    public let team: String
    public let name: String

    /// Some providers fall back to an opaque identifier when a profile has no name.
    public var displayName: String? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != team, value != subject, !value.allSatisfy(\.isNumber) else { return nil }
        return value
    }

    // Identifiers are opaque. Match the server's byte comparison even when
    // two spellings would compare equal as normalized Swift strings.
    func matches(_ other: Self) -> Bool {
        subject.utf8.elementsEqual(other.subject.utf8) && team.utf8.elementsEqual(other.team.utf8)
    }
}

public struct ServerMeeting: Decodable, Sendable {
    public let meeting: MeetingExport
    public let version: Int
}

public struct MeetingPage: Decodable, Sendable {
    public struct Row: Decodable, Sendable {
        public let uuid: UUID
        public let title: String
        public let startedAt: Date
        public let version: Int
    }

    public let meetings: [Row]
    public let total: Int
}

public struct TeamVoice: Decodable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let duration: Double
    public let mine: Bool
}

/// Verified account and server credentials. The host app owns secure storage,
/// browser consent and the idle gate. Never log or export the encoded session.
public struct ServerConnection: Codable, Sendable {
    public let config: ServerConfiguration
    public let account: ServerAccount
    public let sessionID: UUID
    let access: String
    let refresh: String?

    private struct Token: Decodable, Sendable {
        let accessToken: String
        let refreshToken: String?
        let tokenType: String
    }

    public static func discover(_ api: URL) async throws -> ServerConfiguration {
        try await ServerHTTP.discover(api)
    }

    @MainActor
    public static func signIn(config: ServerConfiguration, code: String, verifier: String, whileIdle: () -> Bool) async throws -> Self {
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
            data = try await ServerHTTP.send(request, for: .authentication, maximum: 64 * 1024)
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

    private static func identity(api: URL, access: String) async throws -> ServerAccount {
        var request = URLRequest(url: api.appending(path: "me"))
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        let data = try await ServerHTTP.send(request, for: .authentication, maximum: 64 * 1024)
        let account = try JSONDecoder().decode(ServerAccount.self, from: data)
        guard !account.subject.isEmpty, !account.team.isEmpty else { throw SyncError.invalidResponse }
        return account
    }

    private func checkIdentity() async throws {
        let current = try await Self.identity(api: config.resource, access: access)
        guard current.matches(account) else { throw SyncError.identityChanged }
    }

    /// The stored account is always the expected identity. Every batch, even
    /// after restart, must verify it before using a credential for data access.
    @MainActor
    public func verified(whileIdle: () -> Bool, saveRotation: (Self) throws -> Void) async throws -> Self {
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

    public func renewing(with fresh: Self) throws -> Self {
        guard config.resource == fresh.config.resource, config.issuer == fresh.config.issuer,
            config.clientId == fresh.config.clientId, account.matches(fresh.account)
        else { throw SyncError.identityChanged }
        return Self(config: fresh.config, account: fresh.account, sessionID: sessionID, access: fresh.access, refresh: fresh.refresh)
    }

    func dataRequest(_ path: String, method: String = "GET", body: Data? = nil) throws -> URLRequest {
        // The active team can change after /me or between requests in a batch.
        // Check the expected account at the server before each read or write.
        guard let subject = account.subject.addingPercentEncoding(withAllowedCharacters: ServerAuthorization.unreserved),
            let team = account.team.addingPercentEncoding(withAllowedCharacters: ServerAuthorization.unreserved),
            !subject.isEmpty, !team.isEmpty
        else { throw SyncError.identityChanged }
        var request = URLRequest(url: config.resource.appending(path: path))
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        request.setValue(subject, forHTTPHeaderField: "X-Cheerio-Subject")
        request.setValue(team, forHTTPHeaderField: "X-Cheerio-Team")
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    func json<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await ServerHTTP.send(request, for: .data, maximum: 10 * 1024 * 1024)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: data)
    }

    public func meetings(offset: Int, query: String = "", limit: Int = 30) async throws -> MeetingPage {
        var page = try dataRequest("meetings")
        if !query.isEmpty { page.url?.append(queryItems: [URLQueryItem(name: "q", value: query)]) }
        page.url?.append(queryItems: [
            URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "limit", value: String(limit)),
        ])
        return try await json(page)
    }

    public func meeting(_ id: UUID) async throws -> ServerMeeting {
        let result: ServerMeeting = try await json(dataRequest("meetings/" + id.uuidString))
        guard result.meeting.uuid == id, result.version > 0, result.meeting.kind == .meeting, result.meeting.endedAt != nil else {
            throw SyncError.invalidResponse
        }
        return result
    }

    public func upload(_ meeting: MeetingExport, version: Int) async throws -> Int {
        struct Upload: Encodable {
            let meeting: MeetingExport
            let version: Int
        }
        guard meeting.kind == .meeting, meeting.endedAt != nil else { throw SyncError.invalidResponse }
        let encoder = MeetingExport.makeJSONEncoder()
        let body = try encoder.encode(Upload(meeting: meeting, version: version))
        guard body.count <= 8 * 1024 * 1024 else { throw SyncError.tooLarge }
        let result: ServerMeeting = try await json(dataRequest("meetings/" + meeting.uuid.uuidString, method: "PUT", body: body))
        guard result.version > 0, result.version >= version,
            try encoder.encode(result.meeting) == encoder.encode(meeting)
        else { throw SyncError.invalidResponse }
        return result.version
    }

    public func voices() async throws -> [TeamVoice] {
        struct Roster: Decodable { let voices: [TeamVoice] }
        let roster: Roster = try await json(dataRequest("voices"))
        return roster.voices
    }

    public func downloadVoice(_ id: UUID) async throws -> Data {
        let bytes = try await ServerHTTP.send(
            dataRequest("voices/" + id.uuidString), for: .voiceSample, maximum: TeamSample.maximumBytes,
            contentType: "application/octet-stream"
        )
        try TeamSample.validate(bytes)
        return bytes
    }

    /// Pass the shared identity's version whenever the server supports people, so
    /// that a delayed upload can't restore a voice after its owner withdrew.
    /// Older servers reject the field, so leave it out for them.
    public func share(name: String, pcm: Data, personVersion: Int?) async throws -> TeamVoice {
        try TeamSample.validate(pcm)
        let body = try Self.voiceBody(name: name, pcm: pcm, personVersion: personVersion)
        let result: TeamVoice = try await json(dataRequest("voices/me", method: "PUT", body: body))
        guard result.mine else { throw SyncError.invalidResponse }
        return result
    }

    static func voiceBody(name: String, pcm: Data, personVersion: Int?) throws -> Data {
        struct Enrollment: Encodable {
            let consent = true
            let name: String
            let pcm: Data
            let personVersion: Int?
        }
        return try JSONEncoder().encode(Enrollment(name: name, pcm: pcm, personVersion: personVersion))
    }

    public func withdraw() async throws {
        _ = try await ServerHTTP.send(dataRequest("voices/me", method: "DELETE"), for: .data, maximum: 0)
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
        let data = try await send(URLRequest(url: api.appending(path: "config")), for: .discovery, maximum: 64 * 1024)
        guard let config = try? JSONDecoder().decode(ServerConfiguration.self, from: data) else { throw SyncError.invalidServer }
        try config.validate(api: api)
        return config
    }

    enum Purpose {
        case discovery, authentication, data, voiceSample

        /// A token can expire between the identity check and a data request.
        /// Leave the next attempt free to verify and refresh. Only a failed
        /// authentication step should require a new browser session.
        func failure(for status: Int) -> SyncError? {
            switch status {
            case 400, 422: .rejected
            case 401: self == .data || self == .voiceSample ? .retrySession : .signIn
            case 403: .forbidden
            case 404 where self == .voiceSample: .voiceUnavailable
            case 404 where self == .discovery: .invalidServer
            case 404: .notFound
            case 409: .conflict
            case 413: .tooLarge
            default: nil
            }
        }
    }

    static func send(_ request: URLRequest, for purpose: Purpose, maximum: Int, contentType: String = "application/json") async throws
        -> Data
    {
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw SyncError.invalidResponse }
        if let error = purpose.failure(for: http.statusCode) { throw error }
        switch http.statusCode {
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
