import AfterLocalization
import Foundation
import AfterCore
import SwiftUI

/// Mixed-source groups are suggestions. The core checks each content version
/// and current scope before publication and again before navigation.
struct KnowledgeMixedTopicsView: View {
    @EnvironmentObject private var app: AppStore
    var refreshToken = UUID()
    @StateObject private var controller = KnowledgeMixedTopicsController()
    @State private var offset = 0
    @State private var expandedTopicID: String?
    private var paused: Bool { app.isRecording || app.startingRecording || app.stoppingRecording }
    private func load(reset: Bool = false) {
        if reset { offset = 0 }
        expandedTopicID = nil
        controller.load(store: app, offset: offset)
    }
    private func metadata(_ source: MixedTopicSource) -> String {
        if let id = source.meetingID, let meeting = app.meetings.first(where: { $0.id == id }) {
            return KnowledgeMaterialPresentation.metadata(meeting)
        }
        if let id = source.noteID, let note = app.notes.workspace.notes.first(where: { $0.id == id }) {
            return KnowledgeMaterialPresentation.metadata(note)
        }
        return source.kind == "meeting" ? L("Встреча") : L("Заметка")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Встречи и заметки"))
                .font(AppTypography.heading)
                .accessibilityAddTraits(.isHeader)
            if paused {
                status(L("Построение тем приостановлено на время записи."))
            } else if controller.busy {
                ProgressView(L("Ищу связанные встречи…"))
                    .controlSize(.small)
                    .font(AppTypography.caption)
                    .foregroundStyle(Ink.secondaryText)
            }
            if !paused, let error = controller.error {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(error).font(AppTypography.caption).foregroundStyle(Ink.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("Повторить")) { load() }.buttonStyle(.borderless)
                        .font(AppTypography.caption)
                }.accessibilityIdentifier("knowledge.mixed.error")
            }
            if !paused, let result = controller.result {
                if result.topics.isEmpty {
                    status(L("Пока нет общих тем для встреч и заметок."))
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(result.topics) { topic in
                            candidate(topic)
                            if topic.id != result.topics.last?.id { Divider() }
                        }
                    }
                }
                if result.partial {
                    status(LF("Рассмотрено материалов: {0} из {1}. Предложения могут быть неполными.",
                              arguments: [String(result.examined), String(result.total)]))
                }
                pager(result)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("knowledge.mixed.suggestions")
        .onAppear { load() }.onDisappear { controller.stop(root: app.root) }
        .onChange(of: refreshToken) { _, _ in load(reset: true) }
        .onChange(of: paused) { _, _ in load() }
        .onChange(of: app.folderSelection) { _, _ in load(reset: true) }
        .onChange(of: app.notes.workspace.notes) { _, _ in load(reset: true) }
        .onChange(of: app.notes.workspace.folders) { _, _ in load(reset: true) }
        .onChange(of: app.notes.workspace.contexts) { _, _ in load(reset: true) }
        .onChange(of: app.meetings) { _, _ in load(reset: true) }
        .onChange(of: app.settings.features) { _, _ in load(reset: true) }
    }

    private func candidate(_ topic: MixedTopic) -> some View {
        let isExpanded = expandedTopicID == topic.id
        let title = KnowledgeMaterialPresentation.suggestionTitle(terms: topic.terms)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                controller.cancelOpening()
                expandedTopicID = isExpanded ? nil : topic.id
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "link").frame(width: 20)
                        .foregroundStyle(isExpanded ? Ink.accent : Ink.secondaryText)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(AppTypography.controlStrong).lineLimit(2)
                        status(sourceCounts(topic))
                    }.multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(AppTypography.caption).foregroundStyle(Ink.secondaryText)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(isExpanded ? Ink.soft : Color.clear, in: RoundedRectangle(cornerRadius: AppLayout.controlRadius))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help(title)
                .accessibilityHint(isExpanded ? L("Свернуть") : L("Показать"))
                .accessibilityIdentifier("knowledge.mixed.topic.\(topic.id)")
            if isExpanded {
                candidateDetails(topic)
                    .padding(.leading, 32)
                    .padding(.trailing, 10)
                    .padding(.vertical, 10)
            }
        }
    }

    private func candidateDetails(_ topic: MixedTopic) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            DisclosureGroup(L("Почему связаны")) {
                VStack(alignment: .leading, spacing: 4) {
                    status(topic.method == "semantic" ? L("Предложено по смыслу") :
                           (topic.method == "hybrid" ? L("Предложено по смыслу и общим словам") : L("Предложено по общим словам")))
                    if !topic.terms.isEmpty {
                        status(LF("Общие слова: {0}", arguments: [topic.terms.joined(separator: ", ")]))
                    }
                }.padding(.top, 4)
            }.font(AppTypography.caption).foregroundStyle(Ink.secondaryText)
                .accessibilityIdentifier("knowledge.mixed.why.\(topic.id)")
            ForEach(topic.sources) { source in
                Button { controller.open(source, store: app) } label: {
                    KnowledgeMaterialRow(title: source.title, metadata: metadata(source), meeting: source.kind == "meeting")
                }.buttonStyle(.plain).disabled(controller.opening)
                    .accessibilityIdentifier("knowledge.mixed.source.\(source.id)")
            }
        }
    }

    private func sourceCounts(_ topic: MixedTopic) -> String {
        let meetings = topic.sources.lazy.filter { $0.kind == "meeting" }.count
        let notes = topic.sources.lazy.filter { $0.kind == "note" }.count
        let meetingCount = meetings == 0 ? nil : LF("Встреч: {0}", arguments: [String(meetings)])
        let noteCount = notes == 0 ? nil : LF("Заметок: {0}", arguments: [String(notes)])
        return [meetingCount, noteCount].compactMap { $0 }.joined(separator: " · ")
    }

    private func status(_ text: String) -> some View {
        Text(text).font(AppTypography.caption).foregroundStyle(Ink.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func pager(_ result: MixedTopicResult) -> some View {
        if result.offset > 0 || result.nextOffset != nil {
            HStack(spacing: 12) {
                if result.offset > 0 {
                    Button(L("Назад")) { offset = max(0, result.offset - 40); load() }
                        .accessibilityIdentifier("knowledge.mixed.previous")
                }
                if let next = result.nextOffset {
                    Button(L("Следующая страница")) { offset = next; load() }
                        .accessibilityIdentifier("knowledge.mixed.next")
                }
            }.buttonStyle(.borderless).font(AppTypography.caption)
        }
    }
}
