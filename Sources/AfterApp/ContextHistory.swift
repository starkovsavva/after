import AfterCore
import AfterLocalization
import SwiftUI

struct ContextHistory: View {
    @EnvironmentObject private var app: AppStore
    @ObservedObject var notes: NotesStore
    let entry: ContextLibraryIndex.Entry
    let mode: String
    let wide: Bool
    let scoped: Bool
    let canLink: Bool
    @Binding var reveal: String?
    @Binding var speakerPanel: ContextSpeakerPanel?
    let navigate: (String, String) -> Void
    let editContext: (Meeting) -> Void
    let editSeries: (MeetingSeries) -> Void
    let attach: (MeetingSeries) -> Void
    @State private var expanded: String?
    @State private var confirmation: SeriesAction?
    @State private var failure = ""

    private enum SeriesAction: Identifiable {
        case delete(MeetingSeries)
        case forget(MeetingSeries)
        var id: String {
            switch self {
            case .delete(let value): "delete." + value.id
            case .forget(let value): "forget." + value.id
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !failure.isEmpty {
                Text(failure).foregroundStyle(Ink.warning).textSelection(.enabled).font(AppTypography.control)
            }
            Divider()
            if entry.meetings.isEmpty {
                ScrollView {
                    NotesEmpty(title: scoped ? L("В этой папке пока нет встреч серии") : L("В серии пока нет встреч"),
                               text: canLink ? L("Добавьте прошедшую встречу или выберите серию при записи и импорте.")
                                    : L("Выберите эту серию при записи или импорте встречи."), icon: "calendar")
                }
            } else {
                history
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert(item: $confirmation, content: confirm)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                if wide {
                    Text(entry.title).font(AppTypography.sectionTitle).lineLimit(2)
                        .help(entry.title).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("contexts.title")
                } else {
                    meetingCount
                }
                Spacer(minLength: 0)
                if let series = entry.series {
                    Button { editSeries(series) } label: { Text(L("Изменить")) }
                        .accessibilityIdentifier("series.edit." + series.id).disabled(app.isTerminating)
                    seriesMenu(series)
                } else if mode == "project" && app.isFeatureEnabled(.knowledgeBase) {
                    Button { app.voice.presentProjectBrief(entry.title) } label: {
                        Label(L("Подготовиться к созвону"), systemImage: "sparkle")
                    }.buttonStyle(AfterSoftButtonStyle()).fixedSize()
                        .disabled(app.voice.isWorking || app.isTerminating)
                        .accessibilityIdentifier("contexts.project-brief")
                }
            }
            if let series = entry.series {
                seriesInfo(series)
            }
            if wide || entry.series != nil {
                HStack(spacing: 10) {
                    if wide { meetingCount }
                    Spacer()
                    if let series = entry.series {
                        Button { attach(series) } label: {
                            Label(L("Добавить встречу…"), systemImage: "plus")
                        }.accessibilityIdentifier("series.link").disabled(!canLink || app.isTerminating)
                            .help(canLink ? L("Добавить встречу…") : L("Нет встреч без серии"))
                    }
                }
            }
        }
    }

    private var meetingCount: some View {
        Text(LF("Встреч: {0}", arguments: [String(entry.meetings.count)]))
            .font(AppTypography.controlStrong).foregroundStyle(Ink.secondaryText)
            .accessibilityIdentifier("contexts.count")
    }

    @ViewBuilder private func commonLabel(_ value: String, icon: String, destination: String, id: String) -> some View {
        if !value.isEmpty {
            if entry.meetings.contains(where: {
                ContextLibraryIndex.label(notes.context(for: $0.id), mode: destination) == value
            }) {
                link(value, icon: icon, destination: destination, key: value, id: id)
            } else {
                Label(value, systemImage: icon).lineLimit(1).help(value)
            }
        }
    }

