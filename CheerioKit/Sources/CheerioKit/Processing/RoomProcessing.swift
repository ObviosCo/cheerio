import Foundation
import Speech
import SwiftData

/// An unfinished plan keeps the audio out of retention. Commit each stage before
/// advancing. Model installation is an explicit setup action, never a capture dependency.
@MainActor
public enum RoomProcessing {
    public static func installedLocale(_ requested: Locale = .current) async -> Locale? {
        guard let match = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else { return nil }
        let installed = await SpeechTranscriber.installedLocales
        return installed.first { $0.identifier(.bcp47) == match.identifier(.bcp47) }
    }

    public static func run(
        _ meeting: Meeting, in context: ModelContext,
        permitted: () -> Bool, status: (String) -> Void,
        label: () async throws -> Void
    ) async throws -> Bool {
        guard var room = meeting.room, let directory = meeting.audioDirectory, meeting.endedAt != nil else { return false }
        while permitted() && !Task.isCancelled {
            switch room.stage {
            case .speech:
                let file = try AudioStorage.url(forRelativePath: directory).appending(path: RoomRecording.filename)
                room.issue = nil
                status("Transcribing on iPhone…")
                let requested = room.language.map { Locale(identifier: $0) } ?? .current
                if let locale = await installedLocale(requested) {
                    let lines: [TranscriptionUpdate]?
                    do {
                        lines = try await AudioFileTranscription.transcribe(
                            audioFile: file, channel: .me,
                            locale: locale, installIfNeeded: false)
                    } catch {
                        lines = nil
                        room.issue = "Transcription was interrupted. Retry with the saved audio."
                    }
                    guard permitted(), !Task.isCancelled else { return false }
                    if let lines {
                        do {
                            try TranscriptRepair.replace(channel: .me, in: meeting, with: lines, context: context)
                            if meeting.segments.isEmpty { room.issue = "No speech detected." }
                        } catch TranscriptRepair.Refusal.nothingTranscribed {
                            room.issue = "No new speech detected. The previous transcript is still available."
                        }
                    }
                } else {
                    room.issue = "Install speech in Settings to transcribe this recording."
                }
                room.stage = room.issue != nil || meeting.segments.isEmpty ? .complete : .speakers
            case .speakers:
                status("Identifying speakers…")
                do { try await label() } catch {
                    guard permitted(), !Task.isCancelled else { return false }
                    room.issue = "Speaker matching unavailable. You can label the transcript by hand."
                }
                room.stage = .notes
            case .notes:
                status("Preparing notes…")
                do {
                    var notes = try await SummarizationEngine().generateEnhancedNotes(
                        transcript: meeting.transcriptText, roughNotes: meeting.roughNotes, ownerNames: [])
                    guard permitted(), !Task.isCancelled else { return false }
                    // First-person pronouns in a room do not identify the device owner.
                    notes.actionItems = notes.actionItems.map {
                        ActionItem(text: $0.text, owner: $0.owner, isOwner: false, disposition: .followUp)
                    }
                    meeting.actionItems = notes.actionItems
                    meeting.enhancedNotes = notes.markdown
                } catch {
                    guard permitted(), !Task.isCancelled else { return false }
                    room.issue = "Enhanced notes unavailable. Your transcript and original notes are saved."
                }
                room.stage = .title
            case .title:
                if meeting.shouldAutoTitle {
                    status("Naming meeting…")
                    let title = try? await TitleGenerator().generateTitle(transcript: meeting.transcriptText, recentTitles: [])
                    guard permitted(), !Task.isCancelled else { return false }
                    if meeting.shouldAutoTitle, let title { meeting.applyGeneratedTitle(title) }
                }
                room.stage = .complete
            case .complete:
                let automatic = room.firstPass && !room.recovered && !meeting.segments.isEmpty
                room.firstPass = false
                meeting.room = room
                meeting.pendingProcessingPlan = nil
                try context.save()
                return automatic
            }
            meeting.room = room
            try context.save()
        }
        return false
    }
}
