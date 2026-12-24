import AVFoundation
import Foundation
import SwiftData
import Testing

@testable import CheerioKit

@Suite struct ServerSyncTests {
    private var config: ServerConfiguration {
        ServerConfiguration(
            issuer: URL(string: "https://login.example/staff")!,
            authorizationEndpoint: URL(string: "https://login.example/oauth/authorize")!,
            tokenEndpoint: URL(string: "https://login.example/oauth/token")!,
            resource: URL(string: "https://team.example/cheerio/api")!, clientId: "meeting-sync-client",
            scope: "offline_access meetings:write")
    }

    @Test func discoveryPinsBothOrigins() throws {
        let api = try ServerConfiguration.api(for: "https://team.example/cheerio/")
        #expect(api == config.resource)
        try config.validate(api: api)
        for address in [
            "http://team.example", "https://x@team.example", "https://team.example/other",
            "https://team.example/?fake=x", "https://team.example#other", "https://team.example/%2e%2e",
        ] {
            #expect(throws: SyncError.invalidServer) { try ServerConfiguration.api(for: address) }
        }
        #expect(throws: SyncError.invalidServer) {
            try config.validate(api: URL(string: "https://another.example/cheerio/api")!)
        }
        let foreign = ServerConfiguration(
            issuer: config.issuer, authorizationEndpoint: config.authorizationEndpoint,
            tokenEndpoint: URL(string: "https://other.example/token")!, resource: config.resource, clientId: config.clientId,
            scope: config.scope)
        #expect(throws: SyncError.invalidServer) { try foreign.validate(api: api) }
    }

    @Test func serverLabelsShowTheDestinationWithoutOpaqueIDs() throws {
        #expect(config.displayHost == "team.example")
        let custom = ServerConfiguration(
            issuer: config.issuer, authorizationEndpoint: config.authorizationEndpoint, tokenEndpoint: config.tokenEndpoint,
            resource: try ServerConfiguration.api(for: "https://team.example:8443/cheerio/"),
            clientId: config.clientId, scope: config.scope)
        #expect(custom.displayHost == "team.example:8443")

        let team = "123456789012345678"
        let subject = "oidc|abc"
        for opaque in [team, subject, "  55555555 ", ""] {
            #expect(ServerAccount(subject: subject, team: team, name: opaque).displayName == nil)
        }
        #expect(ServerAccount(subject: subject, team: team, name: " Casey ").displayName == "Casey")
    }

    @Test func onlineOnlyScopeLeavesConsentToTheProvider() throws {
        let online = ServerConfiguration(
            issuer: config.issuer, authorizationEndpoint: config.authorizationEndpoint, tokenEndpoint: config.tokenEndpoint,
            resource: config.resource, clientId: config.clientId, scope: "openid meetings:write")
        let start = try ServerAuthorization().start(online)
        let items = URLComponents(url: start, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(!items.contains { $0.name == "prompt" })
    }

    @Test(arguments: [false, true])
    @MainActor func browserReturnFromBackgroundQueue(cancelled: Bool) async {
        let flow = ServerAuthorization()
        let callback = URL(string: ServerAuthorization.callback + "?code=ok&state=" + flow.state)!
        let (url, state) = await withCheckedContinuation { continuation in
            let completion = flow.browserCompletion { url, state in
                MainActor.preconditionIsolated()
                continuation.resume(returning: (url, state))
            }
            DispatchQueue.global().async {
                dispatchPrecondition(condition: .notOnQueue(.main))
                if cancelled {
                    completion(nil, CancellationError())
                } else {
                    completion(callback, nil)
                }
            }
        }
        #expect(url == (cancelled ? nil : callback))
        #expect(state == flow.state)
    }

    @Test func oneTimeCallbackMustMatchTheSession() throws {
        let flow = ServerAuthorization()
        let other = ServerAuthorization()
        #expect(flow.state != other.state)
        #expect(flow.verifier != other.verifier)
        #expect(flow.verifier.count == 43)
        let start = try flow.start(config)
        let query = URLComponents(url: start, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(query.first { $0.name == "prompt" }?.value == "consent")
        #expect(query.first { $0.name == "code_challenge_method" }?.value == "S256")
        #expect(query.first { $0.name == "client_id" }?.value == "meeting-sync-client")
        #expect(query.first { $0.name == "scope" }?.value == "offline_access meetings:write")
        #expect(query.first { $0.name == "resource" }?.value == config.resource.absoluteString)
        #expect(query.first { $0.name == "state" }?.value == flow.state)
        #expect(!start.absoluteString.contains(flow.verifier))
        let raw = ServerAuthorization.callback + "?code=a%2Bb&state=" + flow.state
        let code = try flow.code(from: URL(string: raw)!, issuer: config.issuer)
        #expect(String(decoding: ServerAuthorization.form(["code": code]), as: UTF8.self) == "code=a%2Bb")
        for invalid in [
            raw + "&code=c", raw + "&state=x", raw + "&error=denied", raw + "#fragment",
            raw + "&iss=https://other.example", raw.replacingOccurrences(of: flow.state, with: other.state),
            raw.replacingOccurrences(of: "/oauth/", with: "//host/oauth/"),
        ] {
            #expect(throws: SyncError.signIn) { try flow.code(from: URL(string: invalid)!, issuer: config.issuer) }
        }
    }

    @Test func discoveryCanChooseTheClientAndScope() throws {
        let payload = """
            {
                "issuer": "https://login.example/staff",
                "authorizationEndpoint": "https://login.example/oauth/authorize",
                "tokenEndpoint": "https://login.example/oauth/token",
                "resource": "https://team.example/cheerio/api",
                "clientId": "registered+client",
                "scope": "openid provider+sync"
            }
            """
        let configured = try JSONDecoder().decode(ServerConfiguration.self, from: Data(payload.utf8))
        try configured.validate(api: config.resource)
        let start = try ServerAuthorization().start(configured)
        let query = try #require(URLComponents(url: start, resolvingAgainstBaseURL: false))
        #expect(query.queryItems?.first { $0.name == "client_id" }?.value == "registered+client")
        #expect(query.queryItems?.first { $0.name == "scope" }?.value == "openid provider+sync")
        #expect(query.percentEncodedQuery?.contains("client_id=registered%2Bclient") == true)
        #expect(query.percentEncodedQuery?.contains("scope=openid%20provider%2Bsync") == true)

        var fields = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: String])
        fields.removeValue(forKey: "scope")
        let missingScope = try JSONEncoder().encode(fields)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ServerConfiguration.self, from: missingScope) }
    }

    @Test func invalidClientAndScopeCannotBeDiscovered() throws {
        for (id, scope) in [
            ("", "openid"),
            ("  ", "openid"),
            ("client\nother", "openid"),
            ("client", ""),
            ("client", "openid\nother"),
            ("client", "openid  other"),
            ("client", "openid \"other\""),
        ] {
            let invalid = ServerConfiguration(
                issuer: config.issuer, authorizationEndpoint: config.authorizationEndpoint,
                tokenEndpoint: config.tokenEndpoint, resource: config.resource,
                clientId: id, scope: scope)
            #expect(throws: SyncError.invalidServer) { try invalid.validate(api: config.resource) }
        }
    }

    private func connection(subject: String, team: String) -> ServerConnection {
        ServerConnection(
            config: config, account: ServerAccount(subject: subject, team: team, name: "Example"),
            sessionID: UUID(), access: "synthetic", refresh: nil)
    }

    @Test func meetingAndVoiceRequestsRequireBothIdentityHeaders() throws {
        let client = connection(subject: "user+one %2F", team: "test/group café")
        for (method, path) in [
            ("GET", "meetings"), ("GET", "meetings/id"), ("PUT", "meetings/id"),
            ("GET", "voices"), ("GET", "voices/id"), ("PUT", "voices/me"), ("DELETE", "voices/me"),
        ] {
            let request = try client.dataRequest(path, method: method)
            #expect(request.value(forHTTPHeaderField: "X-Cheerio-Subject") == "user%2Bone%20%252F")
            #expect(request.value(forHTTPHeaderField: "X-Cheerio-Team") == "test%2Fgroup%20caf%C3%A9")
        }
        for invalid in [connection(subject: "", team: "team"), connection(subject: "user", team: "")] {
            #expect(throws: SyncError.identityChanged) { try invalid.dataRequest("voices/me", method: "DELETE") }
        }
        #expect(ServerHTTP.Purpose.data.failure(for: 403) == .forbidden)
        #expect(ServerHTTP.Purpose.voiceSample.failure(for: 403) == .forbidden)
    }

    @Test func renewalMatchesOpaqueIdentifiersByteForByte() throws {
        let original = connection(subject: "café", team: "résumé")
        for changed in [
            connection(subject: "cafe\u{301}", team: "résumé"),
            connection(subject: "café", team: "résume\u{301}"),
        ] {
            #expect(throws: SyncError.identityChanged) { try original.renewing(with: changed) }
        }
        let renewed = try original.renewing(with: connection(subject: "café", team: "résumé"))
        #expect(renewed.sessionID == original.sessionID)
    }

    @Test func newConnectionSyncStartsAtSignInAndTurningItOffSurvivesRestore() throws {
        let connected = Date.now
        let session = UUID()
        let old = Meeting(title: "Before", startedAt: connected.addingTimeInterval(-10))
        old.uuid = UUID()
        old.endedAt = connected
        let new = Meeting(title: "After", startedAt: connected.addingTimeInterval(1))
        let id = UUID()
        new.uuid = id
        new.endedAt = connected.addingTimeInterval(2)

        var ledger = MeetingSyncLedger(enabledSince: connected)
        ledger.finished(old)
        ledger.finished(new)
        #expect(ledger.pending == [id])
        ledger.enable(at: nil)
        let saved = MeetingSyncLedger.Saved(sessionID: session, ledger: ledger)
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(MeetingSyncLedger.Saved.self, from: data)
        var restored = try #require(decoded.restore(for: session))
        #expect(restored.enabledSince == nil)
        restored.finished(new)
        #expect(restored.pending.isEmpty)
        restored.enable(at: connected.addingTimeInterval(3))
        restored.finished(new)
        #expect(restored.pending.isEmpty)
    }

    @Test func completionQueueDoesNotBackfillOrOverwrite() throws {
        let meeting = Meeting(title: "Fixture")
        let id = UUID()
        meeting.uuid = id
        let now = meeting.startedAt
        var ledger = MeetingSyncLedger()
        ledger.finished(meeting)
        #expect(ledger.pending.isEmpty)
        ledger.enable(at: now)
        ledger.finished(meeting)
        meeting.endedAt = now
        meeting.kind = .directive
        ledger.finished(meeting)
        meeting.kind = .meeting
        meeting.wasAbandoned = true
        ledger.finished(meeting)
        meeting.wasAbandoned = false
        ledger.enable(at: now.addingTimeInterval(1))
        ledger.finished(meeting)
        #expect(ledger.pending.isEmpty)
        ledger.enable(at: now)
        meeting.kindRaw = "unknown"
        ledger.finished(meeting)
        meeting.kind = .meeting
        meeting.pendingProcessingPlan = ProcessingPlan(runCallback: true, callbackPrompt: "legacy")
        ledger.finished(meeting)
        #expect(ledger.pending.isEmpty)
        meeting.pendingProcessingPlan = nil
        ledger.finished(meeting)
        ledger.finished(meeting)
        let data = try JSONEncoder().encode(ledger)
        ledger = try JSONDecoder().decode(MeetingSyncLedger.self, from: data)
        #expect(ledger.pending == [id])
        ledger.accepted(id, version: 2)
        ledger.conflict(id)
        ledger.finished(meeting)
        #expect(ledger.pending.isEmpty)
        #expect(ledger.versions[id] == 2)
        #expect(ledger.conflicts.contains(id))
        meeting.uuid = UUID()
        ledger.finished(meeting)
        ledger.enable(at: nil)
        #expect(ledger.pending.isEmpty)
    }

    @Test func lockedCompletionsStayWithTheOriginalSessionAcrossRestart() throws {
        // The Mac used this on-disk schema before locked completions were supported.
        struct Previous: Codable {
            let sessionID: UUID
            let ledger: MeetingSyncLedger
        }
        let session = UUID()
        let entry = Meeting(title: "During lock")
        let id = UUID()
        entry.uuid = id
        entry.endedAt = .now
        var ledger = MeetingSyncLedger()
        ledger.enable(at: entry.startedAt)
        let prior = try JSONEncoder().encode(Previous(sessionID: session, ledger: ledger))
        var saved = try JSONDecoder().decode(MeetingSyncLedger.Saved.self, from: prior)
        let added = saved.recordWhileLocked(entry)
        let duplicate = saved.recordWhileLocked(entry)
        #expect(added)
        #expect(!duplicate)
        let encoded = try JSONEncoder().encode(saved)
        let restarted = try JSONDecoder().decode(MeetingSyncLedger.Saved.self, from: encoded)
        #expect(restarted.restore(for: UUID()) == nil)
        #expect(restarted.restore(for: session)?.pending == [id])
        #expect(!String(decoding: encoded, as: UTF8.self).contains(entry.title))
    }

    @Test func lockedCompletionsHonorOptInAndEligibility() {
        let entry = Meeting(title: "Local only")
        entry.uuid = UUID()
        entry.endedAt = .now
        var ledger = MeetingSyncLedger()
        let session = UUID()
        var off = MeetingSyncLedger.Saved(sessionID: session, ledger: ledger)
        let disabled = off.recordWhileLocked(entry)
        #expect(!disabled)
        ledger.enable(at: entry.startedAt.addingTimeInterval(1))
        var late = MeetingSyncLedger.Saved(sessionID: session, ledger: ledger)
        let tooEarly = late.recordWhileLocked(entry)
        #expect(!tooEarly)
        ledger.enable(at: entry.startedAt)
        var saved = MeetingSyncLedger.Saved(sessionID: session, ledger: ledger)
        entry.kind = .directive
        let directive = saved.recordWhileLocked(entry)
        #expect(!directive)
        entry.kind = .meeting
        entry.wasAbandoned = true
        let abandoned = saved.recordWhileLocked(entry)
        #expect(!abandoned)
        #expect(saved.restore(for: session)?.pending.isEmpty == true)
    }

    @Test func rejectedMeetingDoesNotBlockQueueAndCanBeReselected() throws {
        let rejected = UUID()
        let next = UUID()
        var ledger = MeetingSyncLedger()
        ledger.enable(at: .distantPast)
        for id in [rejected, next] {
            let entry = Meeting(title: "Synthetic")
            entry.uuid = id
            entry.endedAt = .now
            ledger.finished(entry)
        }
        ledger.reject(rejected)
        #expect(ledger.pending == [next])
        #expect(ledger.rejected == [rejected])

        ledger = try JSONDecoder().decode(MeetingSyncLedger.self, from: JSONEncoder().encode(ledger))
        #expect(ledger.pending == [next])
        #expect(ledger.rejected == [rejected])
        ledger.accepted(rejected, version: 1)
        #expect(ledger.rejected.isEmpty)
        #expect(ledger.pending == [next])
    }

    @MainActor
    @Test func downloadPreservesLocalWorkAndTreatsRemoteActionsAsUntrusted() throws {
        let container = try ModelContainer(
            for: Meeting.self, TranscriptSegment.self, EnrolledSpeaker.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let original = Meeting(title: "Synthetic meeting")
        original.endedAt = .now
        original.roughNotes = "Remote"
        original.segments = [TranscriptSegment(channel: .me, text: "Test", startTime: 0, endTime: 1)]
        original.actionItems = [ActionItem(text: "Review", isOwner: true, disposition: .actionable)]
        let value = original.export(ownerNames: [])
        let id = try value.importIfAbsent(in: context)
        #expect(id == value.uuid)
        let all = try context.fetch(FetchDescriptor<Meeting>())
        let item = try #require(all.first)
        #expect(item.segments.first?.text == "Test")
        #expect(item.audioDirectory == nil)
        #expect(item.actionItems.first?.disposition == .followUp)
        item.roughNotes = "Local work"
        #expect(throws: SyncError.duplicate) { try value.importIfAbsent(in: context) }
        let copy = try value.importIfAbsent(in: context, asCopy: true)
        #expect(copy != id)
        #expect(item.roughNotes == "Local work")
        #expect(try context.fetchCount(FetchDescriptor<Meeting>()) == 2)
    }

    @Test func dataExpiryDoesNotBlockNextIdentityCheck() {
        #expect(ServerHTTP.Purpose.data.failure(for: 401) == .retrySession)
        #expect(ServerHTTP.Purpose.voiceSample.failure(for: 401) == .retrySession)
        #expect(ServerHTTP.Purpose.authentication.failure(for: 401) == .signIn)
        #expect(ServerHTTP.Purpose.data.failure(for: 403) == .forbidden)
        #expect(ServerHTTP.Purpose.data.failure(for: 409) == .conflict)
    }

    @Test func staleVoiceIsDistinctFromMissingServerAndMeeting() {
        #expect(ServerHTTP.Purpose.voiceSample.failure(for: 404) == .voiceUnavailable)
        #expect(ServerHTTP.Purpose.discovery.failure(for: 404) == .invalidServer)
        #expect(ServerHTTP.Purpose.data.failure(for: 404) == .notFound)
    }

    @Test func teamCleanupFindsFilesWithoutRowsAndKeepsUnrelatedFiles() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try TeamSample.removeWithdrawnFiles(in: folder, keeping: [])
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let retained = UUID()
        let stale = UUID()
        let keep = retained.uuidString + ".caf"
        let orphan = stale.uuidString + ".caf"
        let unrelated = ["personal.caf", stale.uuidString + ".txt", "." + orphan, "notes-" + orphan]
        for name in [keep, orphan] + unrelated {
            try Data([1]).write(to: folder.appending(path: name))
        }
        #expect(TeamSample.id(for: TeamSample.path(stale)) == stale)
        #expect(TeamSample.id(for: "Speakers/" + orphan) == nil)
        #expect(TeamSample.id(for: TeamSample.directory + "../" + orphan) == nil)
        try TeamSample.removeWithdrawnFiles(in: folder, keeping: [retained])
        #expect(Set(try manager.contentsOfDirectory(atPath: folder.path)) == Set(unrelated + [keep]))
        try TeamSample.removeWithdrawnFiles(in: folder, keeping: [])
        try TeamSample.removeWithdrawnFiles(in: folder, keeping: [])
        #expect(Set(try manager.contentsOfDirectory(atPath: folder.path)) == Set(unrelated))
    }

    @Test func unsafeTeamCleanupFailsWithoutFollowingLinksOrRemovingDirectories() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let folder = root.appending(path: "TeamVoices", directoryHint: .isDirectory)
        let target = root.appending(path: "Other", directoryHint: .isDirectory)
        let file = target.appending(path: UUID().uuidString + ".caf")
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try Data([1]).write(to: file)
        try manager.createSymbolicLink(at: folder, withDestinationURL: target)
        #expect(throws: SyncError.storage) { try TeamSample.removeWithdrawnFiles(in: folder, keeping: []) }
        #expect(manager.fileExists(atPath: file.path))
        try manager.removeItem(at: folder)
        try manager.createDirectory(at: folder.appending(path: file.lastPathComponent), withIntermediateDirectories: true)
        #expect(throws: SyncError.storage) { try TeamSample.removeWithdrawnFiles(in: folder, keeping: []) }
        #expect(manager.fileExists(atPath: folder.appending(path: file.lastPathComponent).path))
    }

    @Test func syntheticVoiceIsBoundedAndCanPrimeTheLocalReader() throws {
        for size in [0, 159_998, 160_001, TeamSample.maximumBytes + 2] {
            #expect(throws: SyncError.voice) { try TeamSample.validate(Data(count: size)) }
        }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: file) }
        let pcm = Data(repeating: 4, count: 6 * 32_000)
        try TeamSample.save(pcm, to: file)
        let result = try TeamSample.encode(recording: file)
        #expect(result.count == pcm.count)
        #expect(result.contains { $0 != 0 })

        // A longer recording is refused unless the caller lets someone hear the cut.
        let long = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: long) }
        let input = try AVAudioFile(forReading: file)
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)))
        try input.read(into: buffer)
        do {
            let output = try AVAudioFile(forWriting: long, settings: input.fileFormat.settings)
            for _ in 0..<11 { try output.write(from: buffer) }
        }
        #expect(throws: SyncError.voice) { try TeamSample.encode(recording: long) }
        #expect(try TeamSample.encode(recording: long, trimming: true).count == TeamSample.maximumBytes)
    }
}
