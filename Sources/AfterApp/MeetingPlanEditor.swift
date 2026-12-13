import AfterCore
import AfterLocalization
import SwiftUI

struct SpeakerCountPicker: View {
    @Binding var selection: Int?
    var inheritedTitle: String?
    private var options: [AfterPickerOption<Int>] {
        var result = [AfterPickerOption<Int>]()
        if let inheritedTitle { result.append(.init(title: inheritedTitle, value: -1)) }
        result.append(.init(title: L("Автоматически"), value: 0))
        result += (1...100).map { .init(title: String($0), value: $0) }
        return result
    }
    var body: some View {
        AfterCompactPicker(L("Участников, включая вас"), selection: Binding(
            get: { selection ?? -1 }, set: { selection = $0 == -1 ? nil : $0 }),
            options: options, showsLabel: false, maxWidth: 216, searchable: true, identifier: "series.count")
    }
}

struct SeriesFields: View {
    @Binding var series: MeetingSeries
    var body: some View {
        VStack(spacing: 10) {
            TextField(L("Название серии"), text: $series.name).accessibilityIdentifier("series.name")
            HStack {
                TextField(L("Проект"), text: $series.project).accessibilityIdentifier("series.project")
                TextField(L("Человек"), text: $series.person).accessibilityIdentifier("series.person")
            }
        }.textFieldStyle(.roundedBorder)
    }
}

/// Keep the revisions that the user saw when opening the form. A background
/// refresh cannot silently attach a draft to a different meeting or series.
struct MeetingPlanEditor: View {
    @EnvironmentObject private var app: AppStore
    let meetingID: String
    var onRecalculate: (() -> Void)? = nil
    var onDirtyChange: ((Bool) -> Void)? = nil
    @State private var baseline: MeetingSpeakerPlan?
    @State private var selected: MeetingSeries?
    @State private var count: Int?
    @State private var creatingSeries = false
    @State private var draftSeries = MeetingSeries(name: "", speakerCount: 2)
    private var newSeries: MeetingSeries? { creatingSeries ? draftSeries : nil }
    @State private var updateSeries = false
    @State private var saved = false
    @State private var failure = ""
    @State private var confirmation: Confirmation?
    @State private var editorID = UUID()

    private struct Confirmation: Identifiable {
        let id = UUID()
        let count: Int
        let transcriptRevision: UInt64
        let names: [String: String]
    }

