import SwiftUI

/// Shown on a meeting that changed here and on the server in the same place.
/// Nothing is replaced until the person picks a version.
struct MeetingConflictView: View {
    let id: UUID
    let sync: MeetingSyncController
    @State private var takingServer = false
    @State private var keepingLocal = false
    @State private var message = ""

    private var blocked: Bool { sync.busy || !sync.idle || sync.needsSignIn || sync.account == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("This meeting changed here and on the server", systemImage: "arrow.triangle.branch").font(.headline)
            Text("Choose which version to keep. Save a copy first if you want to compare them.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Save server copy to compare") { run { await sync.download(id, asCopy: true) } }
            Button("Use server version…") { takingServer = true }
            Button("Keep this version…") { keepingLocal = true }
            if !message.isEmpty { Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true) }
        }
        .disabled(blocked)
        .confirmationDialog("Use the server’s version?", isPresented: $takingServer, titleVisibility: .visible) {
            Button("Replace this device’s version", role: .destructive) { run { await sync.keepServerVersion(id) } }
        } message: {
            Text("Replaces the title, notes, names, transcript and follow-ups on this device. Audio stays.")
        }
        .confirmationDialog("Keep this device’s version?", isPresented: $keepingLocal, titleVisibility: .visible) {
            Button("Replace the server’s version", role: .destructive) { run { await sync.keepLocalVersion(id) } }
        } message: {
            Text("Uploads this meeting’s title, notes, names, transcript and follow-ups over the server’s copy.")
        }
    }

    private func run(_ action: @escaping () async -> Void) {
        Task {
            await action()
            message = sync.status
        }
    }
}

/// Shown on a meeting that another device deleted while this one had edits the
/// server never got, or no record of sharing it.
struct MeetingDeletedElsewhereView: View {
    let id: UUID
    let sync: MeetingSyncController
    /// Asks the person to confirm, then deletes the meeting here.
    let delete: () -> Void
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("This meeting was deleted on another device", systemImage: "trash").font(.headline)
            Text("It’s still here because this copy may have changes the others never got.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Keep it on all devices") {
                Task {
                    await sync.uploadSelected([id])
                    message = sync.status
                }
            }
            .disabled(sync.busy || !sync.idle || sync.needsSignIn || sync.account == nil)
            Button("Delete it here too…", role: .destructive, action: delete)
            if !message.isEmpty { Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true) }
        }
    }
}
