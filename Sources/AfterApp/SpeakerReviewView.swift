import AfterLocalization
import AppKit
import AfterCore
import SwiftUI

struct SpeakerReviewView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let meetingID: String
    var meetingTitle: String? = nil
    @State private var samples: [SpeakerSample] = []
    @State private var history: URL?
    @State private var editingPlan = false

    private struct VoiceScope: Hashable {
        let series: MeetingSeries
        let context: MeetingContext
        let revision: UInt64
        let labels: [String: String]
    }

    private var detected: Int { samples.lazy.filter { $0.id != "unknown" }.count }
    private var planFirst: Bool { samples.count > 3 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text(L("Собеседники")).font(AppTypography.modalTitle)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("speakers.panel")
                Text(LF("Меток голоса · {0}", arguments: [String(detected)]))
                    .foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if let history {
                    Button { NSWorkspace.shared.open(history) } label: {
                        Label(L("История"), systemImage: "clock.arrow.circlepath")
                    }.buttonStyle(.borderless).accessibilityIdentifier("speakers.history")
                }
                ClosePlanButton(dirty: editingPlan, identifier: "speakers.close")
            }
            // A tall creation form or an error must not push the sheet controls off screen.
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let meetingTitle {
                        Text(meetingTitle).font(AppTypography.controlStrong).lineLimit(2).help(meetingTitle)
                            .accessibilityIdentifier("speakers.meeting")
                    }
                    if detected >= 10 && detected != store.effectiveSpeakerCount(for: meetingID) {
                        Label(L("After мог разделить один голос на несколько. Проверьте число участников."),
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Ink.warning).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("speakers.warning")
                    }
                    if planFirst { plan; Divider() }
                    if !editingPlan && !samples.isEmpty, let series = store.speakerPlan(for: meetingID).series {
                        SeriesVoiceView(series: series, meetingID: meetingID, revision: store.transcriptRevision)
                            .id(VoiceScope(series: series, context: store.notes.context(for: meetingID),
                                           revision: store.transcriptRevision, labels: store.selected?.speakerNames ?? [:]))
                    }
                    if !samples.isEmpty { speakerList }
                    if !planFirst {
                        if !samples.isEmpty { Divider() }
                        plan
                    }
                }
                .padding(.vertical, 4).padding(.trailing, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: 420)
        }
        .font(AppTypography.control).frame(width: 520).padding(AppLayout.contentInset)
        .appControlDefaults()
        .onAppear {
            let directory = store.meetingDirectory(meetingID).appendingPathComponent("diarization-history")
            history = FileManager.default.fileExists(atPath: directory.path) ? directory : nil
        }
        .onChange(of: store.transcriptRevision, initial: true) { _, _ in
            guard meetingID == store.selection else { return }
            samples = SpeakerSample.make(from: store.transcript?.segments ?? [])
        }
        .onChange(of: store.selection, initial: true) { _, id in if id != meetingID { dismiss() } }
    }

    private var plan: some View {
        VStack(alignment: .leading, spacing: 10) {
            MeetingPlanEditor(meetingID: meetingID, onRecalculate: store.runtimeReady ? { dismiss() } : nil,
                              onDirtyChange: { editingPlan = $0 })
            if !store.runtimeReady {
                HStack {
                    Text(L("Для пересчёта нужно подготовить распознавание речи."))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("Подготовить распознавание")) {
                        dismiss()
                        store.openSettings("speech")
                    }.accessibilityIdentifier("speakers.setup")
                }
            }
        }.disabled(!store.canEditSpeakers(for: meetingID))
    }

    private var speakerList: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(samples) { sample in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            SpeakerLabel(speaker: sample.id, meeting: store.selected)
                            Text(Exporter.timestamp(sample.start)).monospacedDigit()
                                .font(AppTypography.caption).foregroundStyle(.secondary)
                        }
                        Text(sample.text).lineLimit(1).foregroundStyle(.secondary)
                            .help(sample.text)
                    }
                    Spacer(minLength: 0)
                    SpeakerRenameButton(speaker: sample.id) {
                        Text(L("Переименовать…"))
                    }.buttonStyle(.borderless).fixedSize()
                        .accessibilityIdentifier("speakers.rename." + sample.id)
                }.frame(height: 60)
            }
        }
    }
}

private struct SpeakerSample: Identifiable {
    let id: String
    let start: Double
    let text: String

    static func make(from segments: [Segment]) -> [SpeakerSample] {
        // Keep first-appearance order and prefer a non-overlapping excerpt.
        var order: [String] = []
        var examples: [String: Segment] = [:]
        for segment in segments {
            if let previous = examples[segment.speaker] {
                guard !segment.text.isEmpty, previous.text.isEmpty || (previous.overlap && !segment.overlap) else { continue }
            } else {
                order.append(segment.speaker)
            }
            examples[segment.speaker] = segment
        }
        return order.compactMap { key in
            guard let segment = examples[key] else { return nil }
            let excerpt = segment.text.prefix(180).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return SpeakerSample(id: key, start: segment.start, text: excerpt)
        }
    }
}

