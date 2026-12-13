import AfterCore
import AfterLocalization
import SwiftUI

/// The review sheet owns the suggestion and all in-flight reads. A new
/// transcript, plan, or label gives this section a new identity.
struct SeriesVoiceView: View {
    @EnvironmentObject private var app: AppStore
    let series: MeetingSeries
    let meetingID: String
    let revision: UInt64
    @State private var request: UUID?
    @State private var proposal: VoiceProposal?
    @State private var message = ""
    @State private var enrollment: Enrollment?
    @State private var confirmingRemoval = false

    private struct Enrollment: Identifiable {
        let id: String
        let name: String
        let contextRevision: Int
    }

    private var labels: [Enrollment] {
        let names = app.selected?.speakerNames ?? [:]
        return names.keys.sorted().compactMap { key in
            guard key.hasPrefix("speaker_"), let name = names[key], !name.isEmpty,
                  app.transcript?.segments.contains(where: { $0.speaker == key && !$0.overlap }) == true else { return nil }
            return Enrollment(id: key, name: name, contextRevision: app.notes.context(for: meetingID).revision)
        }
    }

    private func alreadyNamed(_ reference: VoiceReference) -> Bool {
        guard let source = app.meetings.first(where: { $0.id == reference.meetingID }),
              app.speakerPlan(for: reference.meetingID).context.seriesID == series.id,
              app.folderID(for: reference.meetingID) == reference.folderID,
              let name = source.speakerNames[reference.speaker], !name.isEmpty else { return false }
        return app.selected?.speakerNames.values.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame
        }) == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reference = series.voiceReference {
                if reference.folderID == app.folderID(for: meetingID) {
                    if reference.meetingID == meetingID {
                        HStack {
                            Label(L("Образец голоса для серии"), systemImage: "waveform")
                                .font(AppTypography.caption).foregroundStyle(.secondary)
                            Spacer()
                            forget
                        }
                    } else if alreadyNamed(reference) {
                        HStack {
                            Label(L("Собеседник уже подписан"), systemImage: "checkmark.circle")
                                .font(AppTypography.caption).foregroundStyle(Ink.green)
                                .accessibilityIdentifier("voice.named")
                            Spacer()
                            forget
                        }
                    } else if let proposal {
                        confirmation(proposal)
                    } else if request != nil {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(L("Сравниваю голоса на Mac…"))
                            Spacer()
                            Button(L("Отмена")) { request = nil }.accessibilityIdentifier("voice.cancel")
                        }
                    } else {
                        HStack {
                            Button { message = ""; request = UUID() } label: {
                                Label(L("Сравнить голоса"), systemImage: "waveform")
                            }.accessibilityIdentifier("voice.compare")
                                .help(L("Сравнение с образцом этой серии выполняется на Mac."))
                                .disabled(!app.runtimeReady)
                            Spacer()
                            forget
                        }
                    }
                } else {
                    Text(L("Образец голоса доступен только в исходной папке."))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
            } else {
                let people = labels
                if people.count == 1, let person = people.first {
                    Button { enrollment = person } label: {
                        Label(LF("Запомнить голос «{0}»…", arguments: [person.name]), systemImage: "waveform")
                            .lineLimit(1)
                    }.buttonStyle(.borderless).accessibilityIdentifier("voice.enroll")
                } else if people.count > 1 {
                    Menu(L("Выбрать образец голоса…")) {
                        ForEach(people) { person in
                            Button(person.name + " · " + person.id.replacingOccurrences(of: "speaker_", with: "")) {
                                enrollment = person
                            }
                        }
                    }.fixedSize().accessibilityIdentifier("voice.enroll")
                } else {
                    Text(L("Чтобы запомнить голос для серии, сначала подпишите собеседника."))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
            }
            if !message.isEmpty {
                Text(verbatim: message).font(AppTypography.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("voice.message")
            }
        }
        .disabled(!app.canEditSpeakers(for: meetingID))
        .alert(item: $enrollment) { choice in
            Alert(title: Text(LF("Запомнить голос «{0}» для серии «{1}»?", arguments: [choice.name, series.name])),
                  message: Text(L("Используйте голос с согласия собеседника. After сохранит ссылку на эту запись. Сравнение работает на Mac в той же папке. Каждое имя нужно подтвердить.")),
                  primaryButton: .default(Text(L("Запомнить"))) {
                      perform {
                          try app.rememberVoice(meetingID: meetingID, speaker: choice.id, name: choice.name, series: series,
                                                contextRevision: choice.contextRevision, transcriptRevision: revision)
                      }
                  }, secondaryButton: .cancel(Text(L("Отмена"))))
        }
        .alert(L("Забыть образец голоса?"), isPresented: $confirmingRemoval) {
            Button(L("Забыть"), role: .destructive) { perform { try app.forgetVoice(series) } }
            Button(L("Отмена"), role: .cancel) {}
        } message: { Text(L("After удалит ссылку для всей серии. Записи и подписанные реплики сохранятся.")) }
        .task(id: request) {
            guard let token = request else { return }
            defer { if request == token { request = nil } }
            do {
                let match = try await app.compareVoice(meetingID: meetingID, series: series)
                guard !Task.isCancelled, request == token else { return }
                proposal = match
                if match == nil { message = L("Уверенного совпадения нет. Можно подписать голос вручную.") }
            } catch {
                guard !Task.isCancelled, request == token else { return }
                message = L(error.localizedDescription)
            }
        }
    }

    private var forget: some View {
        Button(L("Забыть образец…")) { confirmingRemoval = true }
            .buttonStyle(.borderless).accessibilityIdentifier("voice.forget")
    }

    private func confirmation(_ match: VoiceProposal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LF("{0} · возможно, {1}", arguments: [
                LF("Участник {0}", arguments: [match.speaker.replacingOccurrences(of: "speaker_", with: "")]),
                match.comparison.name
            ])).font(AppTypography.controlStrong).lineLimit(2).accessibilityIdentifier("voice.proposal")
            if let segment = app.transcript?.segments.first(where: { $0.speaker == match.speaker && !$0.overlap }) {
                Text(Exporter.timestamp(segment.start) + " · " + segment.text)
                    .font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack {
                Button(L("Подтвердить имя")) {
                    perform { try app.acceptVoice(match, series: series, revision: revision) }
                    proposal = nil
                }.accessibilityIdentifier("voice.accept")
                Button(L("Пропустить")) { proposal = nil }.accessibilityIdentifier("voice.skip")
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); message = "" }
        catch { message = L(error.localizedDescription) }
    }
}
