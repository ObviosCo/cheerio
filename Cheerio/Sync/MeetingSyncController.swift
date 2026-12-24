import CheerioKit
import Foundation
import Observation
import SwiftData

/// Lives with the app rather than a window. Capture only emits a local completion
/// event. No network operation gates the recorder or processing.
@MainActor
@Observable
final class MeetingSyncController {
    private let context: ModelContext
    private let capture: CaptureSession
    private let login = ServerLogin()
    private let preview: Bool
    private var connection: ServerConnection?
    private var pendingRotation: ServerConnection?
    private static let connectedKey = "CheerioServer.connected"
    private static let ledgerKey = "CheerioServer.ledger"
    private static let cleanupKey = "CheerioServer.disconnectCleanupPending"
    private(set) var busy = false
    private(set) var issue: String?
    private var notice = ""
    var status: String { issue ?? notice }
    private(set) var voices: [TeamVoice] = []
    private(set) var page: MeetingPage?
    private(set) var offset = 0
    private(set) var ledger = MeetingSyncLedger()
    private(set) var needsSignIn = false
    private(set) var needsUnlock = false
    private(set) var needsCleanup = false
    var account: ServerAccount? { connection?.account }
    var serverHost: String { connection?.config.displayHost ?? "Cheerio Server" }
    var server: String { connection?.config.resource.deletingLastPathComponent().absoluteString ?? "" }
    var assistantURL: String { connection?.config.resource.deletingLastPathComponent().appending(path: "mcp").absoluteString ?? "" }
    var enabled: Bool { ledger.enabledSince != nil }
    var idle: Bool { capture.state == .idle && !capture.isProcessingInBackground }

    #if DEBUG && targetEnvironment(simulator)
        func previewServer(_ client: ServerConnection) {
            guard preview else { return }
            connection = client
            ledger = MeetingSyncLedger(enabledSince: .now)
            confirm("Server history refreshed.")
        }
    #endif