    private var dirty: Bool {
        guard let baseline else { return false }
        return newSeries != nil || updateSeries || count != baseline.context.speakerCount || selected?.id != baseline.context.seriesID
    }
    private var inherited: Int { selected?.speakerCount ?? app.settings.speakerCount }
    private var requested: Int { count ?? inherited }
    private var invalid: Bool {
        app.isTerminating || baseline == nil || newSeries?.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
    }
    private var cannotRun: Bool {
        invalid || !app.runtimeReady || app.busy || app.isRecording || app.selection != meetingID ||
        app.isMeetingMediaProtected(meetingID) || app.jobs.contains(objectID: meetingID, kinds: ["diarize", "transcribe"])
    }
    private var inheritedLabel: String {
        let label = selected == nil ? L("По умолчанию") : L("Как в серии")
        return label + " · " + (inherited == 0 ? L("Авто") : String(inherited))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if creatingSeries {
                HStack {
                    Text(L("Новая серия")).font(AppTypography.controlStrong)
                    Spacer()
                    Button(L("Отмена")) { creatingSeries = false; failure = "" }.buttonStyle(.borderless)
                }
                SeriesFields(series: $draftSeries)
                HStack {
                    Text(L("Участников, включая вас"))
                    Spacer()
                    SpeakerCountPicker(selection: Binding(get: { draftSeries.speakerCount },
                        set: { draftSeries.speakerCount = $0 ?? 0 }), inheritedTitle: nil)
                }
            } else {
                seriesPicker
                HStack {
                    Text(L("Участников, включая вас"))
                    Spacer()
                    SpeakerCountPicker(selection: $count, inheritedTitle: inheritedLabel)
                    if requested != 2 {
                        Button(L("Нас было двое")) { count = 2 }
                            .buttonStyle(.borderless).foregroundStyle(Ink.accent).accessibilityIdentifier("series.two")
                    }
                }
                if let selected, let count, count != selected.speakerCount {
                    Toggle(LF("Запомнить для серии «{0}»", arguments: [selected.name]), isOn: $updateSeries)
                        .lineLimit(2).accessibilityIdentifier("series.remember")
                }
            }
            if !app.settings.diarization {
                Text(L("При распознавании разделение голосов выключено в настройках."))
                    .font(AppTypography.caption).foregroundStyle(Ink.warning)
            }
            if !failure.isEmpty {
                Text(failure).foregroundStyle(Ink.warning).font(AppTypography.caption).textSelection(.enabled)
            }
            HStack {
                if saved && !dirty {
                    Label(L("Сохранено"), systemImage: "checkmark").font(AppTypography.caption).foregroundStyle(Ink.green)
                } else if count != nil && selected != nil && !updateSeries && newSeries == nil {
                    Text(L("Только эта встреча")).font(AppTypography.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Сохранить")) { save() }.disabled(!dirty || invalid)
                    .accessibilityIdentifier("series.save")
                if onRecalculate != nil {
                    Button(L("Пересчитать")) {
                        confirmation = Confirmation(count: newSeries?.speakerCount ?? requested, transcriptRevision: app.transcriptRevision,
                                                    names: app.selected?.speakerNames ?? [:])
                    }.buttonStyle(AfterSoftButtonStyle(.primary)).disabled(cannotRun).accessibilityIdentifier("series.recalculate")
                }
            }
        }
        .font(AppTypography.control)
        .onAppear { if baseline == nil { accept(app.speakerPlan(for: meetingID)) } }
        .onChange(of: app.speakerPlan(for: meetingID)) { _, latest in
            if !dirty && confirmation == nil { accept(latest) }
        }
        .onChange(of: count) { _, _ in updateSeries = false }
        .onChange(of: dirty) { _, value in
            onDirtyChange?(value)
            UnsavedEditorRegistry.set(id: editorID, title: L("Серия и участники"), dirty: value)
            if value { saved = false }
        }
        .onDisappear { UnsavedEditorRegistry.remove(id: editorID) }
        .interactiveDismissDisabled(dirty)
        .alert(item: $confirmation) { request in
            let count = request.count == 0 ? L("Автоматически") : String(request.count)
            return Alert(title: Text(L("Пересчитать голоса?")),
                message: Text(LF("Участников · {0}. Настройки сохранятся. Имена голосов придётся указать заново. Текст и время реплик сохранятся, прежние метки останутся в истории.", arguments: [count])),
                primaryButton: .default(Text(L("Пересчитать"))) { save(recalculate: request) },
                secondaryButton: .cancel(Text(L("Отмена"))))
        }
    }

    private var seriesPicker: some View {
        HStack {
            if !app.meetingSeries.isEmpty || selected != nil {
                AfterCompactPicker(L("Серия"), selection: Binding(get: { selected?.id ?? "" }, set: { id in
                    guard id != selected?.id else { return }
                    selected = app.meetingSeries.first { $0.id == id }
                    // Linking an unassigned recording, like adding it from
                    // Series, preserves a manual guest count or explicit Auto.
                    if baseline?.context.seriesID != nil {
                        count = id == baseline?.context.seriesID ? baseline?.context.speakerCount : nil
                    }
                    updateSeries = false
                }), options: [.init(title: L("Без серии"), value: "")] + app.meetingSeries.map {
                    .init(title: $0.name, value: $0.id)
                }, maxWidth: 235, searchable: true, identifier: "series.choose")
            }
            Spacer()
            Button {
                let context = app.effectiveSettings(for: meetingID).features.tasks ? app.notes.context(for: meetingID) : nil
                creatingSeries = true
                draftSeries = MeetingSeries(name: "", project: context?.project ?? "", person: context?.person ?? "",
                                          speakerCount: requested == 0 && count == nil ? 2 : requested)
            } label: { Label(L("Новая серия"), systemImage: "plus") }
                .buttonStyle(.borderless).accessibilityIdentifier("series.new")
        }
    }

    private func accept(_ plan: MeetingSpeakerPlan) {
        baseline = plan
        selected = plan.series
        count = plan.context.speakerCount
        creatingSeries = false
        updateSeries = false
        failure = ""
    }

    private func save(recalculate: Confirmation? = nil) {
        guard let baseline, !invalid else { return }
        if let request = recalculate {
            guard !cannotRun, request.transcriptRevision == app.transcriptRevision,
                  request.names == app.selected?.speakerNames, request.count == (newSeries?.speakerCount ?? requested) else {
                failure = L("Встреча изменилась. Откройте её заново.")
                return
            }
        }
        do {
            let committed: MeetingSpeakerPlan
            if dirty {
                var target = newSeries ?? selected
                if updateSeries && newSeries == nil { target?.speakerCount = requested }
                let writing = newSeries != nil || updateSeries
                committed = try app.saveSpeakerPlan(context: baseline.context, series: target,
                    speakerCount: writing ? nil : count, writeSeries: writing)
            } else {
                committed = try app.currentSpeakerPlan(for: meetingID)
                guard committed == baseline else {
                    failure = L("Встреча изменилась. Откройте её заново.")
                    app.notes.reload()
                    return
                }
            }
            accept(committed)
            saved = true
            if let request = recalculate {
                let id = meetingID
                onRecalculate?()
                Task { await app.rediarizeMeeting(id, speakers: request.count) }
            }
        } catch {
            failure = error.localizedDescription
            app.notes.reload()
        }
    }
}
