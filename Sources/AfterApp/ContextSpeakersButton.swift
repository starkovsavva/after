import AfterCore
import AfterLocalization
import SwiftUI

/// Owned by the workspace, so a change of folder membership or series cannot
/// tear down the editor when its originating list row disappears.
struct ContextSpeakerPanel: Identifiable {
    let meeting: Meeting
    let review: Bool
    private let previousID: String?
    private let previousTab: String
    private let search: String
    private let target: AppStore.NavigationTarget?
    private let position: Double
    private let folderID: String?
    var id: String { meeting.id }

    @MainActor init(meeting: Meeting, app: AppStore) {
        self.meeting = meeting
        previousID = app.selection
        previousTab = app.tab
        search = app.transcriptSearch
        target = app.navigationTarget
        position = app.playbackTime
        folderID = app.folderSelection
        review = app.prepareSpeakerReview(for: meeting.id)
    }

    @MainActor func restore(in app: AppStore) {
        guard review, previousID != id, app.selection == id, app.librarySection == "contexts",
              app.folderSelection == folderID, !app.isTerminating else { return }
        let previous = previousID.flatMap { old in app.meetings.first { $0.id == old } }
        guard previousID == nil || previous != nil else { return }
        app.selection = previousID
        app.tab = previousTab
        app.selectionDidChange()
        app.transcriptSearch = search
        if target?.meetingID == previousID { app.navigationTarget = target }
        if previous != nil { app.seek(position) }
    }
}

struct ContextSpeakersButton: View {
    @EnvironmentObject private var app: AppStore
    let meeting: Meeting
    @Binding var panel: ContextSpeakerPanel?

    var body: some View {
        Button(action: present) {
            Label(L("Собеседники"), systemImage: "person.2")
        }
        .help(L("Выбрать серию и число участников. Если доступен транскрипт, можно проверить реплики и подписать голоса."))
        .accessibilityIdentifier("contexts.speakers." + meeting.id)
        .disabled(app.isTerminating)
    }

    private func present() {
        guard panel == nil, !app.isTerminating else { return }
        let id = meeting.id
        guard app.isFeatureEnabled(.tasks), app.noteMeetings.contains(where: { $0.id == id }),
              let current: Meeting = app.read(app.meetingDirectory(id).appendingPathComponent("meta.json")),
              current.id == id, current.libraryKind != "cards" else {
            app.notes.error = L("Встреча больше недоступна.")
            return
        }
        // A second window may have moved this meeting out of the visible history.
        do {
            guard try app.currentSpeakerPlan(for: id) == app.speakerPlan(for: id) else {
                app.notes.reload()
                app.notes.error = L("Встреча изменилась. Откройте её заново.")
                return
            }
        } catch {
            app.notes.error = L(error.localizedDescription)
            return
        }
        if let index = app.meetings.firstIndex(where: { $0.id == id }), app.meetings[index] != current {
            app.meetings[index] = current
        }
        panel = ContextSpeakerPanel(meeting: current, app: app)
    }
}
