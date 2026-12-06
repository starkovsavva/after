import AfterPlatform
import AfterPlatformMacOS
import AfterLocalization
import AppKit
import Combine
import Foundation
import AfterCore

private struct VoiceDraftRecord: Codable {
    var text: String
    var contextLabel: String
    var meetingID: String?
    var noteID: String?
    var taskID: String?
    var planID: String?
    var operationID: String?
    var folderID: String? = nil
    var folderScopeCaptured: Bool? = nil
    var projectID: String? = nil
    var selectedTargetIDs: [String]? = nil
    var reviewText: String? = nil
    var previousQuestions: [String]? = nil
    var materialQuestionContinuation: Bool? = nil
    var restartOfJobID: String? = nil
}

@MainActor
final class VoiceCommandController: ObservableObject {
    enum Phase: String { case editing, authorizing, capturing, transcribing, planning, choosing, reviewing, applying, result }
    @Published var isPresented = false
    @Published var text = "" { didSet {
        guard !restoringDraft else { return }
        if text != oldValue && phase == .editing {
            restartOfJobID = nil; knowledgeAnswer = nil; knowledgeOpeningID = nil
            projectBrief = nil; projectBriefNeedsRefresh = false
            assistantRead = nil; assistantNotes = nil; jarvisMatches = nil
            jarvisSemantic = nil; plan = nil; interruptedPlanID = nil; interruptedOperationID = nil
        }
        scheduleDraftSave()
    } }
    @Published private(set) var phase = Phase.editing { didSet { if !restoringDraft { _ = flushDraft() } } }
    @Published private(set) var message: String?
    @Published private(set) var plan: VoicePlan?
    @Published private(set) var result: VoiceResult?
    @Published private(set) var knowledgeAnswer: KnowledgeAnswer? {
        didSet { if !staleKnowledgeSourceIDs.isEmpty { staleKnowledgeSourceIDs.removeAll() } }
    }
    @Published private(set) var staleKnowledgeSourceIDs: Set<String> = []
    @Published private(set) var knowledgeOpeningID: String?
    @Published private(set) var projectBrief: JarvisProjectBrief?
    @Published private(set) var projectBriefNeedsRefresh = false
    private var knowledgeMaterialsOnly = false
    private var materialQuestionContinuation = false
    @Published private(set) var assistantRead: AssistantReadResponse?
    @Published private(set) var assistantNotes: AssistantNoteResponse?
    @Published private(set) var jarvisMatches: JarvisNavigation.Matches?
    @Published private(set) var jarvisOpeningID: String?
    @Published private(set) var jarvisSemantic: JarvisSemanticMatches?
    private let jarvisSemanticSearch = KnowledgeSearchController()
    private struct JarvisReadScope {
        let root: URL
        let folderID: String?
        let requiredFeatures: [AppFeature]
    }
    private var jarvisReadScope: JarvisReadScope?
    private var isNavigatingJarvisSource = false
    private var noteSearchFolderID: String?
    private var noteSearchSelection: String?
    private var noteSearchRoot: URL?
    private var noteSearchQuery: AssistantNoteQuery?
    private struct NoteConversation {
        let response: AssistantNoteResponse
        let query: AssistantNoteQuery
        let root: URL
        let folderID: String?
        let selection: String?
        let capturedAt: Date
    }
    private var noteConversation: NoteConversation?
    @Published var selectedTargetIDs: Set<String> = [] { didSet { if !restoringDraft { _ = flushDraft() } } }
    @Published var reviewText = "" { didSet { if !restoringDraft { scheduleDraftSave() } } }
    @Published private(set) var contextLabel = L("Библиотека")
    private weak var store: AppStore?
    private let capture = VoiceCapture()
    private var task: Task<Void, Never>?
    private var context: [String: Any] = [:]
    private var forwarding: AnyCancellable?
    private var draftSaveTask: Task<Void, Never>?
    private var restoringDraft = false
    private var interruptedPlanID: String?
    private var interruptedOperationID: String?
    private var previousQuestions: [String] = []
    private struct ReadConversation {
        let response: AssistantReadResponse
        let root: URL
        let folderID: String?
        let capturedAt: Date
    }
    private var readConversation: ReadConversation?
    private var restartOfJobID: String?
    private var generation = UUID()
    #if DEBUG
    private var dictationStopFailureForChecks: Error?
    #endif
    var isWorking: Bool { [.authorizing, .capturing, .transcribing, .planning, .applying].contains(phase) }
    var hasDraft: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && phase != .result }
    var blocksRelaunch: Bool { isWorking || hasDraft }

    func connect(_ store: AppStore) {
        self.store = store
        forwarding = objectWillChange.sink { [weak store] _ in store?.objectWillChange.send() }
        capture.limitReached = { [weak self] in self?.finishDictation() }
        capture.failed = { [weak self] text in self?.cancelWork(); self?.message = text }
        if let draft: VoiceDraftRecord = store.read(store.root.appendingPathComponent("voice-draft.json")), !draft.text.isEmpty {
            restoringDraft = true
            defer { restoringDraft = false; _ = flushDraft() }
            contextLabel = draft.contextLabel
            if let id = draft.meetingID { context["meetingID"] = id }
            if let id = draft.noteID { context["noteID"] = id }
            if let id = draft.taskID { context["taskID"] = id }
            if let id = draft.projectID { context["projectID"] = id }
            if let id = draft.folderID { context["folderID"] = id }
            else if draft.folderScopeCaptured == true { context["folderID"] = NSNull() }
            previousQuestions = Self.retainedQuestions(draft.previousQuestions ?? [])
            if draft.materialQuestionContinuation == true {
                if draft.folderID == store.folderSelection {
                    materialQuestionContinuation = true
                    jarvisReadScope = JarvisReadScope(root: store.root, folderID: draft.folderID,
                                                     requiredFeatures: [.knowledgeBase, .assistant])
                } else {
                    previousQuestions = []
                    context = ["folderID": store.folderSelection as Any? ?? NSNull()]
                    message = L("Область поиска изменилась. Повторите поиск.")
                }
            }
            restartOfJobID = draft.restartOfJobID
            text = draft.text
            if let planID = draft.planID, let operationID = draft.operationID {
                interruptedPlanID = planID; interruptedOperationID = operationID
                struct Inspection: Decodable { var plan: VoicePlan?; var result: VoiceResult? }
                do {
                    let data = try RustBridge.shared.get().request(root: store.root, command: "voice-inspect", arguments: ["planID": planID, "operationID": operationID])
                    let inspection = try JSONDecoder().decode(Inspection.self, from: data)
                    if let result = inspection.result {
                        if result.undone == true {
                            text = ""; self.plan = nil; interruptedPlanID = nil; interruptedOperationID = nil
                            message = L("Изменение уже отменено."); phase = .editing
                        } else { self.result = result; phase = .result; isPresented = true }
                    }
                    else if let plan = inspection.plan {
                        self.plan = plan
                        if plan.status == "choose" { phase = .choosing }
                        else if plan.reviewRequired == true {
                            prepareReview(plan)
                            if let selected = draft.selectedTargetIDs {
                                selectedTargetIDs = Set(selected).intersection(Set((plan.candidates ?? []).map(\.id)))
                            }
                            if let edited = draft.reviewText { reviewText = edited }
                        }
                        message = plan.reviewRequired == true ? L("Поручение прервалось. Проверьте изменения перед продолжением.") : L("Поручение прервалось. Нажмите «Выполнить», чтобы продолжить.")
                    }
                } catch {
                    message = L("Не удалось проверить результат прерванного поручения. Проверьте библиотеку перед повтором.")
                }
            }
        }
    }
    func present(taskID: String? = nil, title: String? = nil, projectID: String? = nil) {
        guard let store else { return }
        if taskID != nil || projectID != nil {
            guard store.isFeatureEnabled(.assistant) else { store.openSettings("features"); return }
        }
        if !hasDraft && !isWorking {
            generation = UUID(); knowledgeAnswer = nil; knowledgeOpeningID = nil; assistantRead = nil; assistantNotes = nil
            projectBrief = nil; projectBriefNeedsRefresh = false
            jarvisMatches = nil; jarvisSemantic = nil; jarvisOpeningID = nil
            jarvisReadScope = nil; knowledgeMaterialsOnly = false; materialQuestionContinuation = false
            readConversation = nil; noteConversation = nil
            previousQuestions = []; restartOfJobID = nil
            text = ""; plan = nil; result = nil; phase = .editing; message = nil; context = [:]
            if let folderID = store.folderSelection { context["folderID"] = folderID }
            if let taskID { context["taskID"] = taskID; contextLabel = title ?? L("Задача") }
            else if store.librarySection == "cards", let id = store.assistantCardMeetingID, let meeting = store.meetings.first(where: { $0.id == id }) {
                context["meetingID"] = id; contextLabel = meeting.title
            } else if store.librarySection == "meetings", let meeting = store.selected {
                context["meetingID"] = meeting.id; contextLabel = meeting.title
            } else if store.librarySection == "inbox", let id = store.notes.selectedNoteID,
                      let note = store.notes.notes.first(where: { $0.id == id }) {
                context["noteID"] = id; contextLabel = note.displayTitle
            } else {
                contextLabel = store.notes.workspace.folders.first(where: { $0.id == store.folderSelection })?.name ?? L("Библиотека")
            }
            if let project = projectID ?? store.activeTaskProjectID {
                context["projectID"] = project
                if contextLabel == L("Библиотека") { contextLabel = LF("Проект: {0}", arguments: [String(describing: project)]) }
            }
        }
        isPresented = true
        NSApp.activate(ignoringOtherApps: true)
    }
    /// Reopening never retries a frozen provider or sends a request. The user
    /// reviews the original command and explicitly starts a new operation.
    func reopenFailedCommand(_ job: BackgroundJob) {
        guard let store, job.canReopenVoiceCommand, let data = job.config.input,
              let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = input["text"] as? String, !command.isEmpty, command.utf8.count <= 8_000 else { return }
        var restored: [String: Any] = [:]
        for key in ["meetingID", "noteID", "taskID", "projectID"] {
            if let value = input[key] as? String { restored[key] = value }
        }
        if let folder = input["folderID"] { restored["folderID"] = folder }
        isPresented = true; NSApp.activate(ignoringOtherApps: true)
        guard !isWorking else { message = L("Дождитесь завершения текущего поручения."); return }
        guard !hasDraft || (phase == .editing && text == command && NSDictionary(dictionary: context).isEqual(to: restored)) else {
            message = L("Сначала завершите текущее поручение или нажмите «Новое поручение», затем откройте нужное из фоновых задач.")
            return
        }
        restored["folderID"] = restored["folderID"] ?? job.config.folderID.map { $0 as Any } ?? NSNull()
        restoringDraft = true
        generation = UUID(); context = restored
        jarvisMatches = nil; jarvisSemantic = nil; jarvisOpeningID = nil
        jarvisReadScope = nil; knowledgeMaterialsOnly = false; materialQuestionContinuation = false
        previousQuestions = Self.retainedQuestions(input["previousQuestions"] as? [String] ?? [])
        text = command; plan = nil; result = nil; knowledgeAnswer = nil; knowledgeOpeningID = nil
        projectBrief = nil; projectBriefNeedsRefresh = false
        interruptedPlanID = nil; interruptedOperationID = nil; selectedTargetIDs = []; reviewText = ""
        restartOfJobID = job.id; phase = .editing
        if let id = restored["meetingID"] as? String { contextLabel = store.meetings.first { $0.id == id }?.title ?? L("Встреча") }
        else if let id = restored["noteID"] as? String { contextLabel = store.notes.notes.first { $0.id == id }?.displayTitle ?? L("Заметка") }
        else if restored["taskID"] is String { contextLabel = L("Задача") }
        else if let id = restored["folderID"] as? String { contextLabel = store.notes.workspace.folders.first { $0.id == id }?.name ?? L("Папка") }
        else { contextLabel = L("Библиотека") }
        message = L("Поручение открыто с текущими настройками модели. Проверьте текст и нажмите «Выполнить» для нового запуска.")
        restoringDraft = false; _ = flushDraft()
    }
    func dismiss() {
        guard phase != .applying else { return }
        if isWorking { cancelWork() }
        let keepMaterialContinuation = phase == .editing && materialQuestionContinuation
        generation = UUID(); knowledgeAnswer = nil; knowledgeOpeningID = nil; assistantNotes = nil; readConversation = nil; noteConversation = nil
        projectBrief = nil; projectBriefNeedsRefresh = false
        jarvisMatches = nil; jarvisSemantic = nil; jarvisOpeningID = nil
        knowledgeMaterialsOnly = false
        if !keepMaterialContinuation { jarvisReadScope = nil; materialQuestionContinuation = false }
        _ = flushDraft(); isPresented = false
    }
    func editCommand() {
        guard !isWorking else { return }
        generation = UUID(); task?.cancel()
        clearJarvisResults()
        phase = .editing; selectedTargetIDs = []; reviewText = ""
    }
    func reset() {
        guard !isWorking else { return }
        knowledgeAnswer = nil; knowledgeOpeningID = nil; assistantRead = nil; assistantNotes = nil; readConversation = nil; noteConversation = nil
        projectBrief = nil; projectBriefNeedsRefresh = false
        jarvisMatches = nil; jarvisSemantic = nil; jarvisOpeningID = nil
        jarvisReadScope = nil; knowledgeMaterialsOnly = false; materialQuestionContinuation = false
        previousQuestions = []; restartOfJobID = nil
        text = ""; plan = nil; result = nil; interruptedPlanID = nil; interruptedOperationID = nil; phase = .editing; message = nil
        isPresented = false; present()
    }
    func continueAssistantRead() {
        guard !isWorking, let store, let response = assistantRead, !response.targets.isEmpty else { return }
        readConversation = ReadConversation(response: response, root: store.root,
                                            folderID: store.folderSelection, capturedAt: Date())
        noteConversation = nil
        assistantRead = nil; result = nil; plan = nil; phase = .editing
        text = ""; message = nil; contextLabel = L("Продолжение разговора")
    }
    func continueAssistantNotes() {
        guard !isWorking, let store, let response = assistantNotes, !response.targets.isEmpty,
              let query = noteSearchQuery, noteSearchRoot == store.root,
              noteSearchSelection == store.folderSelection else { return }
        noteConversation = NoteConversation(response: response, query: query, root: store.root,
            folderID: noteSearchFolderID, selection: store.folderSelection, capturedAt: Date())
        readConversation = nil; assistantNotes = nil; result = nil; plan = nil; phase = .editing
        text = ""; message = nil; contextLabel = L("Продолжение разговора")
    }
    /// Keep only user topics. Answers and old calendar snapshots never become
    /// evidence on the next turn; Rust retrieves and verifies originals again.
    func continueQuestion() {
        guard !isWorking, knowledgeAnswer != nil else { return }
        generation = UUID(); task?.cancel()
        materialQuestionContinuation = knowledgeMaterialsOnly
        let topic = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !topic.isEmpty { previousQuestions.append(topic) }
        previousQuestions = Self.retainedQuestions(previousQuestions)
        // Keep the captured folder, including the base library. Object IDs and
        // old answers are not evidence for a follow-up library question.
        let folder = context["folderID"]
        context = [:]
        if let folder { context["folderID"] = folder }
        contextLabel = L("Продолжение разговора")
        knowledgeAnswer = nil; knowledgeOpeningID = nil; result = nil; plan = nil
        interruptedPlanID = nil; interruptedOperationID = nil
        phase = .editing; text = ""; message = nil; _ = flushDraft()
    }
    func continueCommand() {
        guard !isWorking, let result else { return }
        switch result.target.kind {
        case "cards" where plan?.action == "createCards":
            let id = result.target.meetingID ?? result.target.id
            context = ["meetingID": id]
            contextLabel = store?.meetings.first(where: { $0.id == id })?.title ?? L("Созданные карточки")
        case "task": context = ["taskID": result.target.id]; contextLabel = result.title
        case "note": context = ["noteID": result.target.id]; contextLabel = result.title
        case "meeting": context = ["meetingID": result.target.meetingID ?? result.target.id]
        default: break
        }
        let topic = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !topic.isEmpty { previousQuestions.append(topic) }
        previousQuestions = Self.retainedQuestions(previousQuestions)
        self.result = nil; plan = nil; interruptedPlanID = nil; interruptedOperationID = nil
        phase = .editing; text = ""; message = nil; _ = flushDraft()
    }
    private static func retainedQuestions(_ questions: [String]) -> [String] {
        var result = questions.suffix(6).compactMap { question -> String? in
            var bytes = 0
            let prefix = question.prefix { character in
                let length = String(character).utf8.count
                guard bytes + length <= 1500 else { return false }
                bytes += length; return true
            }
            let bounded = String(prefix).trimmingCharacters(in: .whitespacesAndNewlines)
            return bounded.isEmpty || bounded.contains("\0") ? nil : bounded
        }
        // Match the core's UTF-8 limits for Cyrillic, CJK and emoji as well as
        // ASCII. Drop older topics whole rather than cutting their meaning.
        while result.reduce(0, { $0 + $1.utf8.count }) > 5000 { result.removeFirst() }
        return result
    }
    func startDictation() {
        guard let store, !isWorking else { return }
        guard store.isFeatureEnabled(.assistant) else { store.openSettings("features"); return }
        guard !store.isTerminating else { message = L("Приложение завершает работу."); return }
        guard !store.startingRecording, !store.isRecording, !store.stoppingRecording else {
            message = L("Во время записи встречи введите поручение текстом. Микрофон занят записью."); return
        }
        guard !store.busy else { message = L("Дождитесь текущей обработки."); return }
        guard !store.isPreview else { message = L("В режиме просмотра введите поручение текстом."); return }
        guard store.runtimeReady else { message = L("Подготовьте распознавание в настройках."); return }
        if store.settings.speechMode == "cloud", !store.confirmVoiceUpload() { return }
        generation = UUID(); let current = generation
        store.beginJob(id: nil); store.progressText = L("Диктовка…")
        phase = .authorizing; message = nil; plan = nil; result = nil; knowledgeAnswer = nil; knowledgeOpeningID = nil
        task = Task {
            do {
                try await capture.start(root: store.root)
                guard current == generation, !Task.isCancelled else { capture.discard(); return }
                phase = .capturing
            } catch {
                guard current == generation else { return }
                capture.discard(); phase = .editing; message = error.localizedDescription; store.endJob()
            }
        }
    }
    func finishDictation() {
        guard let store, phase == .capturing else { return }
        let current = generation
        do {
            #if DEBUG
            if let failure = dictationStopFailureForChecks { dictationStopFailureForChecks = nil; throw failure }
            #endif
            let audio = try capture.stop()
            phase = .transcribing; store.progressText = L("Распознаю поручение…")
            task = Task {
                defer { capture.discard() }
                do {
                    store.endJob()
                    guard let value = try await store.worker("dictate", extra: ["--audio", audio.path])?.dictation else {
                        throw AppError.message(L("Распознавание не вернуло текст поручения."))
                    }
                    guard current == generation, !Task.isCancelled else { return }
                    let addition = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if addition.isEmpty { message = L("Речь не найдена. Повторите диктовку или введите текст.") }
                    else { text += (text.isEmpty ? "" : " ") + addition; message = value.warnings.first }
                    phase = .editing
                } catch {
                    guard current == generation else { return }
                    phase = .editing; message = error is CancellationError ? L("Диктовка остановлена.") : error.localizedDescription
                }
            }
        } catch {
            capture.discard(); phase = .editing
            message = error is CancellationError ? L("Диктовка остановлена.") : error.localizedDescription
            store.endJob()
        }
    }
    #if DEBUG
    /// Seeds only the controller's reservation, never a microphone or audio file.
    func beginSyntheticDictationForChecks(stopFailure: Error) {
        precondition(store?.isPreview == true)
        generation = UUID(); task?.cancel(); task = nil
        dictationStopFailureForChecks = stopFailure
        store?.beginJob(id: nil); phase = .capturing
    }
    #endif
    /// Classification and question-only synthesis share the canonical object
    /// folder. A selected note/task/meeting takes priority over the sidebar.
    /// Explicit null keeps the base-library scope stable across later UI moves.
    private func captureFolderScope(_ store: AppStore) throws -> Bool {
        let data = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
        let scope = try store.jobProfileScope(meetingID: nil, extra: [], input: data, refresh: true)
        let (profile, _) = try store.folderProfile(for: scope.meetingID, folderID: scope.folderID)
        if let folderID = profile.folderID { context["folderID"] = folderID }
        else { context["folderID"] = NSNull() }
        return (profile.features ?? store.effectiveSettings(for: scope.meetingID, folderID: scope.folderID).features).assistant
    }
    func perform() {
        guard let store, !isWorking, !store.isTerminating else { return }
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, command.utf8.count <= 8_000 else { message = L("Сократите поручение или разделите его на несколько."); return }
        let localCommand = JarvisNavigation.commandText(command)
        let assistantEnabled = store.isFeatureEnabled(.assistant)
        let inKnowledgeBase = store.librarySection == "knowledge"
        let isNewRequest = plan == nil && interruptedPlanID == nil && restartOfJobID == nil
        let isMaterialQuestion = isNewRequest &&
            (materialQuestionContinuation || JarvisNavigation.asksAboutKnowledge(command, inKnowledgeBase: inKnowledgeBase))
        if isNewRequest {
            let navigation = JarvisNavigation.parse(command)
            switch navigation {
            case .projectBrief(let project):
                performProjectBrief(project, store: store)
                return
            case .graph(let instruction):
                guard store.isFeatureEnabled(.knowledgeBase) else {
                    message = L("Этот раздел выключен. Включите его в настройках → Возможности."); return
                }
                if let instruction {
                    guard instruction.utf8.count <= KnowledgeGraphAIController.maximumInstructionBytes else {
                        message = L("Сократите поручение или разделите его на несколько."); return
                    }
                    guard store.knowledgeGraphAI.canStart else {
                        message = L("Дождитесь текущей обработки."); return
                    }
                }
                store.knowledgeSection = "graph"
                store.navigateToLibrarySection("knowledge")
                if let instruction { store.knowledgeGraphAI.start(instruction: instruction) }
                finishJarvisNavigation()
                return
            case .section(let section):
                if let feature = section.feature, !store.isFeatureEnabled(feature) {
                    message = L("Этот раздел выключен. Включите его в настройках → Возможности."); return
                }
                store.navigateToLibrarySection(section.rawValue)
                finishJarvisNavigation()
                return
            case .semantic(let query):
                performJarvisSemanticSearch(query, store: store)
                return
            case .missingQuery:
                message = L("Укажите название или слово для поиска."); return
            case .lookup(let lookup):
                // Preserve the established task and note commands with their
                // richer result details and follow-up navigation.
                let scope = AssistantReadPlan.Scope(folderID: store.folderSelection,
                                                    projectID: context["projectID"] as? String)
                let hasExistingRoute = AssistantNoteQuery.parse(localCommand) != nil
                    || AssistantReadPlan.parse(localCommand, scope: scope) != nil
                    || AssistantReadPlan.parseFollowUp(localCommand) != nil
                if !assistantEnabled || !hasExistingRoute {
                    performJarvisSearch(lookup, store: store)
                    return
                }
            case nil:
                if !isMaterialQuestion, let lookup = JarvisNavigation.keyword(command),
                   !assistantEnabled || (inKnowledgeBase && JarvisNavigation.isKnowledgeKeyword(lookup, command: command))
                       || store.meetings.contains(where: { JarvisNavigation.titleMatches(lookup.query, $0.title) })
                       || store.notes.workspace.notes.contains(where: {
                           $0.trashedAt == nil && JarvisNavigation.titleMatches(lookup.query, $0.displayTitle)
                       }) {
                    performJarvisSearch(lookup, store: store)
                    return
                }
            }
        }
        if isMaterialQuestion {
            performJarvisKnowledgeQuestion(command, store: store)
            return
        }
        do {
            guard try captureFolderScope(store) else {
                message = L("Включите ответы и поручения Джарвиса в настройках."); return
            }
        } catch { message = error.localizedDescription; return }
        if let followUp = AssistantReadPlan.parseFollowUp(localCommand), plan == nil {
            if noteConversation != nil { performNoteFollowUp(followUp, store: store) }
            else { performReadFollowUp(followUp, store: store) }
            return
        }
        readConversation = nil; noteConversation = nil
        if interruptedPlanID != nil && plan == nil {
            message = L("Сначала проверьте результат прерванного поручения в библиотеке. Чтобы создать новое, измените текст или нажмите «Новое поручение»."); return
        }
        if plan == nil, let note = AssistantNoteQuery.parse(localCommand) {
            guard context["projectID"] == nil else {
                message = L("Поиск заметок по проекту пока недоступен. Выберите папку или всю библиотеку.")
                return
            }
            performAssistantNoteFind(note, store: store)
            return
        }
        if plan == nil {
            let scope = AssistantReadPlan.Scope(folderID: context["folderID"] as? String,
                                                projectID: context["projectID"] as? String)
            if let read = AssistantReadPlan.parse(localCommand, scope: scope) {
                performAssistantRead(read, store: store)
                return
            }
        }
        guard !store.busy, !store.stoppingRecording else {
            message = L("Дождитесь текущей обработки."); return
        }
        if let plan, plan.status == "ready", plan.reviewRequired == true {
            prepareReview(plan)
            return
        }
        if let plan, plan.status == "ready" {
            generation = UUID(); let current = generation
            phase = .applying; store.beginJob(id: nil); store.canCancelJob = false
            store.progressText = L("Продолжаю поручение…")
            task = Task {
                defer { if current == generation { store.endJob() } }
                do { try await apply(plan, generation: current) }
                catch { phase = .editing; message = error.localizedDescription }
            }
            return
        }
        generation = UUID(); let current = generation
        var input = context
        input["previousQuestions"] = previousQuestions
        if let restartOfJobID { input["restartOfJobID"] = restartOfJobID }
        input["text"] = command; input["now"] = Date().timeIntervalSince1970
        input["timeZoneOffsetMinutes"] = TimeZone.current.secondsFromGMT() / 60
        jarvisReadScope = nil; knowledgeMaterialsOnly = false; materialQuestionContinuation = false
        phase = .planning; message = nil; result = nil; plan = nil; knowledgeAnswer = nil; knowledgeOpeningID = nil
        task = Task {
            do {
                let data = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
                guard var planned = try await store.worker("voice-plan", input: data)?.voicePlan else {
                    throw AppError.message(L("Не удалось разобрать поручение."))
                }
                guard current == generation, !Task.isCancelled else { return }
                var calendarQuestion = command
                let folderID = context["folderID"] as? String
                if planned.status == "question" {
                    guard let query = planned.query else { throw AppError.message(L("Не удалось подготовить вопрос по библиотеке.")) }
                    calendarQuestion = command + "\n" + query
                    let answered = try await store.planLibraryQuestion(command, query: query, folderID: folderID)
                    guard current == generation, !Task.isCancelled else { return }
                    planned = answered
                }
                plan = planned
                if planned.status == "answered" {
                    guard let answer = planned.knowledgeAnswer else { throw AppError.message(L("Не удалось прочитать ответ по библиотеке.")) }
                    let checked = try await store.validateKnowledgeCalendarAnswer(answer, question: calendarQuestion, folderID: folderID)
                    guard current == generation, !Task.isCancelled else { return }
                    knowledgeAnswer = checked; result = nil; plan = nil
                    interruptedPlanID = nil; interruptedOperationID = nil; phase = .result
                }
                else if planned.status == "choose" { phase = .choosing }
                else if planned.status == "ready", planned.reviewRequired == true { prepareReview(planned) }
                else if planned.status == "ready" { try await apply(planned, generation: current) }
                else { phase = .editing; message = planned.detail }
            } catch {
                guard current == generation else { return }
                phase = .editing; message = error is CancellationError ? L("Поручение остановлено.") : error.localizedDescription
            }
        }
    }

    private func performJarvisSearch(_ lookup: JarvisNavigation.Lookup, store: AppStore) {
        if lookup.kind == .cards, !store.isFeatureEnabled(.cards) {
            message = L("Этот раздел выключен. Включите его в настройках → Возможности."); return
        }
        if lookup.kind == .task, !store.isFeatureEnabled(.tasks) {
            message = L("Этот раздел выключен. Включите его в настройках → Возможности."); return
        }
        let root = store.root, folderID = store.folderSelection
        let current = beginJarvisRead(root: root, folderID: folderID)
        task = Task {
            do {
                let response = try await JarvisNavigation.search(lookup, root: root, folderID: folderID)
                guard current == generation, !Task.isCancelled, isPresented else { return }
                guard store.root == root, store.folderSelection == folderID else {
                    phase = .editing; message = L("Область поиска изменилась. Повторите поиск."); return
                }
                let matches = JarvisNavigation.Matches(response: response, lookup: lookup, root: root, folderID: folderID)
                jarvisMatches = matches
                phase = .result
                if let hit = matches.directMatch { openJarvisHit(hit) }
            } catch {
                guard current == generation, !Task.isCancelled, isPresented else { return }
                phase = .editing; message = L(error.localizedDescription)
            }
        }
    }

    func openJarvisHit(_ hit: SearchHit) {
        guard let store, !isWorking, isPresented,
              let matches = jarvisMatches, matches.hits.contains(hit) else { return }
        guard store.root == matches.root, store.folderSelection == matches.folderID else {
            jarvisMatches = nil; phase = .editing
            message = L("Область поиска изменилась. Повторите поиск."); return
        }
        generation = UUID(); let current = generation
        jarvisOpeningID = hit.id; phase = .planning; message = nil
        task = Task {
            do {
                let valid = try await AppStore.validateSearchHit(hit, root: matches.root)
                guard current == generation, !Task.isCancelled, isPresented else { return }
                guard store.root == matches.root, store.folderSelection == matches.folderID else {
                    jarvisMatches = nil
                    throw AppError.message(L("Область поиска изменилась. Повторите поиск."))
                }
                guard valid else { throw AppError.message(L("Источник изменился или удалён. Повторите поиск.")) }
                isNavigatingJarvisSource = true
                defer { isNavigatingJarvisSource = false }
                try openValidatedJarvisHit(hit, folderID: matches.folderID, store: store)
                finishJarvisNavigation()
            } catch {
                guard current == generation, !Task.isCancelled, isPresented else { return }
                jarvisOpeningID = nil
                phase = jarvisMatches == nil ? .editing : .result
                message = L(error.localizedDescription)
            }
        }
    }

    private func openValidatedJarvisHit(_ hit: SearchHit, folderID: String?, store: AppStore) throws {
        let changed = AppError.message(L("Источник изменился или удалён. Повторите поиск."))
        if let noteID = hit.noteID {
            guard store.notes.reload(),
                  let note = store.notes.workspace.notes.first(where: { $0.id == noteID }),
                  note.revision == hit.noteRevision, note.trashedAt == nil else { throw changed }
            let (profile, _) = try store.folderProfile(for: note.folderID == nil ? note.meetingID : nil, folderID: note.folderID)
            guard folderID == nil || profile.folderID == folderID else { throw changed }
            if note.kind == "task" {
                guard (profile.features ?? store.settings.features).tasks else { throw changed }
                store.openTask(id: noteID)
                guard store.librarySection == "tasks", let selected = store.notes.pendingTaskNavigationID,
                      store.notes.tasks.contains(where: { $0.id == selected && ($0.id == noteID || $0.noteID == noteID) }) else { throw changed }
            } else {
                store.openCapturedNote(note)
            }
            return
        }
        let (profile, _) = try store.folderProfile(for: hit.meetingID)
        guard folderID == nil || profile.folderID == folderID,
              hit.kind != "card" || (profile.features ?? store.settings.features).cards else { throw changed }
        try store.revealSearchHit(hit)
    }

    private func clearJarvisResults() {
        plan = nil; result = nil; message = nil; knowledgeAnswer = nil; knowledgeOpeningID = nil
        projectBrief = nil; projectBriefNeedsRefresh = false
        assistantRead = nil; assistantNotes = nil; readConversation = nil; noteConversation = nil
        jarvisMatches = nil; jarvisSemantic = nil; jarvisOpeningID = nil
        jarvisReadScope = nil; knowledgeMaterialsOnly = false; materialQuestionContinuation = false
    }

    private func beginJarvisRead(root: URL, folderID: String?, requiredFeatures: [AppFeature] = []) -> UUID {
        generation = UUID()
        clearJarvisResults()
        jarvisReadScope = JarvisReadScope(root: root, folderID: folderID, requiredFeatures: requiredFeatures)
        phase = .planning
        return generation
    }

    func scopeDidChange() {
        guard let store, let scope = jarvisReadScope, !isNavigatingJarvisSource, phase != .applying,
              store.root != scope.root || store.folderSelection != scope.folderID else { return }
        invalidateJarvisRead(in: store, message: L("Область поиска изменилась. Повторите поиск."))
    }

    func readFeaturesDidChange() {
        guard let store, let scope = jarvisReadScope, !isNavigatingJarvisSource, phase != .applying else { return }
        if let brief = projectBrief, let message = projectBriefFeatureError(brief, in: store) {
            invalidateJarvisRead(in: store, message: message)
            return
        }
        guard let disabled = scope.requiredFeatures.first(where: { feature in
                  feature == .assistant ? !store.activeSettings.features.assistant : !store.isFeatureEnabled(feature)
        }) else { return }
        let message: String
        switch disabled {
        case .knowledgeBase: message = L("Включите базу знаний в настройках → Возможности.")
        case .semanticSearch: message = L("Включите «Смысловой поиск» в настройках.")
        default: message = L("Включите ответы и поручения Джарвиса в настройках.")
        }
        invalidateJarvisRead(in: store, message: message)
    }

    private func invalidateJarvisRead(in store: AppStore, message: String) {
        generation = UUID(); task?.cancel(); jarvisSemanticSearch.cancel()
        clearJarvisResults()
        previousQuestions = []
        context = ["folderID": store.folderSelection as Any? ?? NSNull()]
        contextLabel = store.notes.workspace.folders.first(where: { $0.id == store.folderSelection })?.name ?? L("Библиотека")
        phase = .editing
        self.message = message
    }

    private func finishJarvisNavigation() {
        clearJarvisResults()
        phase = .result
        isPresented = false
    }

    func presentProjectBrief(_ project: String) {
        guard let store, !isWorking, !store.isTerminating else { return }
        present()
        let command = LF("Подготовь к созвону по проекту «{0}»", arguments: [project])
        guard !hasDraft || text == command else {
            message = L("Завершите текущее поручение, чтобы открыть бриф.")
            return
        }
        text = command
        performProjectBrief(project, store: store)
    }

    private func performProjectBrief(_ project: String?, store: AppStore) {
        guard let project, !project.isEmpty else {
            message = L("Укажите название проекта. Например, «Подготовь к созвону по проекту Пилот».")
            return
        }
        guard store.isFeatureEnabled(.knowledgeBase) else {
            message = L("Включите базу знаний в настройках → Возможности.")
            return
        }
        let root = store.root, folderID = store.folderSelection
        context = ["folderID": folderID as Any? ?? NSNull()]
        contextLabel = store.notes.folder(folderID)?.name ?? L("Все папки")
        let current = beginJarvisRead(root: root, folderID: folderID, requiredFeatures: [.knowledgeBase])
        task = Task {
            do {
                let brief = try await JarvisProjectBrief.load(root: root, folderID: folderID, project: project)
                guard current == generation, !Task.isCancelled, isPresented, store.folderSelection == folderID else { return }
                if let message = projectBriefFeatureError(brief, in: store) {
                    throw AppError.message(message)
                }
                projectBrief = brief
                phase = .result
            } catch {
                guard current == generation, !Task.isCancelled, isPresented else { return }
                phase = .editing; message = L(error.localizedDescription)
            }
        }
    }

    private func projectBriefFeatureError(_ brief: JarvisProjectBrief, in store: AppStore) -> String? {
        let features = store.effectiveSettings(folderID: brief.folderID).features
        guard features.knowledgeBase else { return L("Включите базу знаний в настройках → Возможности.") }
        if !brief.openTasks.isEmpty, !features.tasks {
            return L("Настройки задач изменились. Подготовьте бриф заново.")
        }
        return nil
    }

    func openProjectBriefSource(_ source: KnowledgeSource) {
        guard let store, !store.isTerminating, let brief = projectBrief, let scope = jarvisReadScope, phase == .result,
              knowledgeOpeningID == nil, brief.contains(source), store.folderSelection == scope.folderID else { return }
        let current = generation
        knowledgeOpeningID = source.id
        message = nil
        task = Task {
            do {
                let valid = try await JarvisProjectBrief.validate(source, root: scope.root, folderID: scope.folderID, project: brief.project)
                guard current == generation, !Task.isCancelled, isPresented, projectBrief == brief,
                      store.root == scope.root, store.folderSelection == scope.folderID else { return }
                guard valid, store.isFeatureEnabled(.knowledgeBase) else {
                    projectBrief = nil
                    projectBriefNeedsRefresh = true
                    phase = .editing
                    message = L("Материалы проекта изменились. Подготовьте бриф заново.")
                    knowledgeOpeningID = nil
                    return
                }
                isNavigatingJarvisSource = true
                defer { isNavigatingJarvisSource = false }
                var destination = source
                if source.kind == "summary", source.segmentID != nil {
                    destination.kind = "transcript"
                    destination.itemIndex = nil
                }
                try store.revealKnowledgeSource(destination)
                finishJarvisNavigation()
            } catch {
                guard current == generation, isPresented else { return }
                knowledgeOpeningID = nil; message = L(error.localizedDescription)
            }
        }
    }

    private func performJarvisKnowledgeQuestion(_ command: String, store: AppStore) {
        guard store.isFeatureEnabled(.knowledgeBase) else {
            message = L("Включите базу знаний в настройках → Возможности."); return
        }
        guard !store.busy, !store.stoppingRecording else {
            message = L("Дождитесь текущей обработки."); return
        }
        let root = store.root, folderID = store.folderSelection
        do {
            let (profile, _) = try store.folderProfile(folderID: folderID)
            guard (profile.features ?? store.activeSettings.features).assistant else {
                message = L("Включите ответы и поручения Джарвиса в настройках."); return
            }
        } catch { message = L(error.localizedDescription); return }
        let topics = materialQuestionContinuation ? previousQuestions : []
        previousQuestions = topics
        context = ["folderID": folderID as Any? ?? NSNull()]
        // The base-library assistant is resolved by the captured profile, not
        // by the currently selected meeting in a different section.
        let current = beginJarvisRead(root: root, folderID: folderID, requiredFeatures: [.knowledgeBase, .assistant])
        materialQuestionContinuation = !topics.isEmpty
        task = Task {
            do {
                let query = JarvisNavigation.questionSearchPhrase(command)
                let additionalQueries = topics.suffix(2).map(JarvisNavigation.questionSearchPhrase)
                let plan = try await store.planLibraryQuestion(command, query: query, folderID: folderID, materialsOnly: true,
                                                               previousQuestions: topics, additionalQueries: additionalQueries)
                guard current == generation, !Task.isCancelled, isPresented else { return }
                guard store.root == root, store.folderSelection == folderID,
                      store.isFeatureEnabled(.knowledgeBase), store.activeSettings.features.assistant else {
                    phase = .editing; message = L("Область поиска изменилась. Повторите поиск."); return
                }
                guard let answer = plan.knowledgeAnswer else {
                    throw AppError.message(L("Не удалось прочитать ответ по библиотеке."))
                }
                knowledgeMaterialsOnly = true
                knowledgeAnswer = answer
                phase = .result
            } catch {
                guard current == generation, !Task.isCancelled, isPresented else { return }
                phase = .editing; message = L(error.localizedDescription)
            }
        }
    }

    private func performJarvisSemanticSearch(_ query: String, store: AppStore) {
        guard store.isFeatureEnabled(.semanticSearch) else {
            message = L("Включите «Смысловой поиск» в настройках."); return
        }
        let root = store.root, folderID = store.folderSelection
        let current = beginJarvisRead(root: root, folderID: folderID, requiredFeatures: [.semanticSearch])
        jarvisSemanticSearch.update(store: store, query: query, scope: "all", immediate: true) { [weak self, weak store] in
            guard let self, let store, current == generation, isPresented else { return }
            guard store.root == root, store.folderSelection == folderID, store.isFeatureEnabled(.semanticSearch) else {
                phase = .editing; message = L("Область поиска изменилась. Повторите поиск."); return
            }
            if let error = jarvisSemanticSearch.error {
                phase = .editing; message = L(error); return
            }
            jarvisSemantic = JarvisSemanticMatches(sources: jarvisSemanticSearch.sources,
                warnings: jarvisSemanticSearch.warnings, status: jarvisSemanticSearch.semanticStatus,
                root: root, folderID: folderID)
            phase = .result
        }
    }

    func openJarvisSemanticSource(_ source: KnowledgeSource) {
        guard let store, !isWorking, isPresented, let matches = jarvisSemantic,
              matches.sources.contains(source) else { return }
        guard store.root == matches.root, store.folderSelection == matches.folderID, store.isFeatureEnabled(.semanticSearch) else {
            jarvisSemantic = nil; phase = .editing
            message = L("Область поиска изменилась. Повторите поиск."); return
        }
        generation = UUID(); let current = generation
        jarvisOpeningID = source.id; phase = .planning; message = nil
        task = Task {
            do {
                let root = matches.root, folderID = matches.folderID
                let valid = try await Task.detached(priority: .userInitiated) {
                    try AppStore.knowledgeSourceIsCurrent(source, root: root, folderID: folderID)
                }.value
                guard current == generation, !Task.isCancelled, isPresented else { return }
                guard store.root == root, store.folderSelection == folderID, store.isFeatureEnabled(.semanticSearch) else {
                    jarvisSemantic = nil
                    throw AppError.message(L("Область поиска изменилась. Повторите поиск."))
                }
                guard valid else { throw AppError.message(L("Источник изменился или удалён. Повторите поиск.")) }
                isNavigatingJarvisSource = true
                defer { isNavigatingJarvisSource = false }
                try store.revealKnowledgeSource(source)
                finishJarvisNavigation()
            } catch {
                guard current == generation, !Task.isCancelled, isPresented else { return }
                jarvisOpeningID = nil
                phase = jarvisSemantic == nil ? .editing : .result
                message = L(error.localizedDescription)
            }
        }
    }
    private func noteScope(_ folder: String?) -> [String: Any] {
        if let folder { return ["mode":"folder", "folderID":folder] }
        return ["mode":"library"]
    }
    private func performAssistantNoteFind(_ query: AssistantNoteQuery, store: AppStore) {
        generation = UUID(); let current = generation, root = store.root
        let folder = context["folderID"] as? String, selection = store.folderSelection
        noteSearchFolderID = folder; noteSearchSelection = selection; noteSearchRoot = root; noteSearchQuery = query
        phase = .planning; message = nil; result = nil; plan = nil
        knowledgeAnswer = nil; knowledgeOpeningID = nil; assistantRead = nil; assistantNotes = nil
        task = Task {
            do {
                let data = try JSONSerialization.data(withJSONObject: ["query":query.query, "scope":noteScope(folder), "limit":20])
                let output = try await Task.detached(priority: .userInitiated) {
                    guard let input = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw AppError.message(L("Не удалось подготовить запрос."))
                    }
                    return try RustBridge.shared.get().request(root: root, command: "assistant-note-find", arguments: input)
                }.value
                guard current == generation, !Task.isCancelled else { return }
                guard store.root == root, store.folderSelection == selection else {
                    phase = .editing; message = L("Область поиска изменилась. Повторите поиск."); return
                }
                let response = try JSONDecoder().decode(AssistantNoteResponse.self, from: output)
                assistantNotes = response; phase = .result
                if query.open, response.state == "results", response.targets.count == 1, let target = response.targets.first {
                    openAssistantNote(target)
                }
            } catch {
                guard current == generation else { return }
                phase = .editing; message = error is CancellationError ? L("Поручение остановлено.") : error.localizedDescription
            }
        }
    }
    private func performNoteFollowUp(_ followUp: AssistantReadPlan.FollowUp, store: AppStore) {
        guard let conversation = noteConversation, conversation.root == store.root,
              conversation.selection == store.folderSelection,
              Date().timeIntervalSince(conversation.capturedAt) >= 0,
              Date().timeIntervalSince(conversation.capturedAt) <= 1800 else {
            noteConversation = nil; message = L("Сначала найдите заметку и выберите результат."); return
        }
        let targets = conversation.response.targets
        let index: Int
        switch followUp {
        case .only:
            guard targets.count == 1, conversation.response.state == "results" else {
                assistantNotes = conversation.response; phase = .result
                message = L("Выберите подходящую заметку."); return
            }
            index = 0
        case .index(let selected):
            guard targets.indices.contains(selected) else {
                message = L("В показанном списке нет такого результата."); return
            }
            index = selected
        }
        generation = UUID(); let current = generation, root = store.root
        phase = .planning; message = nil
        task = Task {
            do {
                let data = try JSONSerialization.data(withJSONObject: ["query":conversation.query.query,
                    "scope":noteScope(conversation.folderID), "limit":20])
                let output = try await Task.detached(priority: .userInitiated) {
                    guard let input = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw AppError.message(L("Не удалось подготовить запрос."))
                    }
                    return try RustBridge.shared.get().request(root: root, command: "assistant-note-find", arguments: input)
                }.value
                let fresh = try JSONDecoder().decode(AssistantNoteResponse.self, from: output)
                guard current == generation, !Task.isCancelled else { return }
                let elapsed = Date().timeIntervalSince(conversation.capturedAt)
                guard store.root == root, store.folderSelection == conversation.selection,
                      elapsed >= 0, elapsed <= 1800, fresh == conversation.response else {
                    noteConversation = nil; phase = .editing
                    message = L("Список заметок изменился. Найдите заметку ещё раз."); return
                }
                assistantNotes = conversation.response; phase = .result
                openAssistantNote(targets[index])
            } catch {
                guard current == generation else { return }
                noteConversation = nil; phase = .editing; message = error.localizedDescription
            }
        }
    }
    func openAssistantNote(_ target: AssistantNoteTarget) {
        guard let store, !isWorking, !store.busy, assistantNotes?.targets.contains(target) == true,
              noteSearchRoot == store.root, noteSearchSelection == store.folderSelection else { return }
        generation = UUID(); let current = generation, root = store.root
        let folder = noteSearchFolderID, selection = noteSearchSelection
        phase = .planning; message = nil
        task = Task {
            do {
                let encoded = try JSONEncoder().encode(target)
                let input = try JSONSerialization.data(withJSONObject: ["scope":noteScope(folder),
                    "target":try JSONSerialization.jsonObject(with: encoded)])
                let output = try await Task.detached(priority: .userInitiated) {
                    guard let args = try JSONSerialization.jsonObject(with: input) as? [String: Any] else {
                        throw AppError.message(L("Не удалось подготовить запрос."))
                    }
                    return try RustBridge.shared.get().request(root: root, command: "assistant-note-validate", arguments: args)
                }.value
                struct Validation: Decodable { let valid: Bool }
                let valid = try JSONDecoder().decode(Validation.self, from: output).valid
                guard current == generation, !Task.isCancelled else { return }
                guard valid, store.root == root, store.folderSelection == selection else {
                    assistantNotes = nil; phase = .editing
                    message = L("Заметка изменилась или стала недоступна. Повторите поиск."); return
                }
                store.notes.reload()
                guard let note = store.notes.notes.first(where: { $0.id == target.noteID && $0.revision >= 0 && UInt64($0.revision) == target.revision }) else {
                    assistantNotes = nil; phase = .editing
                    message = L("Заметка изменилась или стала недоступна. Повторите поиск."); return
                }
                store.openCapturedNote(note); phase = .result; isPresented = false
            } catch {
                guard current == generation else { return }
                phase = .result; message = error.localizedDescription
            }
        }
    }
    /// Unambiguous read-only task commands are handled locally. They do not
    /// enqueue a model request or create a durable mutation/operation receipt.
    private func performAssistantRead(_ read: AssistantReadPlan, store: AppStore) {
        readConversation = nil
        generation = UUID(); let current = generation, root = store.root
        phase = .planning; message = nil; result = nil; plan = nil
        knowledgeAnswer = nil; knowledgeOpeningID = nil; assistantRead = nil; assistantNotes = nil
        task = Task {
            do {
                let data = try JSONEncoder().encode(read)
                let output = try await Task.detached(priority: .userInitiated) {
                    let value = try JSONSerialization.jsonObject(with: data)
                    return try RustBridge.shared.get().request(root: root, command: "assistant-find",
                        arguments: ["plan":value, "limit":20])
                }.value
                guard current == generation, !Task.isCancelled else { return }
                let response = try JSONDecoder().decode(AssistantReadResponse.self, from: output)
                assistantRead = response; phase = .result
                if read.intent == .open, response.state == .results, response.targets.count == 1,
                   let target = response.targets.first {
                    openAssistantTarget(target)
                }
            } catch {
                guard current == generation else { return }
                phase = .editing
                message = error is CancellationError ? L("Поручение остановлено.") : error.localizedDescription
            }
        }
    }
    private func performReadFollowUp(_ followUp: AssistantReadPlan.FollowUp, store: AppStore) {
        guard let conversation = readConversation, conversation.root == store.root,
              conversation.folderID == store.folderSelection,
              Date().timeIntervalSince(conversation.capturedAt) >= 0,
              Date().timeIntervalSince(conversation.capturedAt) <= 1800 else {
            readConversation = nil
            message = L("Сначала найдите задачу и выберите результат.")
            return
        }
        let targets = conversation.response.targets
        let index: Int
        switch followUp {
        case .only:
            guard targets.count == 1, conversation.response.state == .results else {
                assistantRead = conversation.response; phase = .result
                message = L("Выберите подходящую задачу."); return
            }
            index = 0
        case .index(let selected):
            guard targets.indices.contains(selected) else {
                message = L("В показанном списке нет такого результата."); return
            }
            index = selected
        }
        generation = UUID(); let current = generation, root = store.root
        phase = .planning; message = nil
        task = Task {
            do {
                let planData = try JSONEncoder().encode(conversation.response.plan)
                let responseData = try JSONEncoder().encode(conversation.response)
                let output = try await Task.detached(priority: .userInitiated) {
                    let plan = try JSONSerialization.jsonObject(with: planData)
                    let response = try JSONSerialization.jsonObject(with: responseData)
                    return try RustBridge.shared.get().request(root: root, command: "assistant-find-validate-list",
                        arguments: ["plan":plan, "response":response, "limit":20])
                }.value
                struct Validation: Decodable { let valid: Bool }
                let valid = try JSONDecoder().decode(Validation.self, from: output).valid
                guard current == generation, !Task.isCancelled else { return }
                let elapsed = Date().timeIntervalSince(conversation.capturedAt)
                guard store.root == root, store.folderSelection == conversation.folderID,
                      elapsed >= 0, elapsed <= 1800 else {
                    readConversation = nil; phase = .editing
                    message = L("Сначала найдите задачу и выберите результат."); return
                }
                guard valid else {
                    readConversation = nil; phase = .editing
                    message = L("Список задач изменился. Найдите задачу ещё раз."); return
                }
                assistantRead = conversation.response; phase = .result
                openAssistantTarget(targets[index])
            } catch {
                guard current == generation else { return }
                readConversation = nil; phase = .editing; message = error.localizedDescription
            }
        }
    }
    func openAssistantTarget(_ target: AssistantReadTarget, eventID: String? = nil, artifactID: String? = nil) {
        guard let store, !isWorking, let response = assistantRead,
              response.targets.contains(target), !store.busy else { return }
        if let eventID {
            guard target.latestReport?.eventID == eventID, let artifactID,
                  target.latestReport?.artifacts.contains(where: { $0.id == artifactID }) == true else { return }
        } else if artifactID != nil { return }
        generation = UUID(); let current = generation, root = store.root
        phase = .planning; message = nil
        task = Task {
            do {
                let planData = try JSONEncoder().encode(response.plan)
                let targetData = try JSONEncoder().encode(target)
                let output = try await Task.detached(priority: .userInitiated) {
                    let plan = try JSONSerialization.jsonObject(with: planData)
                    let selected = try JSONSerialization.jsonObject(with: targetData)
                    return try RustBridge.shared.get().request(root: root, command: "assistant-find-validate",
                        arguments: ["plan":plan, "target":selected, "limit":20])
                }.value
                struct Validation: Decodable { let valid: Bool }
                let valid = try JSONDecoder().decode(Validation.self, from: output).valid
                guard current == generation, !Task.isCancelled else { return }
                phase = .result
                guard valid else {
                    message = L("Задача изменилась или стала недоступна. Повторите поиск.")
                    assistantRead = nil; phase = .editing; return
                }
                store.openTask(id: target.taskID)
                let selected = store.notes.selectedTaskID
                let bareID = target.taskID.hasPrefix("manual:") ? String(target.taskID.dropFirst("manual:".count)) : target.taskID
                if store.librarySection == "tasks", selected == target.taskID || selected == bareID {
                    if let eventID, let selected {
                        store.taskHistoryRoute = .init(taskID: selected, eventID: eventID, artifactID: artifactID,
                                                       plan: response.plan, target: target)
                    }
                    isPresented = false
                }
            } catch {
                guard current == generation else { return }
                phase = .result; message = error.localizedDescription
            }
        }
    }
    func choose(_ candidate: VoiceCandidate) {
        guard let store, phase == .choosing, let planID = plan?.planID, !store.busy else { return }
        generation = UUID(); let current = generation; phase = .applying
        store.beginJob(id: nil); store.canCancelJob = false; store.progressText = L("Сохраняю…")
        task = Task {
            defer { if current == generation { store.endJob() } }
            do {
                let root = store.root
                let data = try await Task.detached(priority: .userInitiated) {
                    try RustBridge.shared.get().request(root: root, command: "voice-choose", arguments: ["planID": planID, "targetID": candidate.id])
                }.value
                let chosen = try JSONDecoder().decode(VoicePlan.self, from: data)
                plan = chosen
                if chosen.reviewRequired == true { prepareReview(chosen) }
                else { try await apply(chosen, generation: current) }
            } catch { phase = .editing; message = error.localizedDescription }
        }
    }
    private func prepareReview(_ value: VoicePlan) {
        plan = value
        selectedTargetIDs = Set((value.candidates ?? []).filter { $0.selected == true }.map(\.id))
        reviewText = value.text ?? ""
        message = nil; phase = .reviewing
    }
    var canConfirmReview: Bool {
        guard phase == .reviewing, let plan else { return false }
        let needsText = ["appendTaskContext", "appendTaskContexts", "appendTask"].contains(plan.action ?? "")
        return !selectedTargetIDs.isEmpty && (!needsText || !reviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && reviewText.utf8.count <= 20_000
    }
    func toggleReviewTarget(_ candidate: VoiceCandidate, selected: Bool) {
        guard phase == .reviewing, (plan?.candidates ?? []).contains(where: { $0.id == candidate.id }) else { return }
        if selected {
            if plan?.selectionMode == "single" { selectedTargetIDs = [candidate.id] }
            else { selectedTargetIDs.insert(candidate.id) }
        } else { selectedTargetIDs.remove(candidate.id) }
    }
    func confirmReview() {
        guard let store, let plan, canConfirmReview, !store.busy else { return }
        guard store.isFeatureEnabled(.assistant) else { store.openSettings("features"); return }
        generation = UUID(); let current = generation
        phase = .applying; store.beginJob(id: nil); store.canCancelJob = false
        store.progressText = L("Сохраняю поручение…")
        task = Task {
            defer { if current == generation { store.endJob() } }
            do { try await apply(plan, generation: current, confirmed: true) }
            catch {
                guard current == generation else { return }
                phase = .reviewing; message = error.localizedDescription
            }
        }
    }
    private func apply(_ plan: VoicePlan, generation current: UUID, confirmed: Bool = false) async throws {
        guard let store, let id = plan.planID, let operation = plan.operationID else { throw AppError.message(L("Поручение не готово к выполнению.")) }
        guard store.isFeatureEnabled(.assistant) else { throw AppError.message(L("Включите помощника в настройках → Возможности.")) }
        phase = .applying; store.canCancelJob = false
        guard flushDraft() else { throw AppError.message(L("Не удалось сохранить состояние поручения. Повторите попытку.")) }
        let root = store.root
        var arguments: [String: Any] = ["planID": id, "operationID": operation]
        if plan.reviewRequired == true {
            guard confirmed else { throw AppError.message(L("Сначала проверьте изменения и подтвердите их.")) }
            arguments["confirmed"] = true
            arguments["selectedTargetIDs"] = selectedTargetIDs.sorted()
            arguments["text"] = reviewText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let request = arguments
        let data = try await Task.detached(priority: .userInitiated) {
            try RustBridge.shared.get().request(root: root, command: "voice-apply", arguments: request)
        }.value
        guard current == generation else { return }
        result = try JSONDecoder().decode(VoiceResult.self, from: data)
        phase = .result; refresh()
        if ["openTask", "openCard", "openNote", "openMeeting"].contains(plan.action ?? "") { openResult() }
    }
    func undo() {
        guard let store, let result, result.canUndo, !store.busy else { return }
        phase = .applying; store.beginJob(id: nil); store.canCancelJob = false
        store.progressText = L("Отменяю изменение…")
        let root = store.root
        task = Task {
            defer { store.endJob() }
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try RustBridge.shared.get().request(root: root, command: "voice-undo", arguments: ["operationID": result.operationID])
                }.value
                self.result = nil; plan = nil; interruptedPlanID = nil; interruptedOperationID = nil
                phase = .editing; message = L("Изменение отменено."); refresh()
            } catch { phase = .result; message = error.localizedDescription }
        }
    }
    func openResult() {
        guard let store, !isWorking, let target = result?.target else { return }
        if target.kind == "librarySource", let source = target.source {
            openLibraryResult(source); return
        }
        switch target.kind {
        case "task": store.openTask(id: target.id)
        case "trash": store.librarySection = "trash"
        case "meeting": store.librarySection = "meetings"; store.selection = target.meetingID ?? target.id; store.loadSelection()
        case "cards": store.librarySection = "cards"; store.selection = target.meetingID ?? target.id; store.loadSelection()
        default:
            store.librarySection = "inbox"; store.notes.selectedNoteID = target.id; store.notes.highlightedNoteID = target.id
        }
        isPresented = false
    }
    private func openLibraryResult(_ source: KnowledgeSource) {
        guard let store, !isWorking, knowledgeOpeningID == nil else { return }
        let current = generation, root = store.root
        knowledgeOpeningID = source.id
        task = Task {
            do {
                let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(source))
                let valid = try await Task.detached(priority: .userInitiated) {
                    struct Validation: Decodable { var valid: Bool }
                    let data = try RustBridge.shared.get().request(root: root, command: "knowledge-validate-source", arguments: ["source": value])
                    return try JSONDecoder().decode(Validation.self, from: data).valid
                }.value
                guard current == generation, isPresented else { return }
                knowledgeOpeningID = nil
                guard valid else { throw AppError.message(L("Источник изменился. Повторите поиск.")) }
                try store.revealKnowledgeSource(source, calendar: nil)
                dismiss()
            } catch {
                guard current == generation, isPresented else { return }
                knowledgeOpeningID = nil; message = error.localizedDescription
            }
        }
    }

    /// Citation routing is allowed only for a source in the current answer,
    /// after Rust has checked its fingerprint against the current library.
    func openKnowledgeSource(_ source: KnowledgeSource) {
        guard let store, !isWorking, phase == .result, knowledgeOpeningID == nil,
              !staleKnowledgeSourceIDs.contains(source.id),
              knowledgeAnswer?.sources.contains(source) == true else { return }
        let current = generation, root = store.root, folderID = context["folderID"] as? String
        let materialsOnly = knowledgeMaterialsOnly
        if materialsOnly, store.folderSelection != folderID || !store.isFeatureEnabled(.knowledgeBase) || !store.activeSettings.features.assistant {
            message = L("Источник изменился или больше недоступен. Задайте вопрос ещё раз."); return
        }
        let calendar = source.kind == "calendar" ? store.calendar.knowledgeSnapshot(question: text, includingEventIDs: Set([source.eventID].compactMap { $0 })) : nil
        knowledgeOpeningID = source.id; message = nil
        task = Task {
            do {
                let valid = try await Task.detached(priority: .userInitiated) {
                    try AppStore.knowledgeSourceIsCurrent(source, root: root, folderID: folderID, calendar: calendar,
                                                          materialsOnly: materialsOnly)
                }.value
                guard current == generation, !Task.isCancelled, isPresented, store.root == root,
                      knowledgeAnswer?.sources.contains(source) == true else { return }
                knowledgeOpeningID = nil
                if materialsOnly, store.folderSelection != folderID || !store.isFeatureEnabled(.knowledgeBase) || !store.activeSettings.features.assistant {
                    message = L("Источник изменился или больше недоступен. Задайте вопрос ещё раз."); return
                }
                guard valid else {
                    staleKnowledgeSourceIDs.insert(source.id)
                    message = L("Источник изменился или больше недоступен. Задайте вопрос ещё раз.")
                    return
                }
                isNavigatingJarvisSource = true
                defer { isNavigatingJarvisSource = false }
                try store.revealKnowledgeSource(source, calendar: calendar)
                dismiss()
            } catch {
                guard current == generation, isPresented else { return }
                knowledgeOpeningID = nil; message = error.localizedDescription
            }
        }
    }

    func retryKnowledgeQuestion() {
        guard let store, !isWorking, !store.busy, phase == .result, knowledgeOpeningID == nil,
              knowledgeAnswer != nil, !staleKnowledgeSourceIDs.isEmpty else { return }
        if knowledgeMaterialsOnly {
            materialQuestionContinuation = !previousQuestions.isEmpty
            performJarvisKnowledgeQuestion(text, store: store)
        } else {
            editCommand()
            perform()
        }
    }

    func cancelWork() {
        guard let store, isWorking else { return }
        // Applying is a short atomic mutation. Do not announce cancellation
        // while a committed operation may already exist; it remains undoable.
        guard phase != .applying else { return }
        #if DEBUG
        dictationStopFailureForChecks = nil
        #endif
        let previousPhase = phase
        generation = UUID(); task?.cancel(); phase = .editing; knowledgeAnswer = nil; knowledgeOpeningID = nil
        projectBrief = nil; projectBriefNeedsRefresh = false
        jarvisSemanticSearch.cancel()
        jarvisMatches = nil; jarvisSemantic = nil; jarvisOpeningID = nil
        jarvisReadScope = nil; knowledgeMaterialsOnly = false
        if materialQuestionContinuation { previousQuestions = []; materialQuestionContinuation = false; _ = flushDraft() }
        if [.authorizing, .capturing].contains(previousPhase) { store.cancelJob() }
        if previousPhase == .capturing { capture.discard() }
        message = L("Остановлено. Текст поручения сохранён.")
        // Keep the global reservation until the underlying service exits.
        let pending = task
        task = Task {
            await pending?.value; capture.discard()
            if [.authorizing, .capturing].contains(previousPhase) { store.endJob() }
        }
    }
    private func scheduleDraftSave() {
        draftSaveTask?.cancel()
        draftSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            _ = self?.flushDraft()
        }
    }
    @discardableResult func flushDraft() -> Bool {
        draftSaveTask?.cancel(); draftSaveTask = nil
        guard let store else { return true }
        let value = VoiceDraftRecord(text: phase == .result ? "" : text, contextLabel: contextLabel,
            meetingID: context["meetingID"] as? String, noteID: context["noteID"] as? String, taskID: context["taskID"] as? String,
            planID: plan?.planID ?? interruptedPlanID, operationID: plan?.operationID ?? interruptedOperationID,
            folderID: context["folderID"] as? String, folderScopeCaptured: context.keys.contains("folderID"), projectID: context["projectID"] as? String, selectedTargetIDs: phase == .reviewing || phase == .applying ? selectedTargetIDs.sorted() : nil,
            reviewText: phase == .reviewing || phase == .applying ? reviewText : nil,
            previousQuestions: previousQuestions.isEmpty ? nil : previousQuestions,
            materialQuestionContinuation: materialQuestionContinuation && phase != .result ? true : nil,
            restartOfJobID: phase == .result ? nil : restartOfJobID)
        do { try store.write(value, store.root.appendingPathComponent("voice-draft.json")); return true }
        catch { message = L("Не удалось сохранить поручение. Оставьте панель открытой и повторите сохранение."); return false }
    }
    #if DEBUG
    var selectedContextForChecks: [String: String] { context.compactMapValues { $0 as? String } }
    func seedPreview(_ state: String) {
        contextLabel = "Пилот для отдела закупок"; isPresented = true
        text = "К задаче про договор добавь: проверить условия оплаты"
        knowledgeAnswer = nil; result = nil; plan = nil
        if state == "voice-answer" {
            text = "Что нужно подготовить к запуску пилота?"; contextLabel = "Вся библиотека"
            knowledgeAnswer = KnowledgeAnswer(title: "Подготовка к пилоту", paragraphs: [
                KnowledgeParagraph(text: "Проверить условия оплаты и согласовать договор с закупками.", sourceIDs: ["task-contract"]),
                KnowledgeParagraph(text: "До запуска нужен доступ к тестовому стенду. На обсуждении отдельно договорились проверить права на выгрузку.", sourceIDs: ["note-access"]),
                KnowledgeParagraph(text: "Промежуточные результаты обсудим в четверг в 10:00.", sourceIDs: ["calendar-review"])
            ], sources: [
                KnowledgeSource(id: "task-contract", kind: "task", title: "Согласовать договор", excerpt: "Проверить условия оплаты и согласовать договор с закупками.", taskID: "preview-task", sourceFingerprint: "preview"),
                KnowledgeSource(id: "note-access", kind: "note", title: "Доступ к стенду", excerpt: "Для пилота нужен доступ к тестовому стенду. Проверить права на выгрузку.", noteID: "preview-note", sourceFingerprint: "preview"),
                KnowledgeSource(id: "calendar-review", kind: "calendar", title: "Промежуточные результаты", excerpt: "Четверг, 10:00–11:00 · Рабочий", eventID: "project-checkpoint", sourceFingerprint: "preview")
            ])
            phase = .result
        }
        else if state == "voice-result" {
            result = VoiceResult(operationID: "preview", title: "Дополнена задача «Согласовать договор»", detail: "Проверить условия оплаты.", target: VoiceTarget(kind: "task", id: "preview-task"), canUndo: true)
            phase = .result
        }
    }
    #endif
    private func refresh() {
        guard let store else { return }
        store.notes.reload(); store.notes.loadTasks(); store.reloadLibrary()
        if let id = store.selection { store.refreshResults(id) }
    }
}

extension AppStore {
    func presentVoice() { voice.present() }
    func confirmVoiceUpload() -> Bool {
        guard !isPreview else { return false }
        let alert = NSAlert(); alert.messageText = L("Распознать диктовку в облаке?")
        alert.informativeText = LF("Аудио поручения будет отправлено на {0}\nМодель: {1}", arguments: [String(describing: settings.resolvedSpeechEndpoint), String(describing: settings.speechCloudModel)])
        alert.addButton(withTitle: L("Продолжить")); alert.addButton(withTitle: L("Отмена"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
