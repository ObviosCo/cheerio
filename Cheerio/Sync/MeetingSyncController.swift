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
    /// Nil until this server says whether it can share identities.
    private(set) var sharesPeople: Bool?
    /// Nil until this server says whether it can store voiceprints.
    private(set) var sharesVoiceprints: Bool?
    /// Shared recordings that no voiceprint can be made from. Not tried again until relaunch.
    private var unconvertible = Set<UUID>()
    /// This account's own record. An empty name means it was withdrawn.
    private(set) var me: SharedPerson?
    private(set) var people: [SharedPerson] = []
    private(set) var guests: [SharedGuest] = []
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
    /// Meetings open in an editor. Set through `holdsServerChanges(to:)`.
    var editing = Set<UUID>()
    /// The iPhone has one switch for sync in both directions. The Mac's covers
    /// uploads only.
    private var pullsAutomatically: Bool {
        #if os(iOS)
            enabled
        #else
            true
        #endif
    }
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
            var tick = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                guard let self else { return }
                await self.retry()
                // Names and older meetings change rarely. Check for them about once an hour.
                tick += 1
                let hourly = tick.isMultiple(of: 30)
                await self.pull(everything: hourly)
                if hourly { await self.refreshPeople(quietly: true) }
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
            Task {
                await retry()
                await pull(everything: true)
                await refreshPeople(quietly: true)
            }
        } catch {
            needsUnlock = true
            issue = "Unlock your Keychain to reconnect. Disconnecting clears pending uploads."
        }
    }

    func signIn(address: String, automaticSync: Bool) async {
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
            Task {
                await retry()
                await pull(everything: true)
            }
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
        sharesPeople = nil
        sharesVoiceprints = nil
        me = nil
        people = []
        guests = []

        var cleaned = true
        do {
            for speaker in try context.fetch(FetchDescriptor<EnrolledSpeaker>()) { speaker.unlinkFromServer() }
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
    ///
    /// Quiet work wasn't asked for, so it leaves the status alone unless the
    /// account needs to sign in again.
    private func perform(quietly: Bool = false, _ action: (ServerConnection) async throws -> String) async {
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
            let message = try await action(client)
            if !quietly { confirm(message) }
        } catch {
            if quietly {
                guard let reason = error as? SyncError, [.signIn, .forbidden, .identityChanged].contains(reason) else { return }
            }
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
                "This voice is no longer available. Refresh People to update the list and remove old voices."
            case SyncError.notFound: "The server couldn’t find the requested item. Refresh the list or check the server settings."
            case SyncError.forbidden: "Access denied. Check your permissions with the server operator."
            case SyncError.identityChanged: "Account or team changed. Sign in with the original account or disconnect to switch."
            case SyncError.personChanged: "This changed on the server first. Check what’s shown now, then try again."
            case SyncError.duplicate: "This device already has that meeting. Download a separate copy to compare."
            case SyncError.conflict: "This meeting changed here and on the server. Open it to choose a version. Both are intact."
            case SyncError.rejected: "The server rejected the upload. Review the selected item before trying again."
            case SyncError.tooLarge: "The meeting exceeds the server’s size limit. It remains on this device."
            case SyncError.voice: "Record a clear sample lasting 5–60 seconds."
            case SyncError.voiceModel: "This copy of Cheerio can’t make voiceprints because its voice model is missing. Install it again."
            case SyncError.storage where pendingRotation != nil:
                "Sync paused. Unlock your Keychain and retry to save the renewed sign-in. Quitting may require signing in again."
            case SyncError.storage: "Check local storage and Keychain access, then try again."
            case SyncError.editing: "Finish editing this meeting, then try again."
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
                guard let entry = try eligible(id) else {
                    ledger.skip(id)
                    persist()
                    continue
                }
                do {
                    do {
                        try await send(entry, id, client, ownerNames: ownerNames)
                    } catch SyncError.conflict {
                        // The server moved on. If its changes don't touch the ones
                        // made here, take them and send the result once more.
                        try requireIdle()
                        let remote = try await client.meeting(id)
                        try requireIdle()
                        guard let entry = try eligible(id) else { throw SyncError.conflict }
                        _ = try merge(remote, into: entry, ownerNames: ownerNames)
                        try await send(entry, id, client, ownerNames: ownerNames)
                    }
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

    private func eligible(_ id: UUID) throws -> Meeting? {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.uuid == id })
        guard let entry = try context.fetch(descriptor).first, entry.isSyncEligible else { return nil }
        return entry
    }

    /// Sends the meeting as it is now, over `version` or the last one agreed with
    /// the server.
    private func send(
        _ entry: Meeting, _ id: UUID, _ client: ServerConnection, ownerNames: Set<String>, over version: Int? = nil
    ) async throws {
        guard let snapshot = entry.readOnlyExport(ownerNames: ownerNames) else { throw SyncError.storage }
        // Backfill or autosave may have left an ID only in memory.
        // Never create a remote copy until this snapshot is durable.
        do { try context.save() } catch { throw SyncError.storage }
        let saved = try await client.upload(snapshot, version: version ?? ledger.versions[id] ?? 0)
        try ledger.accepted(id, version: saved, content: snapshot)
        persist()
    }

    private func merge(
        _ remote: ServerMeeting, into entry: Meeting, ownerNames: Set<String>, replacingLocal: Bool = false
    ) throws -> Bool {
        // An editor may have opened during the download.
        guard !editing.contains(remote.meeting.uuid) else { throw SyncError.editing }
        // Saving can notify observers that read the ledger, so work on a copy.
        var next = ledger
        let changed = try remote.merge(into: entry, ledger: &next, ownerNames: ownerNames, replacingLocal: replacingLocal)
        ledger = next
        persist()
        return changed
    }

    // MARK: Changes made elsewhere

    /// Brings in edits an assistant or another device made to meetings that this
    /// device already shares with the server. Never adds a meeting or sends one.
    func pull(everything: Bool) async {
        guard pullsAutomatically, !ledger.versions.isEmpty else { return }
        await perform(quietly: true) { client in
            _ = try await pull(client, everything: everything)
            return ""
        }
    }

    /// The list is newest first, so its first page covers nearly every edit.
    /// Returns how many meetings changed here.
    private func pull(_ client: ServerConnection, everything: Bool) async throws -> Int {
        let ownerNames = SpeakerLabeling.ownerNames(context: context)
        var updated = 0
        var start = 0
        // Meetings from an earlier app need one download each to learn what the
        // server holds. Spread them out instead of keeping sync busy.
        var unknown = 25
        while true {
            try requireIdle()
            let list = try await client.meetings(offset: start, limit: 100)
            for row in list.meetings {
                let id = row.uuid
                guard let version = ledger.versions[id], !ledger.conflicts.contains(id), !editing.contains(id) else { continue }
                let newer = row.version > version
                guard newer || (row.version == version && ledger.fingerprint(id) == nil && unknown > 0) else { continue }
                guard try eligible(id) != nil else { continue }
                if !newer { unknown -= 1 }
                try requireIdle()
                do {
                    let remote = try await client.meeting(id)
                    // Recording or deleting may have started meanwhile.
                    try requireIdle()
                    guard let entry = try eligible(id) else { continue }
                    if try merge(remote, into: entry, ownerNames: ownerNames) { updated += 1 }
                } catch SyncError.conflict {
                    ledger.conflict(id)
                    persist()
                } catch let error as SyncError where [.notFound, .invalidResponse, .tooLarge, .editing].contains(error) {
                    continue
                } catch is DecodingError {
                    continue
                }
            }
            start += list.meetings.count
            guard everything, !list.meetings.isEmpty, start < list.total else { return updated }
        }
    }

    /// Checks one meeting because the person asked.
    func update(_ id: UUID) async {
        await perform { client in
            let remote = try await client.meeting(id)
            try requireIdle()
            guard let entry = try eligible(id) else { throw SyncError.notFound }
            do {
                let changed = try merge(remote, into: entry, ownerNames: SpeakerLabeling.ownerNames(context: context))
                return changed ? "Updated from the server." : "No new changes on the server."
            } catch SyncError.conflict {
                ledger.conflict(id)
                persist()
                throw SyncError.conflict
            }
        }
    }

    /// The person chose the server's copy over their own edits.
    func keepServerVersion(_ id: UUID) async {
        await perform { client in
            let remote = try await client.meeting(id)
            try requireIdle()
            guard let entry = try eligible(id) else { throw SyncError.notFound }
            _ = try merge(remote, into: entry, ownerNames: SpeakerLabeling.ownerNames(context: context), replacingLocal: true)
            return "This device now has the server’s version."
        }
    }

    /// The person chose their own copy. Replaces only the version just read, so a
    /// newer edit still stops with a conflict.
    func keepLocalVersion(_ id: UUID) async {
        await perform { client in
            let remote = try await client.meeting(id)
            try requireIdle()
            guard let entry = try eligible(id) else { throw SyncError.notFound }
            try await send(
                entry, id, client, ownerNames: SpeakerLabeling.ownerNames(context: context), over: remote.version)
            return "The server now has this device’s version."
        }
    }

    func refresh(_ start: Int = 0, query: String = "") async {
        await perform { client in
            page = try await client.meetings(offset: start, query: query)
            offset = start
            let updated = pullsAutomatically ? try await pull(client, everything: true) : 0
            return switch updated {
            case 0: "Server history refreshed."
            case 1: "Server history refreshed. Updated 1 meeting on this device."
            default: "Server history refreshed. Updated \(updated) meetings on this device."
            }
        }
    }

    func refreshVoices() async {
        await perform { client in
            try await loadPeople(client)
            return sharesPeople == true ? "People refreshed." : "Team voices refreshed."
        }
    }

    func refreshPeople(quietly: Bool = false) async {
        await perform(quietly: quietly) { client in
            try await loadPeople(client)
            return "People refreshed."
        }
    }

    private func speakers() throws -> [EnrolledSpeaker] {
        try context.fetch(FetchDescriptor<EnrolledSpeaker>(sortBy: [SortDescriptor(\.enrolledAt)]))
    }

    /// Names that already mean the signed-in person, even if this device has no
    /// recording of them.
    private var ownNames: [String] { [me?.name, account?.displayName].compactMap(\.self).filter { !$0.isEmpty } }

    /// Names and downloaded voices are always brought up to date together, so a
    /// withdrawn recording can't outlive its removal here.
    private func loadPeople(_ client: ServerConnection) async throws {
        try requireIdle()
        let server = try await client.currentConfiguration()
        let supported = server.people == true
        var own: SharedPerson?
        var team: [SharedPerson] = []
        var visitors: [SharedGuest] = []
        if supported {
            try requireIdle()
            own = try await client.me()
            try requireIdle()
            team = try await client.people()
            try requireIdle()
            visitors = try await client.guests()
        }
        try requireIdle()
        // Recordings first, so that one converted in between shows up in the second list.
        var shared = try await client.recordedVoices()
        if server.voiceprints == true {
            try requireIdle()
            shared = TeamVoice.merged(recordings: shared, voiceprints: try await client.voiceprints())
            (shared, visitors) = try await converting(shared, guests: visitors, client)
        }
        try await updateDownloads(from: shared)
        // Renaming changes labels that processing may be using.
        try requireIdle()
        sharesPeople = supported
        sharesVoiceprints = server.voiceprints == true
        me = own
        people = team
        guests = visitors
        voices = shared
        try keepingSelection {
            if supported { try applyPeople() }
            // Your own shared voice stays only where it stands in for you.
            let owned = try speakers().filter(\.isMe).compactMap { TeamSample.id(for: $0.audioPath) }
            try removeWithdrawn(keeping: Set(shared.filter { !$0.mine || owned.contains($0.id) }.map(\.id)))
        }
    }

    // MARK: Voiceprints

    private func voiceModel() async throws -> VoiceprintNaming {
        guard let models = BundledModels.voiceprint else { throw SyncError.voiceModel }
        return try await VoiceprintNaming(models: models)
    }

    private func voiceprint(of pcm: Data) async throws -> Voiceprint {
        guard let print = try await voiceModel().voiceprint(ofSample: pcm) else { throw SyncError.voice }
        return print
    }

    /// Earlier versions shared recordings. Replaces yours, and those shared for people
    /// without an account, with voiceprints. Teammates' own apps replace theirs. The
    /// people involved already agreed to share more than this, so nobody is asked again.
    ///
    /// One that fails stays as it is for the next refresh, and never stops this one.
    private func converting(
        _ voices: [TeamVoice], guests: [SharedGuest], _ client: ServerConnection
    ) async throws -> ([TeamVoice], [SharedGuest]) {
        var voices = voices
        var guests = guests
        var model: VoiceprintNaming?
        for (index, voice) in voices.enumerated() where voice.voiceprint == nil && !unconvertible.contains(voice.id) {
            let guest = guests.firstIndex { $0.voiceId == voice.id }
            guard voice.mine || guest != nil else { continue }
            try requireIdle()
            do {
                if model == nil { model = try await voiceModel() }
                // Loading the model takes a moment, and recording may have started.
                try requireIdle()
                let pcm = try await client.downloadVoice(voice.id)
                guard let print = try await model?.voiceprint(ofSample: pcm) else { throw SyncError.voice }
                try requireIdle()
                if voice.mine {
                    voices[index] = try await client.convertMyVoice(voice.id, to: print)
                } else if let guest {
                    guests[guest] = try await client.convertVoice(voice.id, of: guests[guest], to: print)
                    voices[index] = TeamVoice(id: voice.id, name: voice.name, mine: false, voiceprint: print)
                }
            } catch SyncError.busy {
                throw SyncError.busy
            } catch SyncError.voice, SyncError.rejected {
                unconvertible.insert(voice.id)
            } catch {
                continue
            }
        }
        return (voices, guests)
    }

    /// Follows changes to the voices this device uses, and replaces recordings that an
    /// earlier version downloaded. The cleanup that follows deletes those.
    private func updateDownloads(from voices: [TeamVoice]) async throws {
        // Labeling a meeting may be reading these files.
        try requireIdle()
        let voices = Dictionary(voices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var model: VoiceprintNaming?
        for speaker in try speakers() where speaker.hasSample {
            let old = speaker.audioPath
            guard let id = TeamSample.id(for: old), let voice = voices[id] else { continue }
            let file = try AudioStorage.url(forRelativePath: old)
            var latest = voice.voiceprint
            if latest == nil, TeamSample.isRecording(old) {
                try requireIdle()
                if model == nil { model = try? await voiceModel() }
                latest = try? await model?.voiceprint(of: file)
                try requireIdle()
            }
            // Making one takes a moment, and Participants can remove the voice meanwhile.
            guard let latest, latest != TeamSample.voiceprint(at: file), speaker.modelContext != nil, speaker.hasSample,
                speaker.audioPath == old
            else { continue }
            let new = TeamSample.path(id)
            do {
                try TeamSample.save(latest, to: AudioStorage.url(forRelativePath: new))
                speaker.audioPath = new
                try context.save()
            } catch {
                // Try again at the next refresh. Withdrawn voices must still be removed in this
                // one, and that would delete the recording if its voiceprint stayed here.
                speaker.audioPath = old
                if new != old { try? AudioStorage.removeFile(atRelativePath: new) }
            }
        }
    }

    /// Recording can start during any request. Don't begin another one.
    private func requireIdle() throws {
        guard idle else { throw SyncError.busy }
    }

    /// The iPhone recorder selects voices by name, so follow them through a rename
    /// and drop any that can no longer be recognized.
    private func keepingSelection(_ update: () throws -> Void) throws {
        #if os(iOS)
            let chosen = Set(try speakers().filter { capture.voiceSelection.contains($0.name) }.map(\.persistentModelID))
            try update()
            capture.voiceSelection = Set(
                try speakers().filter { $0.hasSample && chosen.contains($0.persistentModelID) }.map(\.name))
        #else
            try update()
        #endif
    }

    private func applyPeople() throws {
        SharedPeople.apply(people: people, guests: guests, to: try speakers(), ownNames: ownNames)
        do { try context.save() } catch { throw SyncError.storage }
    }

    /// Every change uses the version on screen. If somebody else got there first,
    /// show theirs and let the person decide again.
    private func change(_ done: String, _ action: (ServerConnection) async throws -> Void) async {
        await perform { client in
            do {
                try await action(client)
            } catch let error as SyncError where error == .conflict || error == .notFound {
                try await loadPeople(client)
                throw SyncError.personChanged
            }
            try await loadPeople(client)
            return done
        }
    }

    // MARK: You

    /// Shares or renames this account's identity. This device's own voice, if it
    /// has one, follows the shared name from then on.
    func shareMe(name: String) async {
        guard let name = SharedPeople.validName(name) else { return }
        await change("Your team now sees you as \(name).") { client in
            let person = try await client.shareMe(name: name, version: me?.version ?? 0)
            guard idle else { throw SyncError.busy }
            try adopt(person)
        }
    }

    /// The person confirmed that this device's "me" is the signed-in account.
    func useSharedIdentity() {
        guard idle, !busy, let me, !me.name.isEmpty else { return }
        do {
            try keepingSelection {
                try adopt(me)
                try applyPeople()
            }
            confirm("This device now uses \(me.name).")
        } catch { report(error) }
    }

    /// Without a voice here, a row with no recording still says which name is
    /// yours. A recording can go to the same row later.
    private func adopt(_ person: SharedPerson) throws {
        let speakers = try self.speakers()
        let owner: EnrolledSpeaker
        if let existing = speakers.first(where: \.isMe) {
            owner = existing
        } else {
            let name = SharedPeople.label(person.name, for: nil, isMe: true, among: speakers.filter { $0.formerOwnerID != person.id })
            owner = EnrolledSpeaker(name: name, audioPath: TeamSample.path(person.id), duration: 0)
            owner.isMe = true
            context.insert(owner)
        }
        for finished in SharedPeople.adopt(person.id, for: owner, among: speakers) { context.delete(finished) }
        do { try context.save() } catch { throw SyncError.storage }
    }

    func withdrawMe() async {
        await change("You’re no longer shared. Teammates can’t get your voiceprint.") { client in
            try await client.withdrawMe()
            voices.removeAll(where: \.mine)
        }
    }

    // MARK: People without an account

    func addGuest(_ name: String, linking speaker: EnrolledSpeaker? = nil, pcm: Data? = nil) async {
        guard let name = SharedPeople.validName(name) else { return }
        await change("Your team can now see \(name).") { client in
            // Before anything is sent, so that a failure doesn't leave half of it shared.
            let print: Voiceprint? = if let pcm { try await voiceprint(of: pcm) } else { nil }
            try requireIdle()
            let guest = try await client.putGuest(UUID(), name: name, version: 0)
            guard idle else { throw SyncError.busy }
            if let speaker, !speaker.isMe, speaker.modelContext != nil {
                speaker.unlinkFromServer()
                speaker.serverGuestID = guest.id
            }
            if let print { _ = try await client.shareVoice(of: guest, print) }
        }
    }

    func rename(_ guest: SharedGuest, to name: String) async {
        guard let name = SharedPeople.validName(name) else { return }
        await change("Renamed to \(name) for your team.") { client in
            _ = try await client.putGuest(guest.id, name: name, version: guest.version)
        }
    }

    func shareVoice(of guest: SharedGuest, pcm: Data) async {
        await change("Your team can now recognize \(guest.name).") { client in
            let print = try await voiceprint(of: pcm)
            try requireIdle()
            _ = try await client.shareVoice(of: guest, print)
        }
    }

    func removeVoice(of guest: SharedGuest) async {
        await change("Removed \(guest.name)’s voice from the server.") { client in try await client.removeVoice(of: guest) }
    }

    func remove(_ guest: SharedGuest) async {
        await change("Removed \(guest.name) from the server.") { client in try await client.removeGuest(guest) }
    }

    /// Only the signed-in person can say that a guest is them. The voice somebody
    /// else shared for them is deleted.
    func claim(_ guest: SharedGuest) async {
        await change("\(guest.name) is now you.") { client in try await client.claim(guest) }
    }

    // MARK: Matching this device's voices

    func link(_ speaker: EnrolledSpeaker, person: SharedPerson) {
        guard !person.mine else { return }
        link(speaker) { $0.serverPersonID = person.id }
    }

    func link(_ speaker: EnrolledSpeaker, guest: SharedGuest) {
        link(speaker) { $0.serverGuestID = guest.id }
    }

    private func link(_ speaker: EnrolledSpeaker, _ set: (EnrolledSpeaker) -> Void) {
        guard idle, !busy, !speaker.isMe else { return }
        speaker.unlinkFromServer()
        set(speaker)
        do {
            try keepingSelection { try applyPeople() }
            confirm("Matched with \(speaker.name).")
        } catch { report(error) }
    }

    /// The name and recording on this device stay as they are.
    func unlink(_ speaker: EnrolledSpeaker) {
        guard idle, !busy else { return }
        speaker.unlinkFromServer()
        do {
            try context.save()
            confirm("\(speaker.name) no longer follows the server.")
        } catch { report(SyncError.storage) }
    }

    /// Shared names that no voice on this device has yet, for naming a speaker.
    func otherNames(among speakers: [EnrolledSpeaker]) -> [String] {
        guard !people.isEmpty || !guests.isEmpty else { return [] }
        let linked = Set(speakers.compactMap { $0.serverPersonID ?? $0.serverGuestID })
        let shared = SharedPeople.names(people: people.filter { !$0.mine }, guests: guests)
        return shared.filter { !linked.contains($0.key) }.values.sorted().map {
            SharedPeople.label($0, for: nil, isMe: false, among: speakers, ownNames: ownNames)
        }
    }

    func download(_ id: UUID, asCopy: Bool) async {
        await perform { client in
            let result = try await client.meeting(id)
            guard idle else { throw SyncError.busy }
            let imported = try result.meeting.importIfAbsent(in: context, asCopy: asCopy)
            if !asCopy {
                try ledger.accepted(imported, version: result.version, content: result.meeting)
                persist()
            }
            return asCopy ? "Added a separate server copy to your library." : "Added to your library."
        }
    }

    /// Sharing a voice also shares the name, because a voice without one can't be
    /// attributed. `name` is ignored once this account has a shared name. Only the
    /// voiceprint is sent.
    ///
    /// Uses the identity on screen when the person agreed. Refreshing it first
    /// would let this upload undo a withdrawal they haven't seen.
    func share(name: String, pcm: Data) async {
        let agreed = me
        await perform { client in
            do {
                guard sharesVoiceprints == true else { throw SyncError.conflict }
                let print = try await voiceprint(of: pcm)
                try requireIdle()
                let own: SharedPerson
                if let agreed, !agreed.name.isEmpty {
                    own = agreed
                } else {
                    guard let name = SharedPeople.validName(name) else { throw SyncError.rejected }
                    own = try await client.shareMe(name: name, version: agreed?.version ?? 0)
                    try requireIdle()
                    try adopt(own)
                }
                // Before the upload, because recording or labeling may start during it, and
                // neither should see who you are change partway through.
                try keep(pcm, for: own)
                _ = try await client.share(print, personVersion: own.version)
            } catch SyncError.conflict {
                try await loadPeople(client)
                throw SyncError.personChanged
            }
            try await loadPeople(client)
            return "Your team can now recognize your voice."
        }
    }

    /// Your recording stays on the device that made it, so that a later voice model can
    /// make a new voiceprint from it. One that is already here stays instead.
    private func keep(_ pcm: Data, for person: SharedPerson) throws {
        if try !speakers().contains(where: \.isMe) { try adopt(person) }
        guard let owner = try speakers().first(where: \.isMe), !owner.hasSample || owner.isTeamSample else { return }
        let previous = (owner.audioPath, owner.duration, owner.isDedicatedRecording)
        let (path, file) = try AudioStorage.makeSpeakerSampleFile()
        do {
            try TeamSample.save(pcm, to: file)
            owner.audioPath = path
            owner.duration = Double(pcm.count) / 32_000
            owner.isDedicatedRecording = true
            try context.save()
        } catch {
            (owner.audioPath, owner.duration, owner.isDedicatedRecording) = previous
            try? AudioStorage.removeFile(atRelativePath: path)
            throw SyncError.storage
        }
    }

    func withdraw() async {
        await perform { client in
            try await client.withdraw()
            voices.removeAll(where: \.mine)
            try await loadPeople(client)
            return "Withdrawn. Teammates can no longer get your voiceprint."
        }
    }

    /// Whether this device already uses a voice from the team.
    static func uses(_ voice: TeamVoice, _ speaker: EnrolledSpeaker) -> Bool {
        speaker.hasSample && TeamSample.id(for: speaker.audioPath) == voice.id
    }

    /// Your own shared voice can stand in for you on a device that has no
    /// recording of you yet.
    func canUse(_ voice: TeamVoice, among speakers: [EnrolledSpeaker]) -> Bool {
        !voice.mine || (sharesPeople == true && !speakers.contains { $0.isMe && $0.hasSample })
    }

    func use(_ voice: TeamVoice) async {
        await perform { client in
            let print: Voiceprint
            if let shared = voice.voiceprint {
                print = shared
            } else {
                // Its owner's app hasn't replaced this recording yet. Keep only a voiceprint of it.
                print = try await voiceprint(of: client.downloadVoice(voice.id))
            }
            try requireIdle()
            guard print.model == VoiceprintNaming.model else {
                return "\(voice.name)’s voiceprint comes from a different version of Cheerio. Update Cheerio on both devices."
            }
            let path = TeamSample.path(voice.id)
            let enrolled = try speakers()
            guard canUse(voice, among: enrolled) else { return "This device already has a recording of you." }
            let person = people.first { $0.voiceId == voice.id }?.id
            let guest = guests.first { $0.voiceId == voice.id }?.id
            let existing = enrolled.first {
                TeamSample.id(for: $0.audioPath) == voice.id || (voice.mine && $0.isMe) || (person != nil && $0.serverPersonID == person)
                    || (guest != nil && $0.serverGuestID == guest)
            }
            // Someone whose earlier recording was replaced keeps their history here.
            guard existing?.hasSample != true else { return "This person is already in Participants." }
            let file = try AudioStorage.url(forRelativePath: path)
            // A voiceprint has no length. This only says that there is a voice here.
            let duration = EnrolledSpeaker.recommendedDuration
            let previous = existing.map { ($0.audioPath, $0.duration) }
            var added: EnrolledSpeaker?
            do {
                try TeamSample.save(print, to: file)
                if let existing {
                    existing.audioPath = path
                    existing.duration = duration
                } else {
                    let shared = (person ?? guest).flatMap { SharedPeople.names(people: people, guests: guests)[$0] } ?? voice.name
                    let name = SharedPeople.label(shared, for: nil, isMe: voice.mine, among: enrolled, ownNames: ownNames)
                    let speaker = EnrolledSpeaker(name: name, audioPath: path, duration: duration)
                    speaker.isMe = voice.mine
                    speaker.serverPersonID = person
                    speaker.serverGuestID = guest
                    context.insert(speaker)
                    added = speaker
                }
                try context.save()
            } catch {
                if let added { context.delete(added) }
                if let existing, let previous { (existing.audioPath, existing.duration) = previous }
                try? AudioStorage.removeFile(atRelativePath: path)
                throw SyncError.storage
            }
            return voice.mine ? "This device can now recognize you." : "Added to Participants. Choose the voice under “Who was here”."
        }
    }

    private func removeWithdrawn(keeping ids: Set<UUID>) throws {
        // Files can outlive their row after a crash or a failed removal in
        // Participants. Scan the dedicated directory even if there are no rows, and
        // keep only the files that somebody here still uses.
        let speakers = try self.speakers()
        try TeamSample.removeWithdrawnFiles(keeping: TeamSample.inUse(ids, by: speakers))
        for speaker in SharedPeople.releaseSamples(keeping: ids, from: speakers) { context.delete(speaker) }
        try context.save()
    }
}
