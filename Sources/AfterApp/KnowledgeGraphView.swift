import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import Foundation
import SwiftUI

struct KnowledgeGraphNode: Identifiable, Decodable, Equatable, Sendable {
    enum Kind: String, Decodable, Sendable { case note, meeting }
    let id: String
    let materialID: String
    let title: String
    let kind: Kind
}

struct KnowledgeGraphEdge: Decodable, Hashable, Sendable {
    let sourceID: String
    let targetID: String
    let relation: String?
    let reason: String?
    var isAI: Bool { relation == "logical" || relation == "topic" }
}

extension Notification.Name {
    static let knowledgeLinksChanged = Self("AfterKnowledgeLinksChanged")
}

struct KnowledgeGraphView: View {
    @EnvironmentObject private var app: AppStore
    @ObservedObject var organizer: KnowledgeGraphAIController
    @State private var linksRevision = UUID()
    @State private var result: (request: Request, content: Result<RenderedGraph, Error>)?
    @State private var openError: String?
    let refreshToken: UUID

    private struct Request: Equatable {
        let root: URL
        let folderID: String?
        let refreshToken: UUID
        let inputs: MaterialInputs
        let linksRevision: UUID

        func matchesMaterials(in other: Request) -> Bool {
            root == other.root && folderID == other.folderID && refreshToken == other.refreshToken &&
                inputs == other.inputs
        }
    }

    private struct MaterialInputs: Equatable {
        struct Note: Equatable {
            let id: String
            let revision: Int
            let updatedAt: Double
            let folderID: String?
            let meetingID: String?
        }

        let notes: [Note]
        let meetings: [Meeting]
        let folders: [LibraryFolder]
        let contexts: [MeetingContext]
        let enabled: Bool
        let completedJobs: [String: Double]
    }
    struct Snapshot: Decodable, Sendable {
        let nodes: [KnowledgeGraphNode]
        let edges: [KnowledgeGraphEdge]
        let total: Int
        let lastAIOperationID: String?
    }
    private struct RenderedGraph: Sendable {
        let snapshot: Snapshot
        let layout: KnowledgeGraphLayout.Result
    }
    // RustBridge's synchronous reads cannot be interrupted after they start.
    // Queued requests check cancellation before doing any library work.
    private actor Reader {
        func render(root: URL, folderID: String?) throws -> RenderedGraph {
            try Task.checkCancellation()
            let arguments: [String: Any] = folderID.map { ["folderID": $0] } ?? [:]
            let snapshot = try RustBridge.shared.get().request(root: root, command: "kb-graph", arguments: arguments, as: Snapshot.self)
            try Task.checkCancellation()
            let layout = KnowledgeGraphLayout.make(nodeIDs: snapshot.nodes.map(\.id), edges: snapshot.edges.map {
                KnowledgeGraphLayout.Edge(source: $0.sourceID, target: $0.targetID)
            })
            return RenderedGraph(snapshot: snapshot, layout: layout)
        }
    }
    private static let reader = Reader()

    private var request: Request {
        let workspace = app.notes.workspace
        // A replaced transcript or summary can invalidate a source reference
        // even when its meeting metadata did not change.
        let completedJobs = Dictionary(app.jobs.jobs.compactMap { job -> (String, Double)? in
            guard !job.active, let meetingID = job.config.meetingID,
                  ["transcribe", "diarize", "summarize", "finalize"].contains(job.kind),
                  app.folderSelection == nil || app.folderID(for: meetingID) == app.folderSelection else { return nil }
            return (job.id, job.updatedAt)
        }, uniquingKeysWith: max)
        let notes = workspace.notes.compactMap { note -> MaterialInputs.Note? in
            guard note.kind == "note", note.trashedAt == nil else { return nil }
            return .init(id: note.id, revision: note.revision, updatedAt: note.updatedAt,
                         folderID: note.folderID, meetingID: note.meetingID)
        }
        let inputs = MaterialInputs(notes: notes, meetings: app.meetings,
                                    folders: workspace.folders, contexts: workspace.contexts,
                                    enabled: app.settings.features.knowledgeBase, completedJobs: completedJobs)
        return Request(root: app.root, folderID: app.folderSelection, refreshToken: refreshToken,
                       inputs: inputs, linksRevision: linksRevision)
    }

