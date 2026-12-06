import AfterCore
import AfterLocalization
import AfterPlatform
import Combine
import CryptoKit
import Foundation
import SwiftUI

struct KnowledgeGraphAIProposal: Decodable, Equatable {
    struct Material: Decodable, Equatable, Identifiable {
        let id: String
        let kind: KnowledgeGraphNode.Kind
        let title: String
    }

    struct Changes: Codable, Equatable {
        struct Addition: Codable, Equatable, Identifiable {
            let sourceID: String
            let targetID: String
            let relation: String
            let reason: String
            var id: String { sourceID + "~" + targetID }
        }

        struct Removal: Codable, Equatable, Identifiable {
            let sourceID: String
            let targetID: String
            var id: String { sourceID + "~" + targetID }
        }

        let additions: [Addition]
        let removals: [Removal]
        var isEmpty: Bool { additions.isEmpty && removals.isEmpty }
    }

    let snapshot: String
    let folderID: String?
    let instruction: String
    let materials: [Material]
    let total: Int
    let changes: Changes
}

@MainActor
final class KnowledgeGraphAIController: ObservableObject {
    static let maximumInstructionBytes = 1_000
    private static let stalePreviewMessage = "Материалы графа изменились. Подготовьте связи заново."
    typealias Generate = @MainActor (String?, String) async throws -> Data

    struct Receipt: Decodable {
        let operationID: String
        let added: Int
        let removed: Int
    }

    private struct Preferences: Codable {
        var scopes: Set<String> = []
    }

    private struct Inputs: Encodable {
        struct Note: Encodable { let id: String; let revision: Int }
        struct MeetingVersion: Encodable { let id: String; let status: String; let title: String; let duration: Double }
        let notes: [Note]
        let meetings: [MeetingVersion]
        let provider: String
        let model: String
        let endpoint: String
    }

    enum Activity: Equatable { case generating, applying, automatic, undoing }

    @Published var isPresented = false
    @Published private(set) var activity: Activity?
    @Published private(set) var proposal: KnowledgeGraphAIProposal?
    @Published private(set) var receipt: Receipt?
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    @Published private(set) var needsRefresh = false
    @Published private var preferences: Preferences
    private weak var app: AppStore?
    private let generate: Generate
    private let preferencesURL: URL
    private var task: Task<Void, Never>?
    private var scheduled: Task<Void, Never>?
    private var applyOperationID: String?
    private var analyzed: [String: Data] = [:]
    private var manualInstruction = ""
    private var reviewFolderID: String?

    var mutating: Bool { activity == .applying || activity == .undoing }
    var automaticEnabled: Bool { preferences.scopes.contains(scopeKey(app?.folderSelection)) }
    var reviewScopeName: String {
        guard let id = reviewFolderID else { return L("Все папки") }
        return app?.notes.workspace.folders.first(where: { $0.id == id })?.name ?? L("Папка")
    }
    var isCurrentScope: Bool {
        guard let app, let proposal else { return false }
        return app.folderSelection == proposal.folderID && app.isFeatureEnabled(.knowledgeBase)
    }
    var canStart: Bool {
        guard let app else { return false }
        return activity == nil && !app.busy && !app.isTerminating &&
            !app.isRecording && !app.startingRecording && !app.stoppingRecording &&
            app.isFeatureEnabled(.knowledgeBase)
    }

    init(store: AppStore, generate: Generate? = nil) {
        app = store
        preferencesURL = store.root.appendingPathComponent("knowledge-graph-automation.json")
        preferences = store.read(preferencesURL) ?? Preferences()
        self.generate = generate ?? { [weak store] folderID, instruction in
            guard let store else { throw CancellationError() }
            return try await store.generateKnowledgeGraph(folderID: folderID, instruction: instruction)
        }
    }

    func start(instruction: String = "") {
        guard canStart, let app else { return }
        scheduled?.cancel()
        manualInstruction = instruction
        proposal = nil; receipt = nil; applyOperationID = nil; error = nil
        needsRefresh = false
        let folderID = app.folderSelection
        reviewFolderID = folderID
        isPresented = true
        activity = .generating
        task = Task { [weak self] in
            guard let self else { return }
            defer { activity = nil; task = nil }
            do {
                let result = try await build(folderID: folderID, instruction: instruction)
                guard app.folderSelection == folderID, isPresented else { return }
                proposal = result
            } catch is CancellationError {
                isPresented = false
            } catch {
                if !Task.isCancelled, isPresented { self.error = L(error.localizedDescription) }
            }
        }
    }

    func refreshProposal() {
        guard isPresented, needsRefresh, app?.folderSelection == reviewFolderID else { return }
        start(instruction: manualInstruction)
    }

