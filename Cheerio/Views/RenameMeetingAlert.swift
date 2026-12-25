import CheerioKit
import SwiftData
import SwiftUI

/// The "Rename meeting" alert — a text field plus Save/Cancel, tied to whichever
/// meeting triggered it. `MeetingListView`'s row context menu and
/// `MeetingDetailView`'s pencil button both drive this one flow rather than each
/// keeping its own copy of the alert and the write it commits.
private struct RenameMeetingAlert: ViewModifier {
    @Binding var renamingMeeting: Meeting?
    @Binding var renameText: String
    let context: ModelContext

    @FocusState private var nameFocused: Bool

    func body(content: Content) -> some View {
        // A system alert gives the field about 200 points. A native sheet
        // leaves room to see the end of a calendar title while editing it.
        content.sheet(isPresented: $renamingMeeting.presented()) {
            VStack(alignment: .leading, spacing: Theme.Space.x4) {
                Text("Rename meeting").chText(.documentHeading)
                TextField("Meeting name", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .accessibilityLabel("Meeting name")
                HStack(spacing: Theme.Space.x2) {
                    Spacer()
                    Button("Cancel") { renamingMeeting = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Save") { applyRename() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(Theme.Space.x6)
            .frame(width: 440)
            .defaultFocus($nameFocused, true)
        }
        .holdsServerChanges(to: renamingMeeting?.uuid)
    }

    private func applyRename() {
        defer { renamingMeeting = nil }
        guard let renamingMeeting else { return }
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        renamingMeeting.rename(to: trimmed)
        try? context.save()
    }
}

extension View {
    /// Attaches the shared rename alert. Callers open it by setting `renamingMeeting`
    /// (after seeding `text` with the current title) — see `MeetingListView`'s
    /// context-menu button and `MeetingDetailView`'s pencil button.
    func renameMeetingAlert(
        renamingMeeting: Binding<Meeting?>,
        text: Binding<String>,
        context: ModelContext
    ) -> some View {
        modifier(RenameMeetingAlert(renamingMeeting: renamingMeeting, renameText: text, context: context))
    }
}
