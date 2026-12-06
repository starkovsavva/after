import AfterPlatform
import AfterPlatformMacOS
import AfterLocalization
import Combine
import Foundation
import AfterCore
import SwiftUI

private struct KnowledgeTopicSource: Decodable, Identifiable, Hashable {
    let noteID: String
    let revision: UInt64
    var id: String { noteID }
}
private struct KnowledgeTopic: Decodable, Identifiable {
    let id: String
    let terms: [String]
    let sources: [KnowledgeTopicSource]
    let method: String
}
private struct KnowledgeCollection: Decodable, Identifiable {
    let id: String
    let name: String
    let nameRedacted: Bool
    let pinned: Bool
    let hidden: Bool
    let revision: UInt64
    let sources: [KnowledgeTopicSource]
}
private struct KnowledgeTopicResult: Decodable {
    let workspaceRevision: UInt64
    let kbRevision: UInt64
    let topics: [KnowledgeTopic]
    let collections: [KnowledgeCollection]
    let examined: Int
    let total: Int
    let topicTotal: Int
    let offset: Int
    let nextOffset: Int?
    let partial: Bool
    let noteLimitReached: Bool
    let topicLimitReached: Bool
    let approximate: Bool
    let method: String
    let semanticIndexed: Int
    let semanticEligible: Int
}
private struct KnowledgeTopicRevision: Decodable {
    let workspaceRevision: UInt64
    let kbRevision: UInt64
}
private struct KnowledgeCollectionChange: Decodable {
    let collectionID: String
}

@MainActor
private final class KnowledgeTopicsController: ObservableObject {
    @Published private(set) var result: KnowledgeTopicResult?
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var topicRequestID: String?
    private var mutationTask: Task<Void, Never>?
    private static func request(root: URL, command: String, arguments: [String: Any]) async throws -> Data {
        let input = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        return try await Task.detached(priority: .utility) {
            guard let object = try JSONSerialization.jsonObject(with: input) as? [String: Any] else {
                throw AppError.message(L("Не удалось подготовить запрос."))
            }
            return try RustBridge.shared.get().request(root: root, command: command, arguments: object)
        }.value
    }
    func load(root: URL, folderID: String?, offset: Int) {
        cancelTopic(root:root)
        generation = UUID(); let current = generation
        let requestID = UUID().uuidString.lowercased(); topicRequestID = requestID
        busy = true; error = nil; result = nil
        task = Task {
            do {
                // Allow consecutive edits to settle before starting a bounded
                // local rebuild; a changed revision discards an older result.
                try await Task.sleep(for: .milliseconds(200))
                let initial = try await Self.request(root: root, command: "kb-snapshot", arguments: [:])
                try Task.checkCancellation()
                let version = try JSONDecoder().decode(KnowledgeTopicRevision.self, from: initial)
                var input: [String: Any] = ["expectedWorkspaceRevision":version.workspaceRevision,
                                            "expectedKBRevision":version.kbRevision, "offset":offset, "requestID":requestID]
                if let folderID { input["folderID"] = folderID }
                let data = try await Self.request(root: root, command: "kb-topics", arguments: input)
                let topics = try JSONDecoder().decode(KnowledgeTopicResult.self, from: data)
                guard current == generation, !Task.isCancelled else { return }
                result = topics; busy = false; task = nil; topicRequestID = nil
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                busy = false; task = nil; topicRequestID = nil; self.error = error.localizedDescription
            }
        }
    }
    func change(root: URL, arguments: [String: Any], completed: @escaping (Result<KnowledgeCollectionChange, Error>) -> Void) {
        guard !busy, mutationTask == nil, let result else {
            completed(.failure(AppError.message(L("Подборки обновляются. Подождите немного и повторите сохранение."))))
            return
        }
        busy = true; error = nil
        var input = arguments
        input["operationID"] = UUID().uuidString.lowercased()
        input["expectedWorkspaceRevision"] = result.workspaceRevision
        input["expectedKBRevision"] = result.kbRevision
        mutationTask = Task {
            do {
                let data = try await Self.request(root: root, command: "kb-collection-change", arguments: input)
                let change = try JSONDecoder().decode(KnowledgeCollectionChange.self, from: data)
                mutationTask = nil; busy = false; completed(.success(change))
            } catch {
                mutationTask = nil; busy = false; self.error = error.localizedDescription; completed(.failure(error))
            }
        }
    }
    private func cancelTopic(root: URL) {
        let requestID = topicRequestID
        task?.cancel(); task = nil; topicRequestID = nil
        if let requestID {
            Task.detached(priority:.utility) {
                _ = try? RustBridge.shared.get().request(root:root, command:"kb-topics-cancel", arguments:["requestID":requestID])
            }
        }
    }
    func stop(root: URL) {
        generation = UUID(); cancelTopic(root:root); busy = false
    }
}

