import AVFoundation
import ActivityKit
import CheerioKit
import Foundation
import Observation
import Speech
import SwiftData
import Synchronization
import UIKit

private final class SpeechFeed: Sendable { let engine = Mutex<TranscriptionEngine?>(nil) }

/// ActivityKit's update/end calls are concurrent. Resolve a handle for each
/// operation on that executor and keep only the identifier on the main actor.
private enum ActivityDisplay {
    @concurrent static func update(id: String, state: RecordingActivity.ContentState, expires: Date?) async {
        guard let handle = Activity<RecordingActivity>.activities.first(where: { $0.id == id }) else { return }
        await handle.update(ActivityContent(state: state, staleDate: expires))
    }

    @concurrent static func end(id: String, state: RecordingActivity.ContentState? = nil) async {
        guard let handle = Activity<RecordingActivity>.activities.first(where: { $0.id == id }) else { return }
        await handle.end(state.map { ActivityContent(state: $0, staleDate: nil) }, dismissalPolicy: .immediate)
    }
}

@MainActor @Observable
final class CaptureSession {
    enum State { case idle, starting, recording, saving, paused, interrupted, recovering, enrolling }
    enum Page {
        case recorder, library
        case detail(Meeting)
        case settings, welcome, speech, denied
    }
    typealias Phase = RecordingActivity.ContentState.Phase

    static weak var current: CaptureSession?
    let context: ModelContext
    var state = State.idle
    var page = Page.recorder
    var onMeetingFinished: ((Meeting) -> Void)?
    var active: Meeting?
    var timeline = RoomRecording()
    var levels = Array(repeating: Float.zero, count: 72)
    var input = "iPhone microphone"
    var warning: String?
    var problem: String?
    var processing: Meeting?
    var progress = ""
    var isProcessingInBackground: Bool { processing != nil }
    var installed: Locale?
    var preparingSpeech = false
    var liveText = ""
    var liveRequested = false
    var voiceSelection = Set<String>()
    var lowSpace = false
    var running: Bool { state == .recording || state == .starting }
    var phase: Phase {
        switch state {
        case .recording: lowSpace ? .lowSpace : .recording
        case .starting: .starting
        case .paused: .paused
        case .recovering, .interrupted: timeline.points.last?.event == .stalled ? .stalled : .interrupted
        default: .stopped
        }
    }

    private var microphone: MicrophoneCapture?
    private var writer: RoomAudioWriter?
    private var watch: Task<Void, Never>?
    private var speechTask: Task<Void, Never>?
    @ObservationIgnored private let speech = SpeechFeed()
    private var lastWrite = Date.now
    private var lastSignal = Date.now
    private var generation = UUID()
    private var activityID: String?
    private var activityUpdate: Task<Void, Never>?
    private var revision = 0
    private var sessionToken = ""
    private var retryDate = Date.distantPast
    private var processTask: Task<Void, Never>?
    private var started = false

    init(context: ModelContext) {
        self.context = context
        Self.current = self
        if !UserDefaults.standard.bool(forKey: "phoneSetup") { page = .welcome }
    }

    func boot() {
        if !started {
            started = true
            for id in Activity<RecordingActivity>.activities.map(\.id) {
                Task { await ActivityDisplay.end(id: id) }
            }
            recover()
            do { try EnrollmentScratch.clean() } catch { problem = "Couldn’t finish removing a temporary voice sample." }
            do { try AudioOrphanSweep.sweep(context: context) } catch { problem = "Couldn’t finish cleaning up deleted recordings." }
        }
        foreground()
    }

