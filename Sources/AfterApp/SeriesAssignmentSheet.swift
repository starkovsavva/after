import AfterCore
import AfterLocalization
import Foundation
import SwiftUI

struct SeriesAssignmentSheet: View {
    @EnvironmentObject private var app: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var series: MeetingSeries
    @State private var query = ""
    @State private var selection: MeetingContext?
    @State private var selectedFolder: String?
    @State private var failure = ""
    @State private var finished = false
    @State private var editorID = UUID()
    let onSaved: (String) -> Void

    init(series: MeetingSeries, onSaved: @escaping (String) -> Void) {
        // Keep the series revision shown when the sheet opened, even after a refresh.
        _series = State(initialValue: series)
        self.onSaved = onSaved
    }

    private var seriesAvailable: Bool { app.notes.workspace.meetingSeries.contains(series) }

    private var candidates: [Meeting] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return app.noteMeetings.filter { meeting in
            let context = app.notes.context(for: meeting.id)
            guard context.seriesID == nil else { return false }
            return term.isEmpty || meeting.title.localizedStandardContains(term)
                || context.project.localizedStandardContains(term) || context.person.localizedStandardContains(term)
                || meeting.speakerNames.values.contains { $0.localizedStandardContains(term) }
        }
    }

    private func conflict(in meetings: [Meeting]) -> String? {
        guard seriesAvailable else { return L("Серия изменилась или удалена. Выберите серию заново.") }
        guard let selection else { return nil }
        guard selectedFolder == app.folderSelection,
              selectedFolder == nil || app.notes.folder(selectedFolder) != nil,
              app.notes.context(for: selection.meetingID) == selection,
              meetings.contains(where: { $0.id == selection.meetingID }) else {
            return L("Данные встречи изменились. Выберите встречу заново.")
        }
        return nil
    }

    var body: some View {
        let meetings = candidates
        let warning = conflict(in: meetings)
        VStack(alignment: .leading, spacing: 14) {
            Text(LF("Добавить встречу в серию «{0}»", arguments: [series.name]))
                .font(AppTypography.modalTitle).lineLimit(2).help(series.name)
            if let folder = app.notes.folder(app.folderSelection) {
                Label(LF("В папке «{0}»", arguments: [folder.name]), systemImage: "folder")
                    .font(AppTypography.caption).foregroundStyle(Ink.secondaryText).lineLimit(1).help(folder.name)
            }
            TextField(L("Название, проект или имя"), text: $query).afterSearchField()
                .accessibilityIdentifier("series.link.search")
                .onChange(of: query) { _, _ in selection = nil; failure = "" }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if meetings.isEmpty {
                            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                 ? L("Нет встреч без серии") : L("Ничего не найдено"))
                                .foregroundStyle(Ink.secondaryText).padding(10)
                        }
                        ForEach(meetings) { meeting in
                            row(meeting, context: app.notes.context(for: meeting.id)).id(meeting.id)
                        }
                    }
                }.onChange(of: selection?.meetingID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }.disabled(!seriesAvailable || app.isTerminating)
            if let warning {
                Text(warning).font(AppTypography.caption).foregroundStyle(Ink.warning)
            } else if let selection {
                preview(selection)
            }
            if warning == nil && !failure.isEmpty {
                Text(failure).font(AppTypography.caption).foregroundStyle(Ink.warning).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(L("Отмена")) { finish() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("series.link.cancel")
                Button(L("Добавить")) { save() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(AfterSoftButtonStyle(.primary)).tint(Ink.actionFill)
                    .disabled(selection == nil || warning != nil || app.isTerminating || finished)
                    .accessibilityIdentifier("series.link.save")
            }
        }.padding(24).frame(width: 530, height: 470).background(Ink.paper).appControlDefaults()
            .interactiveDismissDisabled(selection != nil)
            .onChange(of: selection) { _, value in
                if !finished { UnsavedEditorRegistry.set(id: editorID, title: L("Связь встречи"), dirty: value != nil) }
            }
            .onDisappear { finished = true; UnsavedEditorRegistry.remove(id: editorID) }
    }

    private func row(_ meeting: Meeting, context: MeetingContext) -> some View {
        let checked = selection == context && selectedFolder == app.folderSelection
        let date = Date(timeIntervalSince1970: meeting.createdAt)
            .formatted(.dateTime.day().month(.abbreviated).year().hour().minute().locale(UILocale()))
        let names = Set(meeting.speakerNames.values).subtracting([context.person]).sorted()
        let folder = app.folderSelection == nil ? app.notes.folder(context.folderID)?.name ?? L("Без папки") : ""
        let details = ([context.project, context.person] + names + [folder]).filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            selection = context
            selectedFolder = app.folderSelection
            failure = ""
        } label: {
            HStack(spacing: 10) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(checked ? Ink.accent : Ink.secondaryText).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(meeting.title).font(AppTypography.controlStrong).lineLimit(2)
                    if !details.isEmpty {
                        Text(details).font(AppTypography.caption).foregroundStyle(Ink.secondaryText).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Text(date).font(AppTypography.caption).foregroundStyle(Ink.secondaryText).fixedSize()
            }.padding(9).multilineTextAlignment(.leading).contentShape(Rectangle())
                .background(checked ? Ink.selection : .clear, in: RoundedRectangle(cornerRadius: AppLayout.controlRadius))
        }.buttonStyle(.plain).help([meeting.title, details, date].joined(separator: "\n"))
            .accessibilityAddTraits(checked ? .isSelected : [])
            .accessibilityIdentifier("series.link.row." + meeting.id)
    }

    private func preview(_ context: MeetingContext) -> some View {
        let projectEmpty = context.project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let personEmpty = context.person.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let count = context.speakerCount ?? series.speakerCount
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
            field(L("Проект"), value: projectEmpty ? series.project : context.project, inherited: projectEmpty)
            field(L("Человек"), value: personEmpty ? series.person : context.person, inherited: personEmpty)
            field(L("Участников, включая вас"), value: count == 0 ? L("Авто") : String(count), inherited: context.speakerCount == nil)
        }.font(AppTypography.control).padding(12)
            .background(Ink.soft, in: RoundedRectangle(cornerRadius: AppLayout.controlRadius))
            .accessibilityElement(children: .contain).accessibilityIdentifier("series.link.preview")
    }

    private func field(_ label: String, value: String, inherited: Bool) -> some View {
        GridRow {
            Text(label).foregroundStyle(Ink.secondaryText).fixedSize()
            Text(value.isEmpty ? "—" : value).lineLimit(1).help(value).frame(maxWidth: .infinity, alignment: .leading)
            Text(value.isEmpty ? "" : inherited ? L("Из серии") : L("Сохранится"))
                .font(AppTypography.caption).foregroundStyle(Ink.secondaryText).fixedSize()
        }
    }

    private func finish() {
        finished = true
        UnsavedEditorRegistry.remove(id: editorID)
        dismiss()
    }

    private func save() {
        guard !finished, !app.isTerminating, let selection, selection.seriesID == nil,
              conflict(in: candidates) == nil else { return }
        do {
            // Omission clears an override. Pass even an explicit zero (automatic detection).
            let saved = try app.saveSpeakerPlan(context: selection, series: series, speakerCount: selection.speakerCount)
            finish()
            onSaved(saved.context.meetingID)
        } catch {
            failure = L(error.localizedDescription)
            app.notes.reload()
        }
    }
}