    func apply() {
        guard canStart, isCurrentScope, let proposal, !proposal.changes.isEmpty else { return }
        let operationID = applyOperationID ?? UUID().uuidString.lowercased()
        applyOperationID = operationID
        activity = .applying; error = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                activity = nil; task = nil
                if app?.folderSelection != proposal.folderID { isPresented = false }
                scheduleAutomatic()
            }
            do {
                let applied = try await publish(proposal, changes: proposal.changes, operationID: operationID)
                self.proposal = nil
                if app?.folderSelection == proposal.folderID { receipt = applied }
                if let stamp = inputStamp(folderID: proposal.folderID) { analyzed[scopeKey(proposal.folderID)] = stamp }
                publishNotice(applied, folderID: proposal.folderID)
            } catch {
                guard app?.folderSelection == proposal.folderID else { isPresented = false; return }
                let message = error.localizedDescription
                if message == Self.stalePreviewMessage {
                    // This conflict is a definitive refusal. Ambiguous failures
                    // keep the proposal and operation ID for an idempotent retry.
                    self.proposal = nil; applyOperationID = nil; needsRefresh = true
                }
                self.error = L(message)
            }
        }
    }

    func undo(_ targetOperationID: String) {
        guard canStart, let app else { return }
        let folderID = app.folderSelection
        let key = scopeKey(folderID)
        scheduled?.cancel()
        activity = .undoing; notice = nil; error = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer { activity = nil; task = nil; scheduleAutomatic() }
            guard app.folderSelection == folderID, app.isFeatureEnabled(.knowledgeBase) else { return }
            do {
                var args: [String: Any] = [
                    "operationID": UUID().uuidString.lowercased(),
                    "targetOperationID": targetOperationID
                ]
                if let folderID { args["folderID"] = folderID }
                _ = try await call("kb-graph-ai-undo", args)
                if let stamp = inputStamp(folderID: folderID) { analyzed[key] = stamp }
                if app.folderSelection == folderID { notice = L("Последнее изменение связей отменено.") }
                NotificationCenter.default.post(name: .knowledgeLinksChanged, object: app.root)
            } catch {
                if app.folderSelection == folderID { self.error = L(error.localizedDescription) }
            }
        }
    }

    func dismiss() {
        guard !mutating else { return }
        if activity == .generating { task?.cancel() }
        isPresented = false
        scheduleAutomatic()
    }

    func refineInJarvis() {
        guard !mutating, let app else { return }
        guard !app.voice.hasDraft, !app.voice.isWorking else {
            error = L("Завершите текущую команду в Джарвисе, чтобы уточнить связи.")
            return
        }
        dismiss()
        app.voice.present()
        app.voice.text = L("Перестрой связи: ") + manualInstruction
    }

    func setAutomatic(_ enabled: Bool) {
        guard let app else { return }
        if enabled, app.activeSettings.mode != "local" {
            error = L("Выберите локальный ИИ для генерации связей графа."); return
        }
        let key = scopeKey(app.folderSelection)
        var next = preferences
        if enabled { next.scopes.insert(key) }
        else { next.scopes.remove(key) }
        do {
            try app.write(next, preferencesURL)
            preferences = next
            if enabled { analyzed[key] = nil }
            if !enabled, activity == .automatic { task?.cancel() }
            scheduleAutomatic()
        } catch { self.error = L(error.localizedDescription) }
    }

    func cancelGeneration() {
        if activity == .generating || activity == .automatic { task?.cancel() }
    }

    func scopeChanged() {
        cancelGeneration()
        if !mutating { isPresented = false }
        notice = nil; error = nil
        scheduleAutomatic()
    }

    func scheduleAutomatic() {
        scheduled?.cancel()
        guard let app, automaticEnabled else { return }
        let folder = app.folderSelection
        let key = scopeKey(folder)
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, canStart, !isPresented, !app.voice.isPresented, app.folderSelection == folder,
                  automaticEnabled, app.activeSettings.mode == "local",
                  let stamp = inputStamp(folderID: folder), analyzed[key] != stamp else { return }
            analyzed[key] = stamp
            startAutomatic(folderID: folder)
        }
    }

    private func startAutomatic(folderID: String?) {
        activity = .automatic; error = nil
        task = Task { [weak self] in
            guard let self, let app else { return }
            defer {
                if Task.isCancelled || app.folderSelection != folderID { analyzed[scopeKey(folderID)] = nil }
                activity = nil; task = nil; scheduleAutomatic()
            }
            do {
                let result = try await build(folderID: folderID, instruction: "")
                try Task.checkCancellation()
                guard app.folderSelection == folderID, automaticEnabled,
                      app.isFeatureEnabled(.knowledgeBase), !result.changes.additions.isEmpty else { return }
                // Automatic organization adds links. Removing links is an
                // explicit action in the reviewed correction flow.
                activity = .applying
                let additions = KnowledgeGraphAIProposal.Changes(additions: result.changes.additions, removals: [])
                let applied = try await publish(result, changes: additions, operationID: UUID().uuidString.lowercased())
                publishNotice(applied, folderID: folderID)
            } catch is CancellationError {
                // Recording and explicit cancellation can stop the runner before a preview returns.
            } catch {
                if !Task.isCancelled, app.folderSelection == folderID { self.error = L(error.localizedDescription) }
            }
        }
    }

    private func build(folderID: String?, instruction: String) async throws -> KnowledgeGraphAIProposal {
        let result = try JSONDecoder().decode(KnowledgeGraphAIProposal.self,
            from: try await generate(folderID, instruction))
        try Task.checkCancellation()
        guard result.folderID == folderID else {
            throw AppError.message(L("Папка изменилась. Подготовьте связи заново."))
        }
        return result
    }

    private func publish(_ proposal: KnowledgeGraphAIProposal, changes: KnowledgeGraphAIProposal.Changes,
                         operationID: String) async throws -> Receipt {
        guard let app, app.folderSelection == proposal.folderID, app.isFeatureEnabled(.knowledgeBase) else {
            throw AppError.message(L("Папка изменилась. Подготовьте связи заново."))
        }
        let encoded = try JSONEncoder().encode(changes)
        var args: [String: Any] = [
            "snapshot": proposal.snapshot, "instruction": proposal.instruction, "operationID": operationID,
            "changes": try JSONSerialization.jsonObject(with: encoded)
        ]
        if let folder = proposal.folderID { args["folderID"] = folder }
        return try JSONDecoder().decode(Receipt.self, from: try await call("kb-graph-ai-apply", args))
    }

    private func publishNotice(_ receipt: Receipt, folderID: String?) {
        guard let app else { return }
        if app.folderSelection == folderID {
            notice = LF("Добавлено связей: {0} · Удалено: {1}", arguments: [String(receipt.added), String(receipt.removed)])
        }
        NotificationCenter.default.post(name: .knowledgeLinksChanged, object: app.root)
    }

    private func call(_ command: String, _ arguments: [String: Any]) async throws -> Data {
        guard let app else { throw CancellationError() }
        let data = try JSONSerialization.data(withJSONObject: arguments)
        return try await KnowledgeRebuildController.liveRequest(root: app.root, command: command, arguments: data)
    }

    private func scopeKey(_ folder: String?) -> String { folder.map { "folder:" + $0 } ?? "library" }

    private func inputStamp(folderID: String?) -> Data? {
        guard let app, app.folderSelection == folderID else { return nil }
        let notes = app.notes.workspace.notes.filter(app.knowledgeMaterialIsVisible)
            .map { Inputs.Note(id: $0.id, revision: $0.revision) }.sorted { $0.id < $1.id }
        let meetings = app.meetings.filter(app.knowledgeMaterialIsVisible)
            .map { Inputs.MeetingVersion(id: $0.id, status: $0.status, title: $0.title, duration: $0.duration) }
            .sorted { $0.id < $1.id }
        guard notes.count + meetings.count >= 2 else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let profile = app.activeSettings
        guard let data = try? encoder.encode(Inputs(notes: notes, meetings: meetings,
                                                    provider: profile.localProvider, model: profile.localModel,
                                                    endpoint: profile.localEndpoint)) else { return nil }
        return Data(SHA256.hash(data: data))
    }
}