    private func seriesInfo(_ series: MeetingSeries) -> some View {
        let count = series.speakerCount == 0 ? L("Авто") : String(series.speakerCount)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 16) {
                commonLabel(series.project, icon: "rectangle.3.group", destination: "project", id: series.id)
                commonLabel(series.person, icon: "person", destination: "person", id: series.id)
                Text(LF("Участников по умолчанию · {0}", arguments: [count])).fixedSize()
            }
            if series.calendarKey != nil || series.voiceReference != nil {
                HStack(spacing: 16) {
                    if series.calendarKey != nil {
                        Label(L("Связано с календарём"), systemImage: "calendar")
                            .help(L("Связано с повторяющимся событием"))
                    }
                    if series.voiceReference != nil {
                        Label(L("Образец голоса"), systemImage: "waveform")
                            .accessibilityIdentifier("series.reference")
                    }
                }
            }
        }.font(AppTypography.control).foregroundStyle(Ink.secondaryText)
    }

    private func seriesMenu(_ series: MeetingSeries) -> some View {
        Menu {
            if series.voiceReference != nil {
                Button(L("Забыть образец голоса…")) { confirmation = .forget(series) }
                    .accessibilityIdentifier("series.forget." + series.id)
                Divider()
            }
            Button(L("Удалить серию"), role: .destructive) { confirmation = .delete(series) }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 16))
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityIdentifier("series.more").disabled(app.isTerminating)
            .accessibilityLabel(L("Действия с серией")).help(L("Действия с серией"))
    }

    private func confirm(_ action: SeriesAction) -> Alert {
        func perform(_ operation: () throws -> Void) {
            do { try operation(); failure = "" }
            catch { failure = L(error.localizedDescription); notes.reload() }
        }
        switch action {
        case .delete(let series):
            return Alert(title: Text(LF("Удалить серию «{0}»?", arguments: [series.name])),
                         message: Text(L("Встречи во всех папках сохранят свои проекты, людей и число участников. Отменить удаление серии нельзя.")),
                         primaryButton: .destructive(Text(L("Удалить"))) { perform { try app.deleteMeetingSeries(series) } },
                         secondaryButton: .cancel(Text(L("Отмена"))))
        case .forget(let series):
            return Alert(title: Text(LF("Забыть образец голоса для серии «{0}»?", arguments: [series.name])),
                         message: Text(L("After удалит ссылку для всей серии. Записи и подписанные реплики сохранятся.")),
                         primaryButton: .destructive(Text(L("Забыть"))) { perform { try app.forgetVoice(series) } },
                         secondaryButton: .cancel(Text(L("Отмена"))))
        }
    }

    private var history: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entry.meetings) { meeting in
                        meetingRow(meeting).id(meeting.id)
                    }
                }
            }
            .onChange(of: reveal, initial: true) { _, id in
                guard let id, entry.meetings.contains(where: { $0.id == id }) else { return }
                proxy.scrollTo(id, anchor: .top)
                reveal = nil
            }
        }
    }

    private func meetingRow(_ meeting: Meeting) -> some View {
        let plan = app.speakerPlan(for: meeting.id)
        let date = Date(timeIntervalSince1970: meeting.createdAt)
        let open = expanded == meeting.id
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(date.formatted(.dateTime.day().month(.abbreviated).locale(UILocale())))
                        .font(AppTypography.controlStrong)
                    Text(date.formatted(.dateTime.hour().minute().locale(UILocale())))
                        .font(AppTypography.caption).foregroundStyle(Ink.secondaryText)
                    if !Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) {
                        Text(date.formatted(.dateTime.year().locale(UILocale())))
                            .font(AppTypography.caption).foregroundStyle(Ink.secondaryText)
                    }
                }.fixedSize().frame(minWidth: 62, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    Button { app.openMeeting(meeting.id) } label: {
                        Text(meeting.title).font(AppTypography.bodyStrong).lineLimit(2).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(meeting.title).accessibilityIdentifier("contexts.open." + meeting.id)
                    links(plan: plan, id: meeting.id)
                    Button { expanded = open ? nil : meeting.id } label: {
                        Label(L("Конспект и заметки"), systemImage: open ? "chevron.down" : "chevron.right")
                    }.buttonStyle(.plain).foregroundStyle(Ink.secondaryText)
                        .font(AppTypography.control).accessibilityIdentifier("contexts.details." + meeting.id)
                }
                ContextSpeakersButton(meeting: meeting, panel: $speakerPanel).fixedSize()
                Button { editContext(meeting) } label: {
                    Image(systemName: "pencil").frame(width: 24, height: 30)
                }.accessibilityIdentifier("contexts.edit." + meeting.id)
                    .accessibilityLabel(L("Изменить связь…")).help(L("Изменить проект, человека и шаблон встречи"))
                    .buttonStyle(.borderless).disabled(app.isTerminating)
            }
            if open {
                ContextMeetingDetails(meeting: meeting, mode: mode, key: entry.id, notes: notes)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("contexts.body." + meeting.id)
            }
            Divider().padding(.top, 4)
        }.padding(.top, 14).padding(.trailing, 8)
    }

    @ViewBuilder private func links(plan: MeetingSpeakerPlan, id: String) -> some View {
        let project = mode != "project" && !plan.context.project.isEmpty && plan.context.project != entry.series?.project
        let person = mode != "person" && !plan.context.person.isEmpty && plan.context.person != entry.series?.person
        if project || person || (mode != "series" && plan.series != nil) {
            HStack(spacing: 14) {
                if project {
                    link(plan.context.project, icon: "rectangle.3.group", destination: "project", key: plan.context.project, id: id)
                }
                if person {
                    link(plan.context.person, icon: "person", destination: "person", key: plan.context.person, id: id)
                }
                if mode != "series", let series = plan.series {
                    link(series.name, icon: "repeat", destination: "series", key: series.id, id: id)
                }
            }.font(AppTypography.caption)
        }
        if let count = plan.context.speakerCount, plan.series != nil {
            Label(LF("Участников на встрече · {0}", arguments: [count == 0 ? L("Авто") : String(count)]), systemImage: "person.2")
                .foregroundStyle(Ink.secondaryText).font(AppTypography.caption).help(L("Участников, включая вас"))
        }
        if plan.series?.voiceReference?.meetingID == id {
            Label(L("Образец голоса"), systemImage: "waveform").foregroundStyle(Ink.green).font(AppTypography.caption)
        }
    }

    private func link(_ label: String, icon: String, destination: String, key: String, id: String) -> some View {
        Button { navigate(destination, key) } label: {
            Label(label, systemImage: icon).lineLimit(1)
        }.buttonStyle(.plain).foregroundStyle(Ink.accent).help(label)
            .accessibilityIdentifier("contexts." + destination + "." + id)
    }
}

