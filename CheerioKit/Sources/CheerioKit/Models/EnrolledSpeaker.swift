import Foundation
import SwiftData

/// A known voice, so diarization can return a name instead of "Speaker 2".
///
/// A recording made on this device has to be kept: ``VoiceprintNaming`` makes a
/// voiceprint from it, and a different voice model would need to make a new one. Voices
/// from the team arrive as voiceprints, without a recording.
@Model
public final class EnrolledSpeaker {
    public var name: String
    /// Path to the reference recording or voiceprint, relative to Application Support.
    public var audioPath: String
    public var enrolledAt: Date
    /// Length of the reference recording, for showing whether it's long enough. Zero
    /// means there is no voice here to recognize.
    public var duration: TimeInterval
    /// Marks your own voice. You're in every meeting you record, so this one is
    /// selected by default and kept first if the speaker cap has to drop someone.
    public var isMe: Bool = false
    /// Names this person had before a server renamed them. Transcripts and rosters
    /// store names, so a rename must not orphan the lines and meetings that
    /// already use the old one. Optional so that older stores migrate.
    public var formerNames: [String]?
    /// The account this voice belongs to on the connected server.
    public var serverPersonID: UUID?
    /// The person without an account that this voice belongs to on the server.
    public var serverGuestID: UUID?
    /// The account this voice stood for before another voice was marked as you. If
    /// you confirm that the new one is the same account, it takes over the names.
    public var formerOwnerID: UUID?
    /// True only for a take from the voice recorder. A sample cut from a meeting,
    /// or one saved before this was tracked, may contain somebody else.
    public var isDedicatedRecording: Bool?

    public init(name: String, audioPath: String, duration: TimeInterval, enrolledAt: Date = .now) {
        self.name = name
        self.audioPath = audioPath
        self.duration = duration
        self.enrolledAt = enrolledAt
    }

    /// Every name that means this person on this device.
    public var allNames: [String] { [name] + (formerNames ?? []) }

    /// Below this, diarization struggles to distinguish similar voices.
    ///
    /// Raised from 20s on 2026-08-03: a 23.6s sample still let Sortformer split that
    /// person across two speaker slots mid-meeting, while the 26.5s and 27.8s samples
    /// held. 20s was measurably too optimistic.
    public static let recommendedDuration: TimeInterval = 30

    public var hasEnoughAudio: Bool {
        isTeamSample || duration >= Self.recommendedDuration
    }

    /// The acknowledgment shown once a sample is saved. Lives here rather than
    /// in the recorder view so the walkthrough and Settings → Participants —
    /// which share one recorder component — can't drift into two different
    /// confirmations by editing the copy in only one place.
    public static func confirmationMessage(forName name: String) -> String {
        "Thanks, \(name.trimmingCharacters(in: .whitespaces)). You're all set."
    }
}
