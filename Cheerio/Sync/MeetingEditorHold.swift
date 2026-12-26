import SwiftUI

/// Keeps server changes away from a meeting while something on screen holds a copy
/// of its fields or one of its lines. Saving that copy later would silently undo them.
private struct MeetingEditorHold: ViewModifier {
    let id: UUID?
    @Environment(MeetingSyncController.self) private var sync: MeetingSyncController?

    func body(content: Content) -> some View {
        content
            .onChange(of: id, initial: true) { old, new in
                if let old { sync?.editing.remove(old) }
                if let new { sync?.editing.insert(new) }
            }
            .onDisappear {
                if let id { sync?.editing.remove(id) }
            }
    }
}

extension View {
    /// Pass the meeting's ID for as long as the editor is open, and nil otherwise.
    func holdsServerChanges(to id: UUID?) -> some View { modifier(MeetingEditorHold(id: id)) }
}