    var body: some View {
        let current = request
        let eligible = result?.request.matchesMaterials(in: current) == true
        let refreshing = !eligible || result?.request.linksRevision != current.linksRevision
        let snapshot = eligible ? result.flatMap { (try? $0.content.get())?.snapshot } : nil
        Group {
            if let result, result.request.root == current.root, result.request.folderID == current.folderID {
                switch result.content {
                case .success(let graph):
                    graphContent(graph)
                        .opacity(eligible ? 1 : 0)
                        .accessibilityHidden(!eligible)
                        .disabled(refreshing)
                        .allowsHitTesting(!refreshing)
                        .overlay {
                            if !eligible { progress }
                        }
                case .failure(let error) where !refreshing:
                    VStack(spacing: 10) {
                        Text(L("Не удалось загрузить граф")).font(AppTypography.heading)
                        Text(L(error.localizedDescription)).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(L("Обновить")) { linksRevision = UUID() }.buttonStyle(AfterSoftButtonStyle())
                    }.accessibilityIdentifier("knowledge.graph.error")
                case .failure: progress
                }
            } else {
                progress
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            graphActions(snapshot, refreshing: refreshing)
                .padding(12)
        }
        .overlay(alignment: .topLeading) {
            graphStatus(refreshing: snapshot != nil && refreshing)
                .padding(12)
                .allowsHitTesting(false)
        }
        .sheet(isPresented: $organizer.isPresented) {
            KnowledgeGraphAISheet(organizer: organizer)
        }
        .task(id: current) { await load(current) }
        .onReceive(NotificationCenter.default.publisher(for: .knowledgeLinksChanged)) { event in
            if event.object as? URL == app.root { linksRevision = UUID() }
        }
    }

    private func graphActions(_ snapshot: Snapshot?, refreshing: Bool) -> some View {
        let profile = app.activeSettings
        let hasLocalModel = profile.mode == "local" && ["managed", "ollama", "lmstudio"].contains(profile.localProvider) &&
            !profile.localModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 10) {
            if let operationID = snapshot?.lastAIOperationID {
                Button { organizer.undo(operationID) } label: {
                    Label(L("Отменить правку"), systemImage: "arrow.uturn.backward")
                        .labelStyle(.iconOnly)
                        .frame(width: 30, height: 32)
                }
                .buttonStyle(.borderless)
                .help(L("Отменить последнее изменение связей"))
                .disabled(refreshing || !organizer.canStart)
                .accessibilityIdentifier("knowledge.graph.ai.undo")
            }
            Toggle(L("Автосвязи"), isOn: Binding(get: { organizer.automaticEnabled }, set: organizer.setAutomatic))
                .toggleStyle(.switch).controlSize(.small)
                .help(L("Автоматически добавлять связи в этой области."))
                .disabled(!organizer.automaticEnabled && !hasLocalModel)
                .accessibilityIdentifier("knowledge.graph.ai.automatic")
                .padding(.leading, 5)
            if hasLocalModel {
                Button { organizer.start() } label: {
                    Label(L("Предложить связи"), systemImage: "sparkle")
                }.buttonStyle(AfterSoftButtonStyle(.primary))
                    .disabled(refreshing || !organizer.canStart || (snapshot?.nodes.count ?? 0) < 2)
                    .accessibilityIdentifier("knowledge.graph.ai.build")
            } else {
                Button { openModelSettings() } label: {
                    Label(L("Настроить модель"), systemImage: "gearshape")
                }.buttonStyle(AfterSoftButtonStyle())
                    .accessibilityIdentifier("knowledge.graph.ai.configure")
            }
        }
        .font(AppTypography.control)
        .fixedSize()
        .padding(5)
        .appFloatingControls()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("knowledge.graph.ai.toolbar")
    }

    @ViewBuilder private func graphStatus(refreshing: Bool) -> some View {
        let updatingLinks = organizer.activity == .automatic || (organizer.activity == .applying && !organizer.isPresented)
        let error = openError ?? (organizer.isPresented ? nil : organizer.error)
        if refreshing || updatingLinks || error != nil {
            Group {
                if refreshing {
                    progress
                } else if updatingLinks {
                    ProgressView(L("Обновляю связи…")).controlSize(.small)
                } else if let error {
                    Text(error).foregroundStyle(Ink.warning)
                        .frame(maxWidth: 280, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(openError == nil ? "knowledge.graph.ai.error.inline" : "knowledge.graph.open-error")
                }
            }
            .font(AppTypography.control)
            .padding(9)
            .appFloatingControls()
        }
    }

    private func openModelSettings() {
        if let folderID = app.folderSelection {
            NotificationCenter.default.post(name: Notification.Name("PosleEditFolder"), object: folderID, userInfo: ["section": "model"])
        } else {
            app.openSettings("ai")
        }
    }

    private var progress: some View {
        ProgressView(L("Загружаю граф…")).controlSize(.small)
            .accessibilityIdentifier("knowledge.graph.loading")
    }

    @ViewBuilder private func graphContent(_ graph: RenderedGraph) -> some View {
        let snapshot = graph.snapshot
        if snapshot.nodes.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(AppTypography.pageTitle).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(L("Граф пока пуст")).font(AppTypography.heading)
            }.accessibilityIdentifier("knowledge.graph.empty")
        } else {
            let shown = String(snapshot.nodes.count)
            let truncated = snapshot.total > snapshot.nodes.count
            let count = truncated
                ? LF("Показано материалов: {0} из {1}", arguments: [shown, String(snapshot.total)])
                : LF("Материалов: {0}", arguments: [shown])
            let links = LF("Связей: {0}", arguments: [String(snapshot.edges.count)])
            let summary = [count, links, organizer.notice].compactMap { $0 }.joined(separator: " · ")
            VStack(spacing: 0) {
                KnowledgeGraphCanvas(nodes: snapshot.nodes, edges: snapshot.edges, layout: graph.layout, open: open)
                    .id(app.folderSelection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.accessibilityElement(children: .contain)
                .accessibilityLabel(Text(L("Граф") + ". " + summary))
                .accessibilityHint(Text(truncated ? L("Выберите папку, чтобы увидеть больше её материалов.") : ""))
                .accessibilityIdentifier("knowledge.graph")
        }
    }

    private func load(_ current: Request) async {
        openError = nil
        do {
            try await Task.sleep(for: .milliseconds(100))
            let loaded = try await Self.reader.render(root: current.root, folderID: current.folderID)
            guard !Task.isCancelled, current == request else { return }
            result = (current, .success(loaded))
        } catch {
            guard !Task.isCancelled, current == request else { return }
            result = (current, .failure(error))
        }
    }

    private func open(_ node: KnowledgeGraphNode) {
        guard result?.request == request else { return }
        do {
            switch node.kind {
            case .note: try app.openKnowledgeNote(node.materialID)
            case .meeting: try app.openKnowledgeMeeting(node.materialID)
            }
        } catch {
            openError = error.localizedDescription
        }
    }
}