    func foreground() {
        guard started else { return }
        if case .denied = page, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            page = active != nil || UserDefaults.standard.bool(forKey: "phoneSetup") ? .recorder : .speech
        }
        Task {
            installed = await RoomProcessing.installedLocale()
            if liveRequested && running { startSpeech() }
        }
        if state == .idle && processing == nil {
            do {
                try AudioRetentionService.purge(retention: .current, context: context)
            } catch { problem = "Couldn’t apply audio retention. Check storage." }
            runNext()
        }
    }

    func openRecorder() {
        if UserDefaults.standard.bool(forKey: "phoneSetup") || active != nil { page = .recorder } else { page = .welcome }
    }

    func requestPermission() async {
        guard await MicrophoneCapture.permission() == .granted else {
            page = .denied
            return
        }
        page = .speech
    }

    func installSpeech() async {
        guard !preparingSpeech, state == .idle else { return }
        preparingSpeech = true
        defer { preparingSpeech = false }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else {
            problem = "Speech isn’t available for this language. Recording still works."
            return
        }
        do {
            try await TranscriptionEngine.ensureModel(for: locale)
            installed = await RoomProcessing.installedLocale(locale)
        } catch { problem = "Speech couldn’t be installed. Check your connection and available storage." }
    }

    private func recover() {
        do {
            let open = FetchDescriptor<Meeting>(predicate: #Predicate { $0.endedAt == nil }, sortBy: [SortDescriptor(\.startedAt)])
            guard let draft = try context.fetch(open).first(where: { $0.roomJournal != nil }) else { return }
            active = draft
            timeline = draft.room ?? RoomRecording()
            state = .recovering
            sessionToken = UUID().uuidString
            page = .recorder
            // Even unreadable audio must never turn a recovered draft into an automatic upload.
            timeline.recovered = true
            if let file = audioURL, FileManager.default.fileExists(atPath: file.path) {
                timeline.frames = try RoomAudioWriter.recover(file)
            }
            timeline.record(.recovered)
            warning = "An unfinished recording was found. Check the notes, finish, or ask everyone before resuming."
            save()
        } catch {
            problem = "Couldn’t read the recovered recording. The existing files were left in place."
        }
    }

    private var audioURL: URL? {
        guard let directory = active?.audioDirectory else { return nil }
        return try? AudioStorage.url(forRelativePath: directory).appending(path: RoomRecording.filename)
    }

    func save() {
        active?.room = timeline
        do { try context.save() } catch { problem = "Couldn’t save your changes. Free up space and try again." }
    }

    func mark() {
        guard active != nil, !running || state == .recording else { return }
        timeline.record(.mark)
        save()
    }

    private func availableSpace() throws -> Int64 {
        let root = try AudioStorage.applicationSupport()
        return try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? Int64.max
    }

    func start() {
        guard UIApplication.shared.applicationState == .active,
            [.idle, .paused, .interrupted, .recovering].contains(state)
        else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            page = .denied
            return
        }
        processTask?.cancel()
        page = .recorder
        warning = nil
        liveText = ""
        lowSpace = false
        let route = AVAudioSession.sharedInstance()
        do {
            guard try availableSpace() > 12_000_000 else { throw CocoaError(.fileWriteOutOfSpace) }
            if active == nil {
                let directory = try AudioStorage.makeMeetingDirectory()
                let draft = Meeting(title: "")
                draft.uuid = UUID()
                draft.isTitleAutomatic = true
                draft.audioDirectory = directory.relativePath
                draft.participantNames = voiceSelection.sorted()
                timeline = RoomRecording()
                timeline.language = installed?.identifier ?? Locale.current.identifier
                draft.room = timeline
                context.insert(draft)
                active = draft
                sessionToken = UUID().uuidString
                liveRequested = false
            }
            guard let file = audioURL else { throw CocoaError(.fileNoSuchFile) }
            try context.save()
            state = .starting
            let leg = UUID()
            generation = leg
            try route.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
            try route.setActive(true)
            if let builtIn = route.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try route.setPreferredInput(builtIn)
            }
            guard route.isInputAvailable else { throw CocoaError(.fileReadUnknown) }
            input = route.currentRoute.inputs.first?.portName ?? "Microphone"
            let sink = RoomAudioWriter(url: file, create: timeline.frames == 0) { [weak self] frames in
                Task { @MainActor in self?.wrote(frames, leg: leg) }
            } failure: { [weak self] reason in
                Task { @MainActor in
                    guard let self, self.generation == leg else { return }
                    await self.interrupt(reason == .storage ? .storage : reason == .overflow ? .overflow : .stalled)
                }
            }
            writer = sink
            let stream = speech
            let mic = MicrophoneCapture(onCopyFailure: { sink.overflow() }) { buffer in
                if let live = stream.engine.withLock({ $0 }), let copy = buffer.detachedCopy() { live.submit(copy) }
                sink.submit(buffer)
            }
            microphone = mic
            try mic.start()
            timeline.record(.input, route: input, rate: mic.captureFormat?.sampleRate)
            save()
            lastWrite = .now
            lastSignal = .now
            beginActivity()
            Task { [weak self, levels = mic.levels] in
                for await level in levels {
                    guard let self, self.generation == leg else { return }
                    self.levels.removeFirst()
                    self.levels.append(min(1, sqrt(level.peak) * 1.6))
                    if level.peak > 0.001 { self.lastSignal = .now }
                }
            }
            watch = Task { [weak self] in
                var ticks = 0
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.generation == leg, self.running else { return }
                    ticks += 1
                    if Date.now.timeIntervalSince(self.lastWrite) > 3 {
                        await self.interrupt(.stalled)
                        return
                    }
                    if ticks.isMultiple(of: 4) {
                        self.save()
                        let free = (try? self.availableSpace()) ?? Int64.max
                        if free < 12_000_000 {
                            await self.interrupt(.storage)
                            return
                        }
                        let changed = (free < 32_000_000) != self.lowSpace
                        self.lowSpace = free < 32_000_000
                        self.warning =
                            self.lowSpace
                            ? "Storage low. Finish soon."
                            : Date.now.timeIntervalSince(self.lastSignal) > 12 ? "Very quiet input. Check your microphone." : nil
                        if changed || ticks.isMultiple(of: 60) { self.publish() }
                        if self.underPressure { self.stopSpeech() }
                    }
                }
            }
        } catch {
            state = .saving
            Task {
                await releaseInput()
                state = active == nil ? .idle : .interrupted
                warning = "The microphone couldn’t start. Check the input and available storage."
                if active == nil { problem = warning }
                publish()
            }
        }
    }

    private func wrote(_ frames: Int, leg: UUID) {
        guard leg == generation, running, frames > timeline.frames else { return }
        lastWrite = .now
        timeline.frames = frames
        if state == .starting {
            state = .recording
            save()
            publish()
            if liveRequested { startSpeech() }
        }
    }

    func startSpeech() {
        liveRequested = true
        guard speechTask == nil, state == .recording, !underPressure, let installed else { return }
        let engine = TranscriptionEngine(channel: .me, locale: installed)
        let leg = generation
        speechTask = Task {
            do {
                try await engine.start()
                if !Task.isCancelled && generation == leg && state == .recording {
                    speech.engine.withLock { $0 = engine }
                    var recent = ""
                    for await update in engine.results {
                        guard !Task.isCancelled, generation == leg else { break }
                        liveText = String((recent + update.text).suffix(1400))
                        if update.isFinal { recent = liveText + "\n" }
                    }
                }
            } catch { if generation == leg { liveText = "Live text unavailable. Audio is still recording." } }
            speech.engine.withLock { if $0 === engine { $0 = nil } }
            try? await engine.stop()
        }
    }

    func stopSpeech() {
        speech.engine.withLock { $0 = nil }
        speechTask?.cancel()
        speechTask = nil
    }

    private func releaseInput() async {
        generation = UUID()
        watch?.cancel()
        stopSpeech()
        microphone?.stop()
        microphone = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let closing = writer
        writer = nil
        do {
            if let count = try await closing?.finish() { timeline.frames = count }
        } catch {
            if let file = audioURL, let frames = try? RoomAudioWriter.recover(file) { timeline.frames = frames }
            warning = "Audio writing stopped. Check the saved duration and storage."
            timeline.record(.storage)
        }
    }

    func interrupt(_ event: RoomRecording.Event) async {
        guard running else { return }
        state = .saving
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save recording")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        warning =
            switch event {
            case .paused: nil
            case .storage: "Recording stopped writing. Free space before resuming."
            case .overflow, .stalled: "Audio input stopped. Check the microphone before resuming."
            case .disconnected: "Input changed. Check the microphone before resuming."
            default: "Recording interrupted. Tap Resume when the room is ready."
            }
        await releaseInput()
        timeline.record(event)
        state = event == .paused ? .paused : .interrupted
        save()
        publish()
        await activityUpdate?.value
    }

    func finish(discard: Bool = false) async {
        guard let draft = active, state != .saving else { return }
        state = .saving
        let task = UIApplication.shared.beginBackgroundTask(withName: "Finish meeting")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        await releaseInput()
        endActivity()
        await activityUpdate?.value
        do {
            if discard {
                let directory = draft.audioDirectory
                context.delete(draft)
                try context.save()
                if let directory {
                    do { try AudioStorage.removeDirectory(atRelativePath: directory) } catch {
                        problem = "Audio cleanup failed. Retry when storage is available."
                    }
                }
                page = .library
            } else {
                if draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draft.title = "Meeting " + draft.startedAt.formatted(date: .abbreviated, time: .shortened)
                    draft.isTitleAutomatic = true
                }
                draft.room = timeline
                draft.endedAt = .now
                draft.pendingProcessingPlan = ProcessingPlan()
                try context.save()
                page = .detail(draft)
            }
            active = nil
            state = .idle
            voiceSelection.removeAll()
            levels = Array(repeating: 0, count: 72)
            liveText = ""
            warning = nil
            runNext()
        } catch {
            context.rollback()
            state = .interrupted
            problem = "Couldn’t complete this change. Check storage and retry."
        }
    }

    private var underPressure: Bool {
        let process = ProcessInfo.processInfo
        return process.isLowPowerModeEnabled || [.serious, .critical].contains(process.thermalState)
    }

    func retry(_ meeting: Meeting) {
        guard state == .idle, processing == nil, var room = meeting.room, meeting.audioDirectory != nil else { return }
        room.stage = .speech
        room.firstPass = false
        room.language = installed?.identifier ?? room.language
        meeting.room = room
        meeting.pendingProcessingPlan = ProcessingPlan()
        save()
        retryDate = .distantPast
        runNext()
    }

    func runNext() {
        guard state == .idle, processing == nil, Date.now >= retryDate, !underPressure,
            UIApplication.shared.applicationState == .active,
            let next = try? Meeting.awaitingProcessing(in: context).first(where: { $0.room != nil && $0.audioDirectory != nil })
        else { return }
        processing = next
        processTask = Task {
            do {
                let automatic = try await RoomProcessing.run(
                    next, in: context,
                    permitted: {
                        self.state == .idle && !self.underPressure && UIApplication.shared.applicationState == .active
                    }, status: { self.progress = $0 },
                    label: {
                        try await SpeakerLabeling.label(meeting: next, context: self.context)
                    })
                if automatic { onMeetingFinished?(next) }
                try AudioRetentionService.purge(retention: .current, context: context)
            } catch {
                problem = "Processing is paused. Check storage and retry."
                retryDate = Date.now.addingTimeInterval(60)
            }
            processing = nil
            progress = ""
            runNext()
        }
    }

    private func snapshot() -> RecordingActivity.ContentState {
        .init(phase: phase, seconds: Int(timeline.seconds), anchor: Date.now.addingTimeInterval(-timeline.seconds), revision: revision)
    }

    private func beginActivity() {
        if activityID != nil {
            publish()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        revision += 1
        activityID = try? Activity<RecordingActivity>.request(
            attributes: RecordingActivity(token: sessionToken),
            content: ActivityContent(state: snapshot(), staleDate: Date.now.addingTimeInterval(90)), pushType: nil
        ).id
    }

    private func publish() {
        guard let activityID else { return }
        revision += 1
        let update = snapshot()
        let expiry = running ? Date.now.addingTimeInterval(120) : nil
        activityUpdate = Task { [previous = activityUpdate] in
            await previous?.value
            await ActivityDisplay.update(id: activityID, state: update, expires: expiry)
        }
    }

    private func endActivity() {
        guard let activityID else { return }
        self.activityID = nil
        let final = snapshot()
        activityUpdate = Task { [previous = activityUpdate] in
            await previous?.value
            await ActivityDisplay.end(id: activityID, state: final)
        }
    }

    func command(token: String, revision: Int, finish: Bool) async {
        guard token == sessionToken, self.revision == revision, active != nil, state != .saving else { return }
        if finish { await self.finish() } else if state == .recording { await interrupt(.paused) }
    }
}
