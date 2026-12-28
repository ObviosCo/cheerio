import SwiftUI

/// Keeps server changes away from a meeting while something on screen holds a copy
/// of its fields or one of its lines. Saving that copy later would silently undo them.
private struct MeetingEditorHold: ViewModifier {
    let id: UUID?
    @Environment(MeetingSyncController.self) private var sync: MeetingSyncController?

    func body(content: Content) -> some View {
        content
            .onChange(of: id, initial: true) { old, new in
                if let old, old != new { sync?.release(old) }
                if let new { sync?.hold(new) }
            }
            .onDisappear {
                if let id { sync?.release(id) }
            }
    }
}

/// Tells sync which meeting is on screen. Its edits go to the server once it closes, or
/// while it stays open. If it was deleted on another device, it closes before it goes.
private struct ShownMeeting: ViewModifier {
    let id: UUID?
    let close: () -> Void
    @Environment(MeetingSyncController.self) private var sync: MeetingSyncController?

    private var isClosing: Bool { id.map { sync?.closing.contains($0) == true } ?? false }

    func body(content: Content) -> some View {
        content
            .onChange(of: id, initial: true) { old, new in
                if let old, old != new { sync?.closed(old) }
                if let new { sync?.opened(new) }
            }
            .onChange(of: isClosing) { _, closing in
                if closing { close() }
            }
            .onDisappear {
                if let id { sync?.closed(id) }
            }
    }
}

extension View {
    /// `close` must take the meeting off the screen.
    func showsMeeting(_ id: UUID?, close: @escaping () -> Void) -> some View { modifier(ShownMeeting(id: id, close: close)) }

    /// Pass the meeting's ID for as long as the editor is open, and nil otherwise.
    func holdsServerChanges(to id: UUID?) -> some View { modifier(MeetingEditorHold(id: id)) }
}
