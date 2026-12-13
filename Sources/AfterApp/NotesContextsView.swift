import AfterCore
import AfterLocalization
import SwiftUI

/// The three tabs share one meeting history. The directory uses human-readable
/// labels for people and projects, and stable identifiers for recurring series.
struct NotesContextsView: View {
    @EnvironmentObject private var app: AppStore
    @ObservedObject var notes: NotesStore
    @State private var browse = ContextBrowserSelection()
    @State private var query = ""
    @State private var linking = false
    @State private var editing: Meeting?
    @State private var seriesDraft: MeetingSeries?
    @State private var attaching: MeetingSeries?
    @State private var speakerPanel: ContextSpeakerPanel?
    @State private var reveal: String?

    private var mode: String { browse.mode }
    private var folder: LibraryFolder? { notes.folder(app.folderSelection) }

    var body: some View {
        let meetings = app.noteMeetings
        let index = ContextLibraryIndex(meetings: meetings, contexts: notes.workspace.contexts,
                                        mode: mode, series: notes.workspace.meetingSeries)
        let matches = index.matching(query)
        let current = matches.first { $0.id == browse.choices[mode] } ?? matches.first
        GeometryReader { area in
            let wide = area.size.width >= 810
            VStack(alignment: .leading, spacing: 18) {
                header
                if index.entries.isEmpty {
                    empty(hasMeetings: !meetings.isEmpty)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                                      : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                    layout {
                        directory(index, matches: matches, current: current, wide: wide)
                            .frame(width: wide ? min(260, area.size.width * 0.245) : nil)
                        if wide { Divider() }
                        if let current {
                            ContextHistory(notes: notes, entry: current, mode: mode, wide: wide,
                                scoped: folder != nil, canLink: meetings.contains { notes.context(for: $0.id).seriesID == nil },
                                reveal: $reveal, speakerPanel: $speakerPanel, navigate: navigate, editContext: { editing = $0 },
                                editSeries: { seriesDraft = $0 }, attach: { attaching = $0 })
                                .id(HistoryScope(folderID: app.folderSelection, mode: mode, selection: current.id))
                        } else {
                            Text(L("Ничего не найдено")).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
            .padding(AppLayout.contentInset)
            .frame(maxWidth: 1190, maxHeight: .infinity, alignment: .top)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            if let target = notes.contextSelection {
                browse = ContextBrowserSelection(folderID: app.folderSelection)
                navigate(notes.contextMode, target)
                notes.contextSelection = nil
            } else if notes.contextBrowser.folderID == app.folderSelection {
                browse = notes.contextBrowser
            } else {
                browse = ContextBrowserSelection(folderID: app.folderSelection)
            }
        }
        .task { await notes.refresh() }
        .onChange(of: browse) { _, value in notes.contextBrowser = value }
        .onChange(of: app.folderSelection) { _, folderID in
            query = ""; reveal = nil
            browse = ContextBrowserSelection(folderID: folderID, mode: mode)
        }
        .sheet(isPresented: $linking) {
            ContextAssignmentSheet(notes: notes, mode: mode, suggestedLabel: current?.title ?? "") {
                navigate(mode, $0)
            }.environmentObject(app)
        }
        .sheet(item: $editing) { meeting in
            MeetingContextEditor(notes: notes, meeting: meeting).environmentObject(app).appControlDefaults()
        }
        .sheet(item: $speakerPanel) { target in
            if target.review {
                SpeakerReviewView(meetingID: target.id, meetingTitle: target.meeting.title)
                    .environmentObject(app).onDisappear { target.restore(in: app) }
            } else {
                MeetingPlanSheet(meeting: target.meeting).environmentObject(app)
            }
        }
        .sheet(item: $seriesDraft) { series in
            SeriesSheet(original: series) { navigate("series", $0) }.environmentObject(app)
        }
        .sheet(item: $attaching) { series in
            SeriesAssignmentSheet(series: series) { meetingID in
                navigate("series", series.id)
                reveal = meetingID
            }.environmentObject(app)
        }
        .overlay(alignment: .bottomTrailing) { NotesMessage(notes: notes).padding(12).frame(maxWidth: 440) }
    }

    private struct HistoryScope: Hashable {
        let folderID: String?
        let mode: String
        let selection: String
    }

    private func navigate(_ destination: String, _ key: String) {
        reveal = nil
        query = ""
        browse.select(key, in: destination)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) {
                Text(L("Проекты и люди")).font(AppTypography.pageTitle).fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                tabs
            }
            VStack(alignment: .leading, spacing: 8) {
                AppPageHeader(title: L("Проекты и люди"))
                tabs
            }
        }
    }

    private var tabs: some View {
        AppTabBar(label: L("Проекты, люди или серии"), selection: Binding(get: { mode }, set: {
            query = ""; reveal = nil; browse.mode = $0
        }), tabs: [AppTab(L("Проекты"), value: "project"), AppTab(L("Люди"), value: "person"),
                   AppTab(L("Серии"), value: "series")], identifier: "contexts.mode")
    }

    @ViewBuilder private func directory(_ index: ContextLibraryIndex, matches: [ContextLibraryIndex.Entry],
                                        current: ContextLibraryIndex.Entry?, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let folder {
                Label(LF("В папке «{0}»", arguments: [folder.name]), systemImage: "folder")
                    .foregroundStyle(Ink.secondaryText).font(AppTypography.caption).lineLimit(1).help(folder.name)
            }
            if wide {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("Фильтр"), text: $query).textFieldStyle(.plain)
                        .accessibilityIdentifier("contexts.filter")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(L("Очистить"))
                            .accessibilityIdentifier("contexts.clear")
                    }
                }.afterSearchFieldSurface()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(matches) { row in
                                directoryRow(row, selected: current?.id == row.id).id(row.id)
                            }
                        }
                    }
                    .onChange(of: current?.id, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
                addButton
            } else {
                HStack(spacing: 12) {
                    AfterCompactPicker(mode == "series" ? L("Серия") : mode == "project" ? L("Выбрать проект") : L("Выбрать человека"),
                        selection: Binding(get: { current?.id ?? index.entries.first?.id ?? "" },
                                           set: { navigate(mode, $0) }),
                        options: index.entries.map { .init(title: $0.pickerTitle, value: $0.id) },
                        showsLabel: false, maxWidth: 270, searchable: true, identifier: "contexts.selection")
                    Spacer(minLength: 0)
                    addButton
                }.onAppear { query = "" }
            }
        }
    }

    private func directoryRow(_ row: ContextLibraryIndex.Entry, selected: Bool) -> some View {
        Button {
            reveal = nil
            browse.choices[mode] = row.id
        } label: {
            HStack(spacing: 9) {
                Image(systemName: mode == "series" ? "repeat" : mode == "person" ? "person" : "rectangle.3.group")
                    .frame(width: 17).foregroundStyle(selected ? Ink.accent : Ink.secondaryText)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title).font(selected ? AppTypography.controlStrong : AppTypography.control).lineLimit(2)
                    if !row.subtitle.isEmpty {
                        Text(row.subtitle).foregroundStyle(.secondary).font(AppTypography.caption).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Text(String(row.meetings.count)).monospacedDigit().foregroundStyle(.secondary).font(AppTypography.caption)
            }.padding(.horizontal, 10).padding(.vertical, 9)
                .background(selected ? Ink.accent.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).multilineTextAlignment(.leading).help(row.pickerTitle)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(LF("Встреч: {0}", arguments: [String(row.meetings.count)]))
            .accessibilityIdentifier("contexts.entry." + row.id)
    }

    @ViewBuilder private var addButton: some View {
        if mode == "series" {
            Button { seriesDraft = MeetingSeries(name: "", speakerCount: 2) } label: {
                Label(L("Новая серия"), systemImage: "plus")
            }.accessibilityIdentifier("series.create").disabled(app.isTerminating)
        } else {
            Button { linking = true } label: {
                Label(L("Связать встречу…"), systemImage: "plus")
            }.accessibilityIdentifier("contexts.add").disabled(app.isTerminating)
        }
    }

    private func empty(hasMeetings: Bool) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                if mode == "series" {
                    NotesEmpty(title: L("Серий пока нет"),
                        text: L("Например, для уроков с преподавателем укажите двух участников, включая себя."), icon: "repeat")
                    addButton
                } else {
                    NotesEmpty(title: mode == "project" ? L("Проектов пока нет") : L("Людей пока нет"),
                        text: hasMeetings ? L("Свяжите встречу с проектом или человеком, чтобы собрать её заметки и договорённости здесь.")
                            : LF("Сначала добавьте встречу{0}.", arguments: [folder == nil ? "" : L(" в эту папку")]),
                        icon: mode == "project" ? "rectangle.3.group" : "person.2")
                    if hasMeetings { addButton }
                    else {
                        Button(L("Открыть встречи")) { app.librarySection = "meetings" }
                            .accessibilityIdentifier("contexts.openMeetings")
                    }
                }
            }.frame(maxWidth: .infinity).padding(.vertical, 24)
        }
    }
}