extension AppStore {
    func canReviewSpeakers(in id: String) -> Bool {
        !busy && !isRecording && !isTerminating && !isMeetingMediaProtected(id)
            && !jobs.contains(objectID: id, kinds: ["transcribe", "diarize"])
    }

    func canEditSpeakers(for id: String?) -> Bool {
        guard let id else { return false }
        return selection == id && canReviewSpeakers(in: id)
    }
}

struct SpeakerLabel: View {
    let speaker: String
    let meeting: Meeting?

    private var name: String {
        if let custom = meeting?.speakerNames[speaker], !custom.isEmpty { return custom }
        if speaker == "unknown" { return L("Голос не определён") }
        if speaker == "self" { return L("Вы") }
        return LF("Участник {0}", arguments: [speaker.replacingOccurrences(of: "speaker_", with: "")])
    }

    private var color: Color {
        if speaker == "self" { return Ink.green }
        if speaker == "unknown" { return .gray }
        let value = Int(speaker.replacingOccurrences(of: "speaker_", with: "")) ?? 0
        return [Ink.accent, Ink.green, .orange, .pink, .cyan][abs(value % 5)]
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(name).font(AppTypography.controlStrong).lineLimit(1)
        }
    }
}

private struct SpeakerNameTarget: Identifiable {
    let id = UUID()
    let meetingID: String
    let speaker: String
    let revision: UInt64
    let original: String
}

struct SpeakerRenameButton<Label: View>: View {
    @EnvironmentObject private var store: AppStore
    let speaker: String
    @ViewBuilder var label: () -> Label
    @State private var target: SpeakerNameTarget?

    var body: some View {
        Button {
            guard let meeting = store.selected, store.canEditSpeakers(for: meeting.id) else { return }
            target = SpeakerNameTarget(meetingID: meeting.id, speaker: speaker,
                                       revision: store.transcriptRevision, original: meeting.speakerNames[speaker] ?? "")
        } label: { label() }
        .help(L("Переименовать собеседника"))
        .disabled(!store.canEditSpeakers(for: store.selection))
        .popover(item: $target) { target in
            SpeakerNameEditor(target: target, name: target.original).environmentObject(store)
        }
    }
}

private struct SpeakerNameEditor: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let target: SpeakerNameTarget
    @State var name: String
    @State private var error: String?
    @FocusState private var focused: Bool

    private var suggestion: String {
        guard isCurrent, target.speaker != "self", target.speaker != "unknown" else { return "" }
        let plan = store.speakerPlan(for: target.meetingID)
        if store.effectiveSettings(for: target.meetingID).features.tasks {
            return plan.context.person.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A series can be managed independently. Never expose a hidden, unrelated context name.
        guard let series = plan.series, series.id == plan.context.seriesID,
              series.person == plan.context.person else { return "" }
        return series.person.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var isCurrent: Bool {
        guard let meeting = store.selected, meeting.id == target.meetingID else { return false }
        return store.transcriptRevision == target.revision && (meeting.speakerNames[target.speaker] ?? "") == target.original
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { isCurrent && trimmed != target.original && store.canEditSpeakers(for: target.meetingID) }

    var body: some View {
        let hint = suggestion
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Имя собеседника")).font(AppTypography.heading)
            TextField(L("Имя"), text: $name)
                .textFieldStyle(.roundedBorder).focused($focused)
                .accessibilityIdentifier("speakers.name")
            if !hint.isEmpty {
                Button {
                    guard suggestion == hint else { return }
                    name = hint
                    focused = true
                } label: {
                    Text(LF("Подставить «{0}» из контекста встречи", arguments: [hint])).lineLimit(1)
                }.buttonStyle(.borderless).disabled(trimmed == hint)
                    .accessibilityIdentifier("speakers.suggest")
            }
            Text(L("Имя изменится во всех репликах этого собеседника. Метки голосов определены автоматически и могут ошибаться."))
                .font(AppTypography.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !isCurrent {
                Text(L("Метки или имена изменились. Откройте редактирование заново.")).foregroundStyle(Ink.warning)
            } else if let error {
                Text(error).foregroundStyle(Ink.warning).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L("Отмена")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(AfterSoftButtonStyle()).accessibilityIdentifier("speakers.cancel")
                Button(L("Сохранить"), action: save).keyboardShortcut(.defaultAction)
                    .buttonStyle(AfterSoftButtonStyle(.primary)).disabled(!canSave)
                    .accessibilityIdentifier("speakers.save")
            }
        }
        .font(AppTypography.control).padding(18).frame(width: 360)
        .onAppear { focused = true }
        .onChange(of: name) { _, _ in error = nil }
        .onChange(of: store.selection) { _, next in if next != target.meetingID { dismiss() } }
    }

    private func save() {
        guard canSave else { return }
        store.renameSpeaker(target.speaker, name: trimmed)
        if store.selected?.speakerNames[target.speaker] == trimmed { dismiss() }
        else { error = store.error ?? L("Не удалось сохранить имя собеседника.") }
    }
}
