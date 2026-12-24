// Run only on a trusted, manually dispatched release job. This client talks
// only to Apple. No tokens, API responses or signing material go to the log.
import CryptoKit
import Foundation

private let bundle = "co.obvios.cheerio.ios"

private func fail(_ message: String) -> Never {
    print("::error::\(message)")
    exit(1)
}

private func required(_ name: String) -> String {
    guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else { fail("Missing \(name)") }
    return value
}

private func encode(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func authorization() throws -> String {
    let key = try P256.Signing.PrivateKey(pemRepresentation: required("ASC_PRIVATE_KEY").trimmingCharacters(in: .whitespacesAndNewlines))
    let now = Int(Date().timeIntervalSince1970)
    let header = ["alg": "ES256", "kid": required("ASC_KEY_ID"), "typ": "JWT"]
    let claims: [String: Any] = ["iss": required("ASC_ISSUER_ID"), "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"]
    let data = try encode(JSONSerialization.data(withJSONObject: header)) + "." + encode(JSONSerialization.data(withJSONObject: claims))
    return try data + "." + encode(key.signature(for: Data(data.utf8)).rawRepresentation)
}

private struct Resource: Decodable {
    struct Fields: Decodable {
        let bundleId: String?
        let identifier: String?
        let version: String?
        let processingState: String?
    }
    let id: String
    let attributes: Fields
}

private struct Page: Decodable { let data: [Resource] }

private func request(_ path: String, filters: [String: String], registration: [String: String]? = nil) async throws -> Data {
    var url = URL(string: "https://api.appstoreconnect.apple.com/v1/")!.appending(path: path)
    url.append(queryItems: filters.map { URLQueryItem(name: "filter[\($0.key)]", value: $0.value) })
    var req = URLRequest(url: url, timeoutInterval: 45)
    req.setValue("Bearer \(try authorization())", forHTTPHeaderField: "Authorization")
    if let registration {
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["data": ["type": "bundleIds", "attributes": registration]])
    }
    let (data, response) = try await URLSession.shared.data(for: req)
    guard let http = response as? HTTPURLResponse else { fail("No App Store Connect response") }
    guard (200...299).contains(http.statusCode) else {
        // Report the Apple error code only, keeping account details out of the public log.
        struct Failure: Decodable {
            struct Reason: Decodable { let code: String }
            let errors: [Reason]
        }
        if let reason = try? JSONDecoder().decode(Failure.self, from: data).errors.first,
            reason.code.wholeMatch(of: /[A-Z0-9_.-]{1,80}/) != nil
        {
            print("Apple error code \(reason.code)")
        }
        fail(
            "Apple returned HTTP \(http.statusCode) for \(req.httpMethod ?? "GET") /v1/\(path). Check App Store Connect permissions and agreements."
        )
    }
    return data
}

private func resources(_ path: String, _ filters: [String: String]) async throws -> [Resource] {
    try JSONDecoder().decode(Page.self, from: await request(path, filters: filters)).data
}

private func run() async throws {
    let mode = CommandLine.arguments.dropFirst().first
    guard ["prepare", "check", "verify"].contains(mode) else { fail("Specify prepare, check or verify") }
    let apps = try await resources("apps", ["bundleId": bundle])
    let app = apps.first { $0.attributes.bundleId == bundle }
    if let app {
        print("Cheerio app record https://appstoreconnect.apple.com/apps/\(app.id)/testflight/ios")
    } else {
        print("No visible App Store Connect app record for \(bundle)")
    }
    if mode == "prepare" {
        var missing: [(String, String)] = []
        for (identifier, name) in [(bundle, "Cheerio iPhone"), (bundle + ".activity", "Cheerio Recording Activity")] {
            let found = try await resources("bundleIds", ["identifier": identifier])
            if found.contains(where: { $0.attributes.identifier == identifier }) {
                print("Registered \(identifier)")
            } else {
                print("Missing \(identifier)")
                missing.append((identifier, name))
            }
        }
        for (identifier, name) in missing {
            _ = try await request("bundleIds", filters: [:], registration: ["identifier": identifier, "platform": "IOS", "name": name])
            print("Registered new identifier \(identifier)")
        }
        return
    }
    guard let app else { fail("Create the iOS app record for \(bundle) in App Store Connect before uploading.") }
    guard mode == "verify" else { return }
    let version = required("BUILD_NUMBER")
    for _ in 0..<40 {
        let builds = try await resources("builds", ["app": app.id, "version": version, "preReleaseVersion.platform": "IOS"])
        if let build = builds.first(where: { $0.attributes.version == version }) {
            switch build.attributes.processingState {
            case "VALID":
                print("Apple processed Cheerio build \(version) successfully.")
                print("https://appstoreconnect.apple.com/apps/\(app.id)/testflight/ios/\(build.id)")
                return
            case "INVALID", "FAILED": fail("Apple rejected build \(version) during processing.")
            default: break
            }
        }
        try await Task.sleep(for: .seconds(30))
    }
    fail("Upload completed but Apple has not confirmed processing. Check TestFlight before retrying.")
}

do { try await run() } catch { fail("App Store Connect check failed (\(type(of:error))). Check connectivity and key format.") }
