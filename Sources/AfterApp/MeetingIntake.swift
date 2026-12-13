import AfterCore
import AfterLocalization
import Foundation
import SwiftUI

struct MeetingImportRequest: Identifiable {
    let id = UUID()
    let source: URL
    let folderID: String?
}

struct NewMeetingSeriesPicker: View {
    @ObservedObject var store: AppStore
    @ObservedObject var calendar: CalendarStore
    @Binding var choice: SeriesIntakeChoice
    @Binding var title: String
    let folderID: String?
    let live: Bool
    let identifier: String
    @State private var event: RecordingCalendarEvent?

    private struct Lookup: Equatable {
        let folderID: String?
        let enabled: Bool
        let revision: Int
    }

    private var selected: MeetingSeries? { choice.selected }
    private var lookup: Lookup {
        let enabled = live && calendar.connected && !store.notes.workspace.meetingSeries.isEmpty
            && store.effectiveSettings(folderID: folderID).features.calendar
        return Lookup(folderID: folderID, enabled: enabled, revision: enabled ? calendar.recordingEventRevision : 0)
    }

    private var currentEvent: RecordingCalendarEvent? {
        guard lookup.enabled, let event,
              calendar.isCurrentRecordingEvent(event, at: Date(), folderID: folderID) else { return nil }
        return event
    }

    private func refresh() {
        let current = currentEvent
        let proposal = choice.manual ? nil : store.suggestSeries(title: title, folderID: folderID, event: current)
        choice.refresh(proposal, currentEvent: current)
    }

    private func readCalendar() async {
        event = nil
        refresh()
        guard lookup.enabled else { return }
        while !Task.isCancelled {
            let result = await calendar.recordingEvent(at: Date(), folderID: folderID)
            guard !Task.isCancelled else { return }
            event = result
            refresh()
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private var reason: String? {
        switch choice.suggestion?.source {
        case .calendar(let event) where event == currentEvent:
            return LF("Из календаря · {0}", arguments: [event.title])
        case .eventHistory(let event) where event == currentEvent:
            return L("По названию события и прошлым встречам")
        case .title: return L("По прошлым встречам")
        default: return nil
        }
    }

    private var options: [AfterPickerOption<MeetingSeries?>] {
        let series = store.meetingSeries
        var entries = [AfterPickerOption<MeetingSeries?>(title: L("Без серии"), value: nil)]
        for item in series {
            let title = [item.name, item.project, item.person].filter { !$0.isEmpty }.joined(separator: " · ")
            entries.append(.init(title: title, value: item))
        }
        if let selected, !series.contains(selected) {
            entries.append(.init(title: L("Серия недоступна"), value: selected, isEnabled: false))
        }
        return entries
    }

    var body: some View {
        if !store.notes.workspace.meetingSeries.isEmpty || selected != nil {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    AfterCompactPicker(L("Серия"), selection: Binding(get: { selected }, set: { choice.select($0) }),
                        options: options, maxWidth: selected == nil ? 300 : 220, searchable: true,
                        acceptsReselection: true, identifier: identifier)
                        .fixedSize(horizontal: true, vertical: false)
                    if let selected {
                        Spacer(minLength: 0)
                        Image(systemName: "person.2").accessibilityHidden(true)
                        let label = selected.speakerCount == 0 ? L("Авто") : String(selected.speakerCount)
                        SpeakerCountPicker(selection: $choice.speakerCount, inheritedTitle: L("Как в серии") + " · " + label)
                            .help(L("Включая вас. Изменение действует только для этой встречи."))
                    }
                }
                if let reason {
                    HStack {
                        Text(verbatim: reason).lineLimit(1).foregroundStyle(Ink.secondaryText)
                            .accessibilityIdentifier(identifier + ".suggestion")
                        Button(L("Без серии")) { choice.select(nil) }.buttonStyle(.link)
                            .accessibilityIdentifier(identifier + ".reset")
                    }.font(AppTypography.caption)
                }
                if let selected, selected.calendarKey == nil, let event = currentEvent, let key = event.key,
                   !store.notes.workspace.meetingSeries.contains(where: { $0.calendarKey == key }) {
                    Toggle(LF("Запомнить для события «{0}»", arguments: [event.title]), isOn: Binding(
                        get: { choice.rememberedEvent == event }, set: { choice.remember($0 ? event : nil) }))
                        .toggleStyle(.checkbox).lineLimit(1).help(event.title)
                        .accessibilityIdentifier(identifier + ".remember")
                }
            }
            .task(id: lookup) { await readCalendar() }
            .onChange(of: title) { _, _ in refresh() }
            .onChange(of: store.notes.workspace.meetingSeries) { _, _ in refresh() }
        }
    }
}

struct MeetingImportPresentation: ViewModifier {
    @ObservedObject var store: AppStore
    @State private var confirmed: (source: URL, destination: RecordingDestination)?

    func body(content: Content) -> some View {
        content.sheet(item: $store.pendingMeetingImport, onDismiss: {
            // Let the import present Settings if the transcription runtime isn't ready.
            guard let confirmed else { return }
            self.confirmed = nil
            store.importFile(confirmed.source, destination: confirmed.destination)
        }) { request in
            MeetingImportSheet(store: store, request: request) { destination in
                guard store.pendingMeetingImport?.id == request.id else { return }
                confirmed = (request.source, destination)
                store.pendingMeetingImport = nil
            }
        }
    }
}

private struct MeetingImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: AppStore
    let request: MeetingImportRequest
    let confirm: (RecordingDestination) -> Void
    @State private var choice = SeriesIntakeChoice()

    private var destinationExists: Bool {
        (request.folderID == nil || store.notes.folder(request.folderID) != nil) &&
            (choice.selected.map { store.notes.workspace.meetingSeries.contains($0) } ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Импортировать запись")).font(AppTypography.modalTitle)
            Text(verbatim: request.source.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Label(store.notes.folder(request.folderID)?.name ??
                  (request.folderID == nil ? L("Без папки · настройки приложения") : L("Папка недоступна")),
                  systemImage: "folder").lineLimit(1).foregroundStyle(Ink.secondaryText)
            NewMeetingSeriesPicker(store: store, calendar: store.calendar, choice: $choice,
                                   title: .constant(request.source.deletingPathExtension().lastPathComponent),
                                   folderID: request.folderID, live: false, identifier: "import.series")
            HStack {
                Spacer()
                Button(L("Отмена")) { dismiss() }.buttonStyle(AfterSoftButtonStyle()).keyboardShortcut(.cancelAction)
                Button(L("Импортировать")) {
                    confirm(choice.destination(folderID: request.folderID))
                }.buttonStyle(AfterSoftButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("import.confirm")
                    .disabled(!destinationExists || store.busy || store.startingRecording || store.isTerminating)
            }
        }.padding(24).frame(width: 560).appControlDefaults()
    }
}
