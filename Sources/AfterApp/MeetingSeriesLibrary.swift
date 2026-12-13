import AfterCore
import AfterLocalization
import SwiftUI

struct MeetingSeriesLibrary: View {
    @EnvironmentObject private var app: AppStore
    @State private var editing: MeetingSeries?
    @State private var pendingDelete: MeetingSeries?
    @State private var pendingForget: MeetingSeries?
    @State private var query = ""
    @State private var failure = ""

    var body: some View {
        let series = app.meetingSeries
        let matches = series.filter { item in
            query.isEmpty || [item.name, item.project, item.person].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        let groups = Dictionary(grouping: app.noteMeetings, by: { app.notes.context(for: $0.id).seriesID })
        HStack {
            Text(L("Выберите серию при записи или импорте. After подставит проект, человека и число участников."))
                .font(AppTypography.control).foregroundStyle(Ink.secondaryText).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { editing = MeetingSeries(name: "", speakerCount: 2) } label: {
                Label(L("Новая серия"), systemImage: "plus")
            }.accessibilityIdentifier("series.create").disabled(app.isTerminating)
                .alert(item: $pendingForget) { item in
                    Alert(title: Text(LF("Забыть образец голоса для серии «{0}»?", arguments: [item.name])),
                          message: Text(L("After удалит ссылку для всей серии. Записи и подписанные реплики сохранятся.")),
                          primaryButton: .destructive(Text(L("Забыть"))) {
                              do { try app.forgetVoice(item); failure = "" }
                              catch { failure = L(error.localizedDescription); app.notes.reload() }
                          }, secondaryButton: .cancel(Text(L("Отмена"))))
                }
        }
        .sheet(item: $editing) { series in
            SeriesSheet(original: series).environmentObject(app)
        }
        .alert(item: $pendingDelete) { item in
            Alert(title: Text(LF("Удалить серию «{0}»?", arguments: [item.name])),
                  message: Text(L("Встречи во всех папках сохранят свои проекты, людей и число участников. Отменить удаление серии нельзя.")),
                  primaryButton: .destructive(Text(L("Удалить"))) {
                      do { try app.deleteMeetingSeries(item); failure = "" }
                      catch { failure = error.localizedDescription; app.notes.reload() }
                  }, secondaryButton: .cancel(Text(L("Отмена"))))
        }
        if let folder = app.notes.folder(app.folderSelection) {
            Text(LF("Серии доступны во всей библиотеке. Ниже показаны встречи из папки «{0}».", arguments: [folder.name]))
                .font(AppTypography.caption).foregroundStyle(.secondary)
        }
        if series.count > 7 || !query.isEmpty {
            TextField(L("Найти серию"), text: $query).afterSearchField()
        }
        if !failure.isEmpty { Text(failure).foregroundStyle(Ink.warning).textSelection(.enabled) }
        if matches.isEmpty {
            NotesEmpty(title: query.isEmpty ? L("Серий пока нет") : L("Ничего не найдено"),
                       text: query.isEmpty ? L("Например, для уроков с преподавателем укажите двух участников, включая себя.") : "",
                       icon: "repeat")
        }
        ForEach(matches) { item in
            let related = groups[item.id] ?? []
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(item.name).font(AppTypography.heading).lineLimit(2)
                    if item.calendarKey != nil {
                        Image(systemName: "calendar").foregroundStyle(Ink.secondaryText)
                            .accessibilityLabel(L("Связано с повторяющимся событием")).help(L("Связано с повторяющимся событием"))
                    }
                    Spacer()
                    Button(L("Изменить")) { editing = item }.accessibilityIdentifier("series.edit." + item.id)
                    Button(role: .destructive) { pendingDelete = item } label: { Image(systemName: "trash") }
                        .accessibilityLabel(L("Удалить серию")).help(L("Удалить серию"))
                }
                let count = item.speakerCount == 0 ? L("Авто") : String(item.speakerCount)
                Text([item.project, item.person, LF("Участников · {0}", arguments: [count])].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(AppTypography.control).foregroundStyle(.secondary).textSelection(.enabled)
                if item.voiceReference != nil {
                    Button { pendingForget = item } label: {
                        Label(L("Забыть образец голоса…"), systemImage: "waveform")
                    }.buttonStyle(.borderless).accessibilityIdentifier("series.forget." + item.id)
                }
                if !related.isEmpty {
                    DisclosureGroup(LF("Встреч: {0}", arguments: [String(related.count)])) {
                        ForEach(related) { meeting in
                            Button { app.openMeeting(meeting.id) } label: {
                                Text(meeting.title).frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.borderless)
                        }
                    }
                }
            }.padding(16).background(Ink.soft, in: RoundedRectangle(cornerRadius: 10))
        }

    }
}

private struct SeriesSheet: View {
    @EnvironmentObject private var app: AppStore
    @Environment(\.dismiss) private var dismiss
    let original: MeetingSeries
    @State private var draft: MeetingSeries
    @State private var failure = ""
    @State private var editorID = UUID()

    init(original: MeetingSeries) {
        self.original = original
        _draft = State(initialValue: original)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(original.revision == 0 ? L("Новая серия") : L("Изменить серию")).font(AppTypography.modalTitle)
            SeriesFields(series: $draft)
            if let key = original.calendarKey {
                Toggle(L("Выбирать эту серию по календарю"), isOn: Binding(
                    get: { draft.calendarKey != nil }, set: { draft.calendarKey = $0 ? key : nil }))
                    .accessibilityIdentifier("series.calendar.link")
                if draft.calendarKey == nil {
                    Text(L("После сохранения привязка исчезнет. Прошлые встречи сохранятся."))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(L("Участников, включая вас"))
                Spacer()
                SpeakerCountPicker(selection: Binding(get: { draft.speakerCount },
                    set: { draft.speakerCount = $0 ?? 0 }), inheritedTitle: nil)
            }
            Text(L("Проект и человек подставляются при привязке. Новое число применяется при следующей обработке встреч без своего значения."))
                .font(AppTypography.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !failure.isEmpty { Text(failure).foregroundStyle(Ink.warning).textSelection(.enabled) }
            HStack {
                Spacer()
                Button(L("Отмена")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Сохранить")) {
                    do {
                        try app.saveMeetingSeries(draft, clearCalendarKey: original.calendarKey != nil && draft.calendarKey == nil)
                        dismiss()
                    }
                    catch { failure = error.localizedDescription; app.notes.reload() }
                }.accessibilityIdentifier("series.commit").keyboardShortcut(.defaultAction)
                    .disabled(draft == original || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || app.isTerminating)
            }
        }.padding(24).frame(width: 510).appControlDefaults()
            .interactiveDismissDisabled(draft != original)
            .onChange(of: draft != original) { _, dirty in
                UnsavedEditorRegistry.set(id: editorID, title: L("Серия"), dirty: dirty)
            }
            .onDisappear { UnsavedEditorRegistry.remove(id: editorID) }
    }
}

struct MeetingPlanSheet: View {
    @Environment(\.dismiss) private var dismiss
    let meeting: Meeting
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L("Серия и участники")).font(AppTypography.modalTitle)
                Spacer()
                Button(L("Закрыть")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(meeting.title).lineLimit(2).foregroundStyle(.secondary)
            MeetingPlanEditor(meetingID: meeting.id)
        }.padding(24).frame(width: 566).appControlDefaults()
    }
}