/// Read just the open meeting. A new selection creates a new cancellable scope.
private struct ContextMeetingDetails: View {
    @EnvironmentObject private var app: AppStore
    let meeting: Meeting
    let mode: String
    let key: String
    @ObservedObject var notes: NotesStore
    @StateObject private var briefs = ContextBriefStore()

    var body: some View {
        let request = ContextBriefRequest(folderID: app.folderSelection, mode: mode, label: key, meetings: [meeting])
        let summary = briefs.summaries[meeting.id]
        let actions = summary?.items.filter { ["decision", "question"].contains($0.kind) || ($0.kind == "action" && !meeting.completedTasks.contains($0.id)) } ?? []
        let own = notes.notes(for: meeting.id).filter { $0.kind != "task" || !$0.completed }
        VStack(alignment: .leading, spacing: 12) {
            if let overview = summary?.overview, !overview.isEmpty {
                Text(overview).font(AppTypography.body).lineSpacing(4).textSelection(.enabled)
                    .accessibilityIdentifier("contexts.overview." + meeting.id)
            }
            ForEach(actions.prefix(12)) { item in
                Button { app.openMeeting(meeting.id, tab: item.segmentIDs.isEmpty ? "summary" : "transcript", segmentID: item.segmentIDs.first) } label: {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: item.kind == "question" ? "questionmark.bubble" : item.kind == "action" ? "list.bullet.rectangle" : "checkmark.seal").foregroundStyle(Ink.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.text).font(AppTypography.body).multilineTextAlignment(.leading)
                            if !item.owner.isEmpty || !item.due.isEmpty {
                                Text([item.owner, item.due].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(AppTypography.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "arrow.up.forward").font(AppTypography.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain)
            }
            if actions.count > 12 { Button(L("Все договорённости и вопросы")) { app.openMeeting(meeting.id) }.buttonStyle(.borderless) }
            if !own.isEmpty {
                Text(LF("Мои заметки · {0}", arguments: [String(own.count)])).font(AppTypography.controlStrong)
                ForEach(own) { note in
                    Button { app.openMeeting(meeting.id, tab: "notes"); notes.highlightedNoteID = note.id } label: {
                        Label(note.text, systemImage: "pencil").lineLimit(3).multilineTextAlignment(.leading)
                    }.buttonStyle(.borderless).accessibilityIdentifier("contexts.note." + note.id)
                }
            }
            if briefs.loading { ProgressView().controlSize(.small).accessibilityLabel(L("Загрузка конспекта")) }
            else if (summary?.overview ?? "").isEmpty && actions.isEmpty && own.isEmpty {
                Text(L("Конспект ещё не создан. Откройте встречу, чтобы добавить заметки."))
                    .font(AppTypography.control).foregroundStyle(.secondary)
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.soft, in: RoundedRectangle(cornerRadius: AppLayout.cardRadius))
            .task(id: request) { await briefs.load(root: app.root, request: request) }
            .onDisappear { briefs.cancel() }
    }
}