    init(context: ModelContext, capture: CaptureSession, preview: Bool = false) {
        self.context = context
        self.capture = capture
        self.preview = preview
        // Scratch homes still share the real preferences and login Keychain.
        guard !preview else { return }
        capture.onMeetingFinished = { [weak self] meeting in self?.finished(meeting) }
        needsCleanup = UserDefaults.standard.bool(forKey: Self.cleanupKey)
        if needsCleanup {
            issue = "Sync is off. Finish disconnecting to remove saved connection data."
        } else if UserDefaults.standard.bool(forKey: Self.connectedKey) {
            restore()
        }
        Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                guard let self else { return }
                await self.retry()
            }
        }
    }

    private func finished(_ meeting: Meeting) {
        if needsUnlock {
            // Record only the eligible ID. Do not restore a connection, prompt
            // for the Keychain or start a request from a locked completion.
            guard !needsCleanup, UserDefaults.standard.bool(forKey: Self.connectedKey),
                var saved = savedLedger(), saved.recordWhileLocked(meeting)
            else { return }
            persist(saved)
            return
        }
        guard enabled else { return }
        ledger.finished(meeting)
        persist()
        Task { await retry() }
    }

    private func savedLedger() -> MeetingSyncLedger.Saved? {
        guard let data = UserDefaults.standard.data(forKey: Self.ledgerKey) else { return nil }
        return try? JSONDecoder().decode(MeetingSyncLedger.Saved.self, from: data)
    }

    private func persist() {
        guard !preview, let connection else { return }
        persist(.init(sessionID: connection.sessionID, ledger: ledger))
    }

    private func persist(_ saved: MeetingSyncLedger.Saved) {
        do {
            let data = try JSONEncoder().encode(saved)
            UserDefaults.standard.set(data, forKey: Self.ledgerKey)
        } catch {
            issue = "Couldn’t save the sync queue. Your meetings remain on this device."
        }
    }

    func restore() {
        guard !preview, !needsCleanup, connection == nil, UserDefaults.standard.bool(forKey: Self.connectedKey) else { return }
        do {
            let saved = try ServerKeychain.load()
            connection = saved
            needsUnlock = false
            ledger = savedLedger()?.restore(for: saved.sessionID) ?? MeetingSyncLedger()
            confirm("")
            Task { await retry() }
        } catch {
            needsUnlock = true
            issue = "Unlock your Keychain to reconnect. Disconnecting clears pending uploads."
        }
    }

    func signIn(address: String, automaticSync: Bool = false) async {
        guard !preview, !busy, !needsCleanup, !needsUnlock, connection == nil, idle else { return }
        busy = true
        defer { busy = false }
        do {
            let client = try await login.connect(address, whileIdle: { self.idle })
            try ServerKeychain.save(client)
            connection = client
            needsSignIn = false
            // Only a new connection takes the setup switch's value. Restore and
            // renewal keep the saved choice and original eligibility boundary.
            ledger = MeetingSyncLedger(enabledSince: automaticSync ? .now : nil)
            UserDefaults.standard.set(true, forKey: Self.connectedKey)
            confirm(automaticSync ? "Automatic sync is on." : "Connected. Automatic uploads are off.")
            persist()
        } catch {
            report(error)
        }
    }

    /// Never carry a queue across accounts or issuers, even if the same
    /// display name or URL is reused. Preserve the ledger for a renewed grant.
    func renew() async {
        guard !busy, idle, needsSignIn, let previous = connection else { return }
        busy = true
        defer { busy = false }
        do {
            let fresh = try await login.connect(server, whileIdle: { self.idle })
            let renewed = try previous.renewing(with: fresh)
            try ServerKeychain.save(renewed)
            connection = renewed
            pendingRotation = nil
            needsSignIn = false
            confirm("Signed in again.")
            Task { await retry() }
        } catch { report(error) }
    }

    func disconnect() {
        guard !preview, !busy else { return }
        // A confirmation can outlive the idle state. Attribution may still need
        // the downloaded references, including while the Keychain is locked.
        guard idle else {
            report(SyncError.busy)
            return
        }
        // Shut down automatic work even if the Keychain is locked or a file
        // cannot be removed. A restart during cleanup must never restore it.
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: Self.cleanupKey)
        defaults.removeObject(forKey: Self.connectedKey)
        defaults.removeObject(forKey: Self.ledgerKey)
        connection = nil
        pendingRotation = nil
        needsSignIn = false
        ledger = MeetingSyncLedger()
        needsUnlock = false
        needsCleanup = true
        page = nil
        offset = 0
        voices = []

        var cleaned = true
        do {
            try removeWithdrawn(keeping: [])
        } catch {
            cleaned = false
        }
        do {
            try ServerKeychain.delete()
        } catch {
            cleaned = false
        }
        if cleaned {
            defaults.removeObject(forKey: Self.cleanupKey)
            needsCleanup = false
            confirm("Disconnected. Your meetings remain on this device and on the server.")
        } else {
            issue = "Sync is off. Some connection data could not be removed. Finish disconnecting to try again."
        }
    }

    func setEnabled(_ value: Bool) {
        guard connection != nil, !busy, !value || (idle && !needsSignIn) else { return }
        ledger.enable(at: value ? .now : nil)
        confirm(value ? "Only meetings started from now on will upload automatically." : "Automatic uploads are off.")
        persist()
    }

    /// Keep an unsaved rotation separate. A locked Keychain must block every
    /// batch until the replacement has been written and its identity rechecked.
    private func persistRotation() throws {
        guard let pendingRotation else { return }
        try ServerKeychain.save(pendingRotation)
        connection = pendingRotation
        self.pendingRotation = nil
    }

    /// Serialize sign-in, token rotation, uploads and account changes. Recheck
    /// the idle gate after suspension before starting another request.
    private func perform(_ action: (ServerConnection) async throws -> String) async {
        guard !preview, !busy, !needsSignIn, idle else { return }
        busy = true
        defer { busy = false }
        do {
            try persistRotation()
            guard let connection else { return }
            let client = try await connection.verified(whileIdle: { self.idle }) { rotated in
                self.pendingRotation = rotated
                try self.persistRotation()
            }
            guard idle else { throw SyncError.busy }
            confirm(try await action(client))
        } catch {
            report(error)
        }
    }

    private func confirm(_ message: String) {
        issue = nil
        notice = message
    }

    private func report(_ error: Error) {
        if connection != nil, let reason = error as? SyncError, [.signIn, .forbidden, .identityChanged].contains(reason) {
            needsSignIn = true
        }
        issue =
            switch error {
            case SyncError.phoneRegistration:
                "This server needs an iPhone sign-in registration. Ask its operator to configure OIDC_IPHONE_CLIENT_ID."
            case SyncError.invalidServer: "Check your HTTPS server address and its sign-in settings."
            case SyncError.signIn: connection == nil ? "Sign-in didn’t complete. Try again." : "Session expired. Sign in again to resume."
            case SyncError.retrySession:
                "The session expired during this request. Pending uploads will retry while idle. Try manual actions again."
            case SyncError.voiceUnavailable:
                "This voice sample is no longer available. Refresh Team voices to update the list and remove old samples."
            case SyncError.notFound: "The server couldn’t find the requested item. Refresh the list or check the server settings."
            case SyncError.forbidden: "Access denied. Check your permissions with the server operator."
            case SyncError.identityChanged: "Account or team changed. Sign in with the original account or disconnect to switch."
            case SyncError.duplicate: "This device already has that meeting. Download a separate copy to compare."
            case SyncError.conflict: "The server has a different version. Download a separate copy to compare. Both versions are intact."
            case SyncError.rejected: "The server rejected the upload. Review the selected item before trying again."
            case SyncError.tooLarge: "The meeting exceeds the server’s size limit. It remains on this device."
            case SyncError.voice: "Record a clear sample lasting 5–60 seconds."
            case SyncError.storage where pendingRotation != nil:
                "Sync paused. Unlock your Keychain and retry to save the renewed sign-in. Quitting may require signing in again."
            case SyncError.storage: "Check local storage and Keychain access, then try again."
            case SyncError.busy: "Wait for recording and processing to finish."
            case is URLError, SyncError.unavailable:
                "Server unavailable. Pending uploads will retry while idle. Your library is still available."
            default: "Couldn’t confirm the change. Refresh or try again. Your local meetings are safe."
            }
    }

    func retry() async {
        guard enabled, !ledger.pending.isEmpty else { return }
        await upload(ledger.pending)
    }

    func uploadSelected(_ ids: [UUID]) async {
        // A one-time selection does not grant ongoing permission to upload
        // this meeting or future edits. Offline manual sends require a new click.
        await upload(Array(Set(ids)))
    }

    private func upload(_ ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        await perform { client in
            let ownerNames = SpeakerLabeling.ownerNames(context: context)
            var sent = 0
            var conflicts = 0
            var oversized = 0
            var rejected = 0
            for id in ids {
                guard idle else { throw SyncError.busy }
                let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.uuid == id })
                guard let entry = try context.fetch(descriptor).first, entry.isSyncEligible,
                    let snapshot = entry.readOnlyExport(ownerNames: ownerNames)
                else {
                    ledger.skip(id)
                    persist()
                    continue
                }
                // Backfill or autosave may have left an ID only in memory.
                // Never create a remote copy until this snapshot is durable.
                do { try context.save() } catch { throw SyncError.storage }
                do {
                    let version = try await client.upload(snapshot, version: ledger.versions[id] ?? 0)
                    ledger.accepted(id, version: version)
                    sent += 1
                } catch SyncError.conflict {
                    ledger.conflict(id)
                    conflicts += 1
                } catch SyncError.tooLarge {
                    ledger.reject(id)
                    oversized += 1
                } catch SyncError.rejected {
                    ledger.reject(id)
                    rejected += 1
                }
                persist()
            }
            if conflicts > 0 { throw SyncError.conflict }
            if oversized > 0 { throw SyncError.tooLarge }
            if rejected > 0 { throw SyncError.rejected }
            return sent == 1 ? "Meeting uploaded." : "Uploaded \(sent) meetings."
        }
    }

    func refresh(_ start: Int = 0, query: String = "") async {
        await perform { client in
            page = try await client.meetings(offset: start, query: query)
            offset = start
            return "Server history refreshed."
        }
    }

    func refreshVoices() async {
        await perform { client in
            voices = try await client.voices()
            guard idle else { throw SyncError.busy }
            try removeWithdrawn(keeping: Set(voices.filter { !$0.mine }.map(\.id)))
            return "Team voices refreshed."
        }
    }

    func download(_ id: UUID, asCopy: Bool) async {
        await perform { client in
            let result = try await client.meeting(id)
            guard idle else { throw SyncError.busy }
            let imported = try result.meeting.importIfAbsent(in: context, asCopy: asCopy)
            if !asCopy {
                ledger.accepted(imported, version: result.version)
                persist()
            }
            return asCopy ? "Added a separate server copy to your library." : "Added to your library."
        }
    }

    func share(name: String, pcm: Data) async {
        await perform { client in
            let voice = try await client.share(name: name, pcm: pcm)
            voices.removeAll(where: \.mine)
            voices.append(voice)
            return "Your enrollment recording is available to your team."
        }
    }

    func withdraw() async {
        await perform { client in
            try await client.withdraw()
            voices.removeAll(where: \.mine)
            return "Withdrawn. Teammates can no longer download this sample."
        }
    }

    static func path(_ id: UUID) -> String { TeamSample.path(id) }

    func use(_ voice: TeamVoice) async {
        guard !voice.mine else { return }
        await perform { client in
            let pcm = try await client.downloadVoice(voice.id)
            guard idle else { throw SyncError.busy }
            let path = Self.path(voice.id)
            let name = voice.name + " (team)"
            let enrolled = try context.fetch(FetchDescriptor<EnrolledSpeaker>())
            guard !enrolled.contains(where: { $0.audioPath == path || $0.name.caseInsensitiveCompare(name) == .orderedSame })
            else { return "A voice with this name is already enrolled. Check Participants." }
            let file = try AudioStorage.url(forRelativePath: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let speaker = EnrolledSpeaker(name: name, audioPath: path, duration: Double(pcm.count) / 32_000)
            do {
                try TeamSample.save(pcm, to: file)
                context.insert(speaker)
                try context.save()
            } catch {
                if speaker.modelContext != nil { context.delete(speaker) }
                try? AudioStorage.removeFile(atRelativePath: path)
                throw SyncError.storage
            }
            return "Added to Participants. Choose the team voice under “Who was here”."
        }
    }

    private func removeWithdrawn(keeping ids: Set<UUID>) throws {
        // Files can outlive their row after a crash or a failed removal in
        // Participants. Scan the dedicated directory even if there are no rows.
        try TeamSample.removeWithdrawnFiles(keeping: ids)
        let enrolled = try context.fetch(FetchDescriptor<EnrolledSpeaker>())
        for speaker in enrolled {
            guard let id = TeamSample.id(for: speaker.audioPath), !ids.contains(id) else { continue }
            context.delete(speaker)
        }
        try context.save()
    }
}