struct KnowledgeGraphAutomationObserver: ViewModifier {
    @ObservedObject var store: AppStore
    private var organizer: KnowledgeGraphAIController { store.knowledgeGraphAI }
    private var model: [String] {
        let settings = store.activeSettings
        return [settings.mode, settings.localProvider, settings.localModel, settings.localEndpoint]
    }
    private var workBlocked: Bool {
        store.busy || store.isRecording || store.startingRecording || store.stoppingRecording
    }

    func body(content: Content) -> some View {
        content
            .onAppear { organizer.scheduleAutomatic() }
            .onChange(of: store.folderSelection) { _, _ in organizer.scopeChanged() }
            .onChange(of: store.notes.workspace.notes) { _, _ in organizer.scheduleAutomatic() }
            .onChange(of: store.notes.workspace.folders) { _, _ in organizer.scheduleAutomatic() }
            .onChange(of: store.meetings) { _, _ in organizer.scheduleAutomatic() }
            .onChange(of: store.isFeatureEnabled(.knowledgeBase)) { _, enabled in
                if enabled { organizer.scheduleAutomatic() }
                else { organizer.cancelGeneration() }
            }
            .onChange(of: model) { _, _ in organizer.scheduleAutomatic() }
            .onChange(of: store.voice.isPresented) { _, presented in
                if !presented { organizer.scheduleAutomatic() }
            }
            .onChange(of: workBlocked) { _, blocked in
                if !blocked { organizer.scheduleAutomatic() }
            }
    }
}
