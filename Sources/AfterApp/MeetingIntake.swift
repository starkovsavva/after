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
    @Binding var selected: MeetingSeries?
    @Binding var speakerCount: Int?
    let identifier: String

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
            HStack(spacing: 10) {
                AfterCompactPicker(L("Серия"), selection: Binding(get: { selected }, set: { choice in
                    if choice != selected { speakerCount = nil }
                    selected = choice
                }), options: options, maxWidth: selected == nil ? 300 : 166, searchable: true, identifier: identifier)
                if let selected {
                    Spacer(minLength: 0)
                    Image(systemName: "person.2").accessibilityHidden(true)
                    let label = selected.speakerCount == 0 ? L("Авто") : String(selected.speakerCount)
                    SpeakerCountPicker(selection: $speakerCount, inheritedTitle: L("Как в серии") + " · " + label)
                        .help(L("Включая вас. Изменение действует только для этой встречи."))
                }
            }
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
    @State private var selectedSeries: MeetingSeries?
    @State private var speakerCount: Int?

    private var destinationExists: Bool {
        (request.folderID == nil || store.notes.folder(request.folderID) != nil) &&
            (selectedSeries.map { store.notes.workspace.meetingSeries.contains($0) } ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Импортировать запись")).font(AppTypography.modalTitle)
            Text(verbatim: request.source.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Label(store.notes.folder(request.folderID)?.name ??
                  (request.folderID == nil ? L("Без папки · настройки приложения") : L("Папка недоступна")),
                  systemImage: "folder").lineLimit(1).foregroundStyle(Ink.secondaryText)
            NewMeetingSeriesPicker(store: store, selected: $selectedSeries, speakerCount: $speakerCount,
                                   identifier: "import.series")
            HStack {
                Spacer()
                Button(L("Отмена")) { dismiss() }.buttonStyle(AfterSoftButtonStyle()).keyboardShortcut(.cancelAction)
                Button(L("Импортировать")) {
                    confirm(RecordingDestination(folderID: request.folderID, series: selectedSeries, speakerCount: speakerCount))
                }.buttonStyle(AfterSoftButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("import.confirm")
                    .disabled(!destinationExists || store.busy || store.startingRecording || store.isTerminating)
            }
        }.padding(24).frame(width: 560).appControlDefaults()
    }
}