struct KnowledgeBaseView: View {
    @EnvironmentObject private var app: AppStore
    @StateObject private var controller = KnowledgeTopicsController()
    @State private var selectedCollectionID: String?
    @State private var showingSuggestions = false
    @State private var expandedTopicID: String?
    @State private var navigationError: String?
    @State private var topicOffset = 0
    @State private var refreshToken = UUID()
    @State private var creatingCollection = false
    @State private var newCollectionName = ""
    @State private var showingRebuild = false
    @State private var showHiddenCollections = false
    @State private var renameCollection: KnowledgeCollection?
    @State private var addingCollection: KnowledgeCollection?
    @State private var collectionName = ""
    @State private var showingRenameCollection = false
    @State private var notesByID: [String: CapturedNote] = [:]
    private func available(_ note: CapturedNote) -> Bool {
        app.knowledgeMaterialIsVisible(note)
    }
    private func note(_ source: KnowledgeTopicSource) -> CapturedNote? {
        guard let note=notesByID[source.noteID], note.revision >= 0 && UInt64(note.revision) == source.revision && available(note) else { return nil }
        return note
    }
    private func indexNotes() {
        guard app.knowledgeSection == "collections" else {
            if !notesByID.isEmpty { notesByID.removeAll() }
            return
        }
        notesByID = Dictionary(app.notes.workspace.notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private var captureActive: Bool { app.isRecording || app.startingRecording || app.stoppingRecording }
    private func reload() {
        navigationError = nil
        guard app.knowledgeSection == "collections", !captureActive else { controller.stop(root: app.root); return }
        controller.load(root: app.root, folderID: app.folderSelection, offset: topicOffset)
    }
    private func refreshPage() {
        app.notes.reload(); app.reloadLibrary(); indexNotes()
        topicOffset = 0; expandedTopicID = nil; refreshToken = UUID(); reload()
    }
    private func open(_ source: KnowledgeTopicSource) {
        guard app.notes.reload() else {
            navigationError = L("Заметка изменилась или стала недоступна. Обновите темы.")
            return
        }
        indexNotes()
        guard let current = note(source) else {
            navigationError = L("Заметка изменилась или стала недоступна. Обновите темы.")
            return
        }
        app.openCapturedNote(current)
    }
    private func change(_ arguments: [String: Any], selectCollection: Bool = false,
                        completed: ((Result<KnowledgeCollectionChange, Error>) -> Void)? = nil) {
        let startingCollection = selectedCollectionID
        let startingSuggestions = showingSuggestions
        let startingFolder = app.folderSelection
        controller.change(root: app.root, arguments: arguments) { result in
            if case .success(let change) = result {
                if selectCollection && app.librarySection == "knowledge" && app.knowledgeSection == "collections" &&
                    app.folderSelection == startingFolder && selectedCollectionID == startingCollection &&
                    showingSuggestions == startingSuggestions {
                    select(change.collectionID)
                }
                app.notes.reload()
                topicOffset = 0
                reload()
            }
            completed?(result)
        }
    }

    private func saveCollection(_ arguments: [String: Any], selectCollection: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            change(arguments, selectCollection: selectCollection) { result in
                continuation.resume(with: result.map { _ in () })
            }
        }
    }

    private func saveTopic(_ topic: KnowledgeTopic) {
        let title = KnowledgeMaterialPresentation.suggestionTitle(terms: topic.terms, notesOnly: true)
        change(["action":"create", "name":title,
                "sources":topic.sources.map { ["noteID":$0.noteID,"revision":$0.revision] }], selectCollection: true)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if app.knowledgeSection == "graph" {
                KnowledgeGraphView(organizer: app.knowledgeGraphAI, refreshToken: refreshToken)
                    .padding(.horizontal, AppLayout.contentInset).padding(.vertical, 16)
            } else if app.knowledgeSection == "collections" {
                collections
            } else {
                ScrollView {
                    KnowledgeMaterialsView()
                        .padding(AppLayout.contentInset).frame(maxWidth: .infinity, alignment: .topLeading)
                }.id(app.knowledgeSection).accessibilityIdentifier("knowledge.page-scroll")
            }
        }.background(Ink.paper)
            .sheet(isPresented: $showingRebuild) { KnowledgeRebuildSheet(store: app) }
            .sheet(isPresented: $creatingCollection) {
                KnowledgeCollectionPicker(excluded: [], capacity: 200, scopeFolderID: app.folderSelection,
                    title: L("Новая подборка"), name: $newCollectionName) { selected in
                    try await saveCollection(["action":"create", "name":newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines),
                            "sources":selected.map { ["noteID":$0.id,"revision":$0.revision] }], selectCollection: true)
                }.environmentObject(app)
            }
            .sheet(item:$addingCollection) { collection in
                KnowledgeCollectionPicker(excluded:Set(collection.sources.map(\.noteID)),
                    capacity:200-collection.sources.count, scopeFolderID: app.folderSelection) { selected in
                    try await saveCollection(["action":"add-sources","collectionID":collection.id,"expectedRevision":collection.revision,
                            "sources":selected.map { ["noteID":$0.id,"revision":$0.revision] }])
                }.environmentObject(app)
            }
            .alert(L("Переименовать подборку"), isPresented: $showingRenameCollection) {
                TextField(L("Название"), text: $collectionName)
                Button(L("Отмена"), role: .cancel) { renameCollection=nil }
                Button(L("Сохранить")) {
                    if let collection=renameCollection {
                        change(["action":"rename","collectionID":collection.id,"expectedRevision":collection.revision,"name":collectionName])
                    }
                    renameCollection=nil
                }
            }
            .onAppear {
                if app.knowledgeSection != "graph" { app.knowledgeSection = "materials" }
                indexNotes()
                reload()
            }
            .onDisappear { controller.stop(root: app.root) }
            .onChange(of: app.knowledgeSection) { _, _ in indexNotes(); reload() }
            .onChange(of: captureActive) { _, _ in reload() }
            .onChange(of: app.folderSelection) { _, _ in topicOffset=0; expandedTopicID = nil; reload() }
            .onChange(of: app.notes.workspace.notes) { _, _ in indexNotes(); topicOffset=0; reload() }
            .onChange(of: app.notes.workspace.folders) { _, _ in topicOffset=0; reload() }
            .onChange(of: app.notes.workspace.contexts) { _, _ in topicOffset=0; reload() }
            .onChange(of: app.settings.features) { _, _ in topicOffset=0; reload() }
            .onReceive(NotificationCenter.default.publisher(for: .knowledgeRebuildChanged)) { notification in
                if let changedRoot = notification.object as? URL,
                   changedRoot.standardizedFileURL.resolvingSymlinksInPath() == app.root.standardizedFileURL.resolvingSymlinksInPath() { refreshPage() }
            }
    }
    private func select(_ collectionID: String) {
        selectedCollectionID = collectionID
        showingSuggestions = false
        expandedTopicID = nil
        navigationError = nil
    }

    private func canEdit(_ collection: KnowledgeCollection) -> Bool {
        !collection.nameRedacted && collection.sources.allSatisfy { note($0) != nil }
    }

    private func collectionTitle(_ collection: KnowledgeCollection) -> String {
        canEdit(collection) ? collection.name : L("Подборка")
    }

    private var collections: some View {
        let result = captureActive ? nil : controller.result
        let scoped = (result?.collections ?? []).filter { $0.sources.contains { note($0) != nil } }
        let hasHidden = scoped.contains(where: \.hidden)
        let saved = scoped.filter { !$0.hidden || showHiddenCollections }
        let current = saved.first { $0.id == selectedCollectionID } ?? saved.first

        return HStack(spacing: 0) {
            collectionNavigator(saved, selectedID: current?.id, hasHidden: hasHidden)
                .frame(width: 224)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(Ink.soft)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if captureActive {
                        Text(L("Построение тем приостановлено на время записи."))
                            .font(AppTypography.control).foregroundStyle(.secondary)
                            .accessibilityIdentifier("knowledge.topics.paused")
                    } else {
                        if let message = navigationError ?? controller.error {
                            Label(message, systemImage: "exclamationmark.circle")
                                .font(AppTypography.control).foregroundStyle(Ink.warning).textSelection(.enabled)
                        }
                        if showingSuggestions {
                            suggestions(result)
                        } else if let current {
                            collectionDetail(current)
                        } else if controller.busy {
                            loadingCollections
                        } else if result != nil {
                            emptyCollections(hasHidden: hasHidden)
                        } else if controller.error != nil {
                            Button(L("Повторить")) { refreshPage() }
                                .buttonStyle(AfterSoftButtonStyle())
                        }
                    }
                }
                .frame(maxWidth: AppLayout.readableWidth, alignment: .leading)
                .padding(AppLayout.contentInset)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .id(showingSuggestions ? "suggestions" : current?.id ?? selectedCollectionID ?? "empty")
            .accessibilityIdentifier("knowledge.collection.detail-scroll")
        }
        .onChange(of: current?.id) { _, id in
            if !showingSuggestions, let id { selectedCollectionID = id }
        }
    }

    private func collectionNavigator(_ collections: [KnowledgeCollection], selectedID: String?, hasHidden: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                newCollectionName = L("Новая подборка")
                creatingCollection = true
            } label: {
                Label(L("Новая подборка"), systemImage: "plus")
                    .font(AppTypography.controlStrong).frame(maxWidth: .infinity)
            }
            .buttonStyle(AfterSoftButtonStyle(.primary))
            .disabled(controller.busy || controller.result == nil || captureActive)
            .accessibilityIdentifier("knowledge.collection.create")
            .padding(.horizontal, 12)

            navigationRow(L("Предложения"), symbol: "sparkles", selected: showingSuggestions) {
                showingSuggestions = true
                navigationError = nil
            }
            .accessibilityIdentifier("knowledge.collections.suggestions")
            .padding(.horizontal, 7)

            Divider().padding(.horizontal, 12)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(L("Мои подборки")).font(AppTypography.captionStrong).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("knowledge.collections.heading")
                    Spacer(minLength: 0)
                    if hasHidden {
                        Button {
                            showHiddenCollections.toggle()
                        } label: {
                            Image(systemName: showHiddenCollections ? "eye" : "eye.slash")
                                .font(AppTypography.control).frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .help(L(showHiddenCollections ? "Убрать скрытые из списка" : "Показать скрытые"))
                        .accessibilityLabel(L(showHiddenCollections ? "Убрать скрытые из списка" : "Показать скрытые"))
                        .accessibilityIdentifier("knowledge.collections.show-hidden")
                    }
                }
                .padding(.horizontal, 14)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(collections) { collection in
                            let count = collection.sources.compactMap(note).count
                            navigationRow(collectionTitle(collection),
                                          symbol: collection.hidden ? "eye.slash" : collection.pinned ? "pin.fill" : "rectangle.stack",
                                          count: count, selected: !showingSuggestions && collection.id == selectedID) {
                                select(collection.id)
                            }
                            .accessibilityIdentifier("knowledge.collection.open.\(collection.id)")
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.bottom, 12)
                }
                .accessibilityIdentifier("knowledge.collections.list-scroll")
            }
        }
        .padding(.top, AppLayout.contentInset)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("knowledge.collections.navigator")
    }

    private func navigationRow(_ title: String, symbol: String, count: Int? = nil, selected: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).frame(width: 16)
                    .foregroundStyle(selected ? Ink.accent : .secondary)
                    .accessibilityHidden(true)
                Text(title).font(selected ? AppTypography.controlStrong : AppTypography.control).lineLimit(2)
                Spacer(minLength: 2)
                if let count {
                    Text(count.formatted(.number.locale(UILocale()))).font(AppTypography.caption)
                        .foregroundStyle(.secondary).monospacedDigit()
                        .accessibilityLabel(noteCount(count))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(selected ? Ink.selection : .clear, in: RoundedRectangle(cornerRadius: AppLayout.controlRadius))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }

    private var loadingCollections: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(L("Загружаю подборки…"))
        }
        .font(AppTypography.control).foregroundStyle(.secondary)
    }

    private func emptyCollections(hasHidden: Bool) -> some View {
        let canGroupNotes = notesByID.values.contains(where: available)
        return VStack(alignment: .leading, spacing: 10) {
            Text(L(hasHidden ? "Все подборки скрыты" : "Здесь будут ваши подборки"))
                .font(AppTypography.sectionTitle).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("knowledge.collections.empty")
            if hasHidden {
                Button(L("Показать скрытые")) { showHiddenCollections = true }
                    .buttonStyle(AfterSoftButtonStyle())
            } else {
                Text(L(canGroupNotes
                       ? "Соберите заметки по проекту или теме. В предложениях можно найти готовые группы."
                       : "Создайте заметку в «Материалах», чтобы собрать первую подборку."))
                    .font(AppTypography.control).foregroundStyle(.secondary)
                    .frame(maxWidth: 380, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if !canGroupNotes {
                    Button(L("Открыть материалы")) { app.knowledgeSection = "materials" }
                        .buttonStyle(AfterSoftButtonStyle())
                }
            }
        }
    }

    private func noteCount(_ count: Int) -> String {
        LF("Заметок: {0}", arguments: [count.formatted(.number.locale(UILocale()))])
    }

    private func collectionDetail(_ collection: KnowledgeCollection) -> some View {
        let members = collection.sources.compactMap { source in note(source).map { (source, $0) } }
        let editAllowed = canEdit(collection)
        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(collectionTitle(collection)).font(AppTypography.sectionTitle)
                        .lineLimit(3).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("knowledge.collection.detail")
                    Text(collection.hidden ? "\(noteCount(members.count)) · \(L("Скрыта"))" : noteCount(members.count))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    Button { addingCollection = collection } label: {
                        Label(L("Добавить заметки"), systemImage: "plus").font(AppTypography.controlStrong)
                    }
                    .buttonStyle(AfterSoftButtonStyle())
                    .accessibilityIdentifier("knowledge.collection.add.\(collection.id)")
                    .disabled(controller.busy || !editAllowed || collection.sources.count >= 200)
                    collectionMenu(collection, editAllowed: editAllowed)
                }
                .fixedSize()
            }

            if members.isEmpty {
                Text(L("Нет доступных заметок")).font(AppTypography.control).foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(members, id: \.0.id) { source, note in
                        Divider()
                        HStack(spacing: 12) {
                            Button { open(source) } label: {
                                KnowledgeMaterialRow(title: note.displayTitle,
                                                     metadata: KnowledgeMaterialPresentation.metadata(note),
                                                     meeting: false)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.plain).help(note.displayTitle)
                            .accessibilityIdentifier("knowledge.collection.note.\(source.noteID)")
                            Button {
                                change(["action": "remove-source", "collectionID": collection.id,
                                        "expectedRevision": collection.revision, "noteID": source.noteID,
                                        "noteRevision": source.revision])
                            } label: {
                                Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(L("Убрать из подборки")).accessibilityLabel(L("Убрать из подборки"))
                            .accessibilityIdentifier("knowledge.collection.remove.\(collection.id).\(source.noteID)")
                            .disabled(controller.busy || !editAllowed || collection.sources.count <= 1)
                        }
                    }
                    Divider()
                }
            }
        }
    }

    private func collectionMenu(_ collection: KnowledgeCollection, editAllowed: Bool) -> some View {
        Menu {
            Button(L("Переименовать…")) {
                renameCollection = collection
                collectionName = collection.name
                showingRenameCollection = true
            }.disabled(!editAllowed)
            Button(L(collection.pinned ? "Открепить" : "Закрепить")) {
                change(["action": collection.pinned ? "unpin" : "pin", "collectionID": collection.id,
                        "expectedRevision": collection.revision])
            }
            Button(L(collection.hidden ? "Показать" : "Скрыть")) {
                change(["action": collection.hidden ? "unhide" : "hide", "collectionID": collection.id,
                        "expectedRevision": collection.revision])
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: 32, height: 32)
        .disabled(controller.busy)
        .accessibilityLabel(L("Действия с подборкой"))
        .accessibilityIdentifier("knowledge.collection.actions.\(collection.id)")
    }

    private func suggestions(_ result: KnowledgeTopicResult?) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text(L("Предложения")).font(AppTypography.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("knowledge.suggestions.heading")
                Spacer()
                Button {
                    app.openSettings(app.isFeatureEnabled(.semanticSearch) ? "semantic" : "features")
                } label: {
                    Image(systemName: "gearshape").frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Настроить поиск по смыслу…")).accessibilityLabel(L("Настроить поиск по смыслу…"))
                .accessibilityIdentifier("knowledge.topics.settings")
            }
            KnowledgeMixedTopicsView(refreshToken: refreshToken)
            if let result {
                noteSuggestions(result)
            } else if controller.busy {
                loadingCollections
            } else if controller.error != nil {
                Button(L("Повторить")) { refreshPage() }
                    .buttonStyle(AfterSoftButtonStyle())
            }
        }
    }

    private func noteSuggestions(_ result: KnowledgeTopicResult) -> some View {
        // A match requires complete, current membership even on a partial topic page.
        let saved = Dictionary(result.collections.filter(canEdit).map { (Set($0.sources), $0) },
                               uniquingKeysWith: { first, next in first.hidden ? next : first })
        let topics = result.topics.filter {
            $0.sources.count >= 4 && $0.sources.allSatisfy { note($0) != nil } &&
                (showHiddenCollections || saved[Set($0.sources)]?.hidden != true)
        }
        return VStack(alignment: .leading, spacing: 9) {
            Text(L("Связанные заметки")).font(AppTypography.heading)
                .accessibilityAddTraits(.isHeader)
            if topics.isEmpty {
                Text(L("Пока нет предложений для заметок."))
                    .font(AppTypography.control).foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(topics) { topic in
                        Divider()
                        if let collection = saved[Set(topic.sources)] {
                            Button { select(collection.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "checkmark.circle").frame(width: 20).foregroundStyle(Ink.green)
                                        .accessibilityHidden(true)
                                    Text(LF("Уже в подборке «{0}»", arguments: [collection.name]))
                                        .font(AppTypography.control).lineLimit(2)
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right").font(AppTypography.caption).foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 11)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("knowledge.topic.duplicate.\(topic.id)")
                        } else {
                            topicContent(topic)
                        }
                    }
                    Divider()
                }
            }
            if result.offset > 0 || result.nextOffset != nil {
                HStack {
                    if result.offset > 0 {
                        Button(L("Назад")) { moveToTopicPage(max(0, result.offset - 50)) }
                    }
                    if let next = result.nextOffset {
                        Button(L("Следующая страница")) { moveToTopicPage(next) }
                    }
                }.buttonStyle(.borderless).font(AppTypography.caption)
            }
            if result.partial {
                Text(LF("Рассмотрено материалов: {0} из {1}. Предложения могут быть неполными.",
                        arguments: [String(result.examined), String(result.total)]))
                    .font(AppTypography.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func moveToTopicPage(_ offset: Int) {
        topicOffset = offset
        expandedTopicID = nil
        reload()
    }

    private func topicContent(_ topic: KnowledgeTopic) -> some View {
        let expanded = expandedTopicID == topic.id
        return VStack(alignment: .leading, spacing: 9) {
            Button { expandedTopicID = expanded ? nil : topic.id } label: {
                HStack(spacing: 10) {
                    Image(systemName: "note.text").frame(width: 20)
                        .foregroundStyle(expanded ? Ink.accent : .secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(KnowledgeMaterialPresentation.suggestionTitle(terms: topic.terms, notesOnly: true))
                            .font(AppTypography.controlStrong).lineLimit(2)
                        Text(noteCount(topic.sources.count)).font(AppTypography.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(expanded ? Ink.soft : .clear, in: RoundedRectangle(cornerRadius: AppLayout.controlRadius))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(L(expanded ? "Свернуть" : "Показать"))
            .accessibilityIdentifier("knowledge.topic.open.\(topic.id)")

            if expanded {
                VStack(alignment: .leading, spacing: 9) {
                    DisclosureGroup(L("Почему связаны")) {
                        Text(L(topic.method == "mixed" ? "Предложено по смыслу и общим словам" : "Предложено по общим словам"))
                        if !topic.terms.isEmpty {
                            Text(LF("Общие слова: {0}", arguments: [topic.terms.joined(separator: ", ")]))
                        }
                    }
                    .font(AppTypography.caption).foregroundStyle(.secondary)
                    ForEach(topic.sources) { source in
                        if let note = note(source) {
                            Button { open(source) } label: {
                                KnowledgeMaterialRow(title: note.displayTitle,
                                                     metadata: KnowledgeMaterialPresentation.metadata(note),
                                                     meeting: false)
                                    .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("knowledge.topic.note.\(source.noteID)")
                        }
                    }
                    Button(L("Сохранить как подборку")) { saveTopic(topic) }
                        .buttonStyle(AfterSoftButtonStyle())
                        .accessibilityIdentifier("knowledge.topic.save.\(topic.id)")
                        .disabled(controller.busy)
                }
                .padding(.leading, 32).padding(.trailing, 10).padding(.bottom, 10)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(L("База знаний")).font(AppTypography.pageTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                KnowledgeScopeLabel()
                Button { refreshPage() } label: { Image(systemName: "arrow.clockwise").frame(width: 24, height: 24) }
                    .buttonStyle(.plain)
                    .help(L("Обновить список")).accessibilityLabel(L("Обновить список"))
                    .disabled(controller.busy || captureActive)
                    .accessibilityIdentifier("knowledge.topics.refresh")
                Menu {
                    Button(L("Переорганизовать…")) { showingRebuild = true }
                        .disabled(captureActive || app.busy)
                        .accessibilityIdentifier("knowledge.rebuild.open")
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel(L("Действия базы знаний"))
            }
            AppTabBar(label: L("База знаний"), selection: $app.knowledgeSection,
                      tabs: [AppTab(L("Материалы"), value: "materials"),
                             AppTab(L("Подборки"), value: "collections"),
                             AppTab(L("Граф"), value: "graph")],
                      identifier: "knowledge.section")
        }.padding(.horizontal, AppLayout.contentInset).padding(.top, 16)
    }
}

private struct KnowledgeScopeLabel: View {
    @EnvironmentObject private var store: AppStore
    var body: some View {
        let folder = store.notes.folder(store.folderSelection)
        let title = folder?.name ?? L("Вся библиотека")
        Label(title, systemImage: folder == nil ? "books.vertical" : "folder")
            .font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(1)
            .help(title).accessibilityIdentifier("knowledge.scope")
    }
}
