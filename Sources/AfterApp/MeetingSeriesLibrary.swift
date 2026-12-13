import AfterCore
import AfterLocalization
import SwiftUI

struct SeriesSheet: View {
    @EnvironmentObject private var app: AppStore
    @Environment(\.dismiss) private var dismiss
    let original: MeetingSeries
    let onSaved: (String) -> Void
    @State private var draft: MeetingSeries
    @State private var failure = ""
    @State private var editorID = UUID()

    init(original: MeetingSeries, onSaved: @escaping (String) -> Void) {
        self.onSaved = onSaved
        self.original = original
        _draft = State(initialValue: original)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(original.revision == 0 ? L("Новая серия") : L("Изменить серию")).font(AppTypography.modalTitle)
            Text(L("Настройки серии общие для всех папок.")).font(AppTypography.caption).foregroundStyle(.secondary)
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
                        onSaved(draft.id)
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

struct ClosePlanButton: View {
    @Environment(\.dismiss) private var dismiss
    let dirty: Bool
    let identifier: String
    @State private var discard = false

    var body: some View {
        Button(L("Закрыть")) {
            if dirty { discard = true } else { dismiss() }
        }.keyboardShortcut(.cancelAction).accessibilityIdentifier(identifier)
            .alert(L("Закрыть без сохранения?"), isPresented: $discard) {
                Button(L("Не сохранять"), role: .destructive) { dismiss() }
                Button(L("Отмена"), role: .cancel) {}
            }
    }
}

struct MeetingPlanSheet: View {
    let meeting: Meeting
    @State private var dirty = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L("Серия и участники")).font(AppTypography.modalTitle)
                Spacer()
                ClosePlanButton(dirty: dirty, identifier: "series.close")
            }
            Text(meeting.title).lineLimit(2).foregroundStyle(.secondary)
            MeetingPlanEditor(meetingID: meeting.id, onDirtyChange: { dirty = $0 })
        }.padding(24).frame(width: 566).appControlDefaults()
    }
}
