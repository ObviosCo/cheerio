import CryptoKit
import Foundation

/// Discovery is public. A new sign-in is required to change the resource or the
/// identity provider. Credentials are never routed by a meeting or a callback.
public struct ServerConfiguration: Codable, Sendable {
    public let issuer: URL
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    public let resource: URL
    public let clientId: String
    public let iphoneClientId: String?
    public let scope: String
    /// Whether this server can share identities. Older servers omit it.
    public let people: Bool?
    /// Whether this server can store voiceprints. Older servers omit it, and hold
    /// recordings instead, which this app never sends.
    public let voiceprints: Bool?
    /// Whether this server keeps track of deleted meetings. Older servers omit it.
    public let deletions: Bool?

    /// A validated resource always uses HTTPS and the fixed /cheerio/api path.
    public var displayHost: String {
        guard let host = resource.host() else { return "Cheerio Server" }
        guard let port = resource.port, port != 443 else { return host }
        return "\(host):\(port)"
    }

    init(issuer: URL, authorizationEndpoint: URL, tokenEndpoint: URL, resource: URL, clientId: String, scope: String) {
        self.issuer = issuer
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.resource = resource
        self.clientId = clientId
        self.iphoneClientId = nil
        self.scope = scope
        self.people = nil
        self.voiceprints = nil
        self.deletions = nil
    }

    public static func api(for address: String) throws -> URL {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw, encodingInvalidCharacters: false),
            let origin = origin(url), ["", "/", "/cheerio", "/cheerio/"].contains(url.path(percentEncoded: true))
        else { throw SyncError.invalidServer }
        return origin.appending(path: "cheerio/api")
    }

    /// Select the separate native registration before constructing any browser or token request.
    public func forPhone() throws -> Self {
        guard let phone = iphoneClientId, !phone.isEmpty, phone != clientId,
            phone.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw SyncError.phoneRegistration }
        return Self(
            issuer: issuer, authorizationEndpoint: authorizationEndpoint, tokenEndpoint: tokenEndpoint,
            resource: resource, clientId: phone, scope: scope)
    }

    private static func origin(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme == "https", let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
            parts.query == nil, parts.fragment == nil, !host.contains("%"),
            (1...65535).contains(parts.port ?? 443)
        else { return nil }
        parts.path = ""
        return parts.url
    }

    public func validate(api: URL) throws {
        guard !clientId.trimmingCharacters(in: .whitespaces).isEmpty,
            clientId.utf8.allSatisfy({ (32...126).contains($0) }),
            resource == api, let identity = Self.origin(issuer),
            Self.origin(authorizationEndpoint) == identity, Self.origin(tokenEndpoint) == identity,
            authorizationEndpoint != tokenEndpoint
        else { throw SyncError.invalidServer }
        let tokens = scope.split(separator: " ", omittingEmptySubsequences: false)
        guard !tokens.isEmpty,
            tokens.allSatisfy({ token in
                !token.isEmpty && token.utf8.allSatisfy { (33...126).contains($0) && $0 != 34 && $0 != 92 }
            })
        else { throw SyncError.invalidServer }
    }
}

public enum SyncError: Error, Sendable, Equatable {
    case phoneRegistration
    case invalidServer, signIn, forbidden, identityChanged, unavailable, invalidResponse, conflict, rejected, tooLarge, voice, duplicate,
        storage, busy, retrySession, voiceUnavailable, notFound, personChanged, editing, voiceModel
}

public struct ServerAuthorization: Sendable {
    #if os(iOS)
        public static let scheme = "co.obvios.cheerio.ios"
    #else
        public static let scheme = "co.obvios.cheerio"
    #endif
    public static let callback = scheme + ":/oauth/callback"
    public let state: String
    public let verifier: String

    public init() {
        state = Self.random()
        verifier = Self.random()
    }

    private static func random() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public func start(_ config: ServerConfiguration) throws -> URL {
        guard var parts = URLComponents(url: config.authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            throw SyncError.invalidServer
        }
        var fields = [
            "response_type": "code",
            "client_id": config.clientId,
            "redirect_uri": Self.callback,
            "scope": config.scope,
            "resource": config.resource.absoluteString,
            "code_challenge_method": "S256",
            "code_challenge": Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))),
            "state": state,
        ]
        // Some providers discard offline_access without explicit user consent.
        if config.scope.split(separator: " ").contains("offline_access") {
            fields["prompt"] = "consent"
        }
        parts.percentEncodedQuery = String(decoding: Self.form(fields), as: UTF8.self)
        guard let url = parts.url else { throw SyncError.invalidServer }
        return url
    }

    /// AuthenticationServices can call back on a background queue. Keep the
    /// entry point Sendable so Swift doesn't require the main actor before the hop.
    public func browserCompletion(
        _ complete: @escaping @MainActor @Sendable (URL?, String) -> Void
    ) -> @Sendable (URL?, Error?) -> Void {
        { [state] url, _ in
            Task { @MainActor in complete(url, state) }
        }
    }

    public func code(from callback: URL, issuer: URL) throws -> String {
        guard var parts = URLComponents(url: callback, resolvingAgainstBaseURL: false) else { throw SyncError.signIn }
        let items = parts.queryItems ?? []
        parts.query = nil
        guard parts.string == Self.callback, !items.contains(where: { $0.name == "error" }),
            items.filter({ $0.name == "state" }).map(\.value) == [state],
            items.filter({ $0.name == "iss" }).allSatisfy({ $0.value == issuer.absoluteString })
        else { throw SyncError.signIn }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty else { throw SyncError.signIn }
        return code
    }

    static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    /// RFC 6749 form body. In particular a literal + in a code is not a space.
    public static func form(_ fields: [String: String]) -> Data {
        let pairs = fields.sorted { $0.key < $1.key }.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
        }
        return Data(pairs.joined(separator: "&").utf8)
    }
}
