import AuthenticationServices
import CheerioKit
import Foundation
import Security

#if os(iOS)
    import UIKit
#endif

@MainActor
private final class LoginPresentation: NSObject, ASWebAuthenticationPresentationContextProviding {
    let window: ASPresentationAnchor
    init(window: ASPresentationAnchor) { self.window = window }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}

@MainActor
final class ServerLogin {
    private var browser: ASWebAuthenticationSession?
    private var presentation: LoginPresentation?
    private var waiting: CheckedContinuation<URL, Error>?

    private func complete(_ url: URL?, state: String) {
        guard state == activeState, let waiting else { return }
        self.waiting = nil
        activeState = nil
        browser = nil
        presentation = nil
        if let url {
            waiting.resume(returning: url)
        } else {
            waiting.resume(throwing: SyncError.signIn)
        }
    }

    private var activeState: String?

    func connect(_ address: String, whileIdle: () -> Bool) async throws -> ServerConnection {
        guard whileIdle() else { throw SyncError.busy }
        #if os(iOS)
            let window =
                UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first(where: { $0.activationState == .foregroundActive })?.keyWindow
            guard let window else { throw SyncError.signIn }
        #else
            let window = NSApp.keyWindow ?? ASPresentationAnchor()
        #endif
        let api = try ServerConfiguration.api(for: address)
        #if os(iOS)
            let config = try await ServerConnection.discover(api).forPhone()
        #else
            let config = try await ServerConnection.discover(api)
        #endif
        guard whileIdle() else { throw SyncError.busy }
        let flow = ServerAuthorization()
        let start = try flow.start(config)
        let result: URL = try await withCheckedThrowingContinuation { continuation in
            activeState = flow.state
            waiting = continuation
            let completion = flow.browserCompletion { [weak self] url, state in
                self?.complete(url, state: state)
            }
            let session = ASWebAuthenticationSession(
                url: start, callback: .customScheme(ServerAuthorization.scheme), completionHandler: completion)
            presentation = LoginPresentation(window: window)
            session.presentationContextProvider = presentation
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
            #if os(iOS)
                add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            #endif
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
