import CheerioKit
import SwiftData
import SwiftUI

/// Chooses which enrolled voices were in one meeting.
///
/// Sortformer resolves at most four speakers and every primed voice takes one, so
/// priming someone who wasn't there costs a slot a real participant needed. Picking
/// per meeting means you can keep as many saved voices as you like and still only
/// spend the four on people who were actually in the room.
struct ParticipantRosterMenu: View {
    let meeting: Meeting

    @Environment(\.modelContext) private var context
    @Query(sort: \EnrolledSpeaker.enrolledAt) private var everyone: [EnrolledSpeaker]

    private var enrolled: [EnrolledSpeaker] { everyone.filter(\.hasSample) }

    private var limit: Int { SpeakerAttributionService.maximumSpeakers }

    /// What's selected. Nil on the meeting means nobody has chosen, which behaves as
    /// everyone — so that's what the checkmarks show too.
    private var selectedNames: [String] {
        meeting.participantNames ?? enrolled.map(\.name)
    }

    /// Only names that still have an enrollment behind them. A roster deliberately
    /// keeps the names of removed speakers so old meetings stay readable, but counting
    /// those against the cap claimed "over the 4-voice cap" when four or fewer usable
    /// voices remained.
    private var usableSelectedNames: [String] {
        enrolled.filter(isSelected).map(\.name)
    }

    /// A roster saved before the server renamed someone still holds the old name.
    private func isSelected(_ speaker: EnrolledSpeaker) -> Bool {
        !Set(selectedNames).isDisjoint(with: speaker.allNames)
    }

    private var isOverCap: Bool { usableSelectedNames.count > limit }

    var body: some View {
        if enrolled.isEmpty {
            Label("No voices enrolled", systemImage: "person.2.slash")
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
                .help("Enroll voices in Settings → Participants to have speakers named.")
        } else {
            Menu {
                ForEach(enrolled, id: \EnrolledSpeaker.persistentModelID) { speaker in
                    Toggle(isOn: binding(for: speaker)) {
                        Text(speaker.isMe ? "\(speaker.name) (me)" : speaker.name)
                    }
                }
                Divider()
                Button("Everyone enrolled") { setRoster(enrolled.map(\.name)) }
                // An all-remote call needs no priming at all: the mic/system split
                // already separates you from them.
                Button("Nobody — all remote") { setRoster([]) }
            } label: {
                Label(summary, systemImage: summaryIcon)
            }
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(summary)
            .help(helpText)
        }
    }

    /// `person` for exactly one primed voice, `person.2` otherwise — including
    /// zero, where there's no single participant to be specific about.
    private var summaryIcon: String {
        if isOverCap { return "exclamationmark.triangle" }
        return usableSelectedNames.count == 1 ? "person" : "person.2"
    }

    private var summary: String {
        let names = usableSelectedNames
        if names.isEmpty { return "No voices primed" }
        if isOverCap { return "\(names.count) selected — over the \(limit)-voice cap" }
        return names.joined(separator: ", ")
    }

    private var helpText: String {
        if isOverCap {
            let (chosen, dropped) = meeting.participants(from: enrolled, limit: limit)
            return """
                Only \(limit) voices can be primed. Using \(chosen.map(\.name).joined(separator: ", ")); \
                leaving out \(dropped.map(\.name).joined(separator: ", ")). Deselect someone to choose.
                """
        }
        return "Who was in this meeting. Only these voices get named; re-identify speakers after changing it."
    }

    private func binding(for speaker: EnrolledSpeaker) -> Binding<Bool> {
        Binding(
            get: { isSelected(speaker) },
            set: { isOn in
                var names = selectedNames
                if isOn {
                    guard !isSelected(speaker) else { return }
                    names.append(speaker.name)
                } else {
                    names.removeAll { speaker.allNames.contains($0) }
                }
                setRoster(names)
            }
        )
    }

    private func setRoster(_ names: [String]) {
        meeting.participantNames = names
        try? context.save()
    }
}
