#if DEBUG
import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import AppKit
import CryptoKit
import SwiftUI

@MainActor
enum ProjectBriefNativeChecks {
    static func run() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard ProcessInfo.processInfo.arguments.contains("--preview"), let path = environment["POSLE_DATA_DIR"],
              let library = environment["POSLE_RUST_LIBRARY"], FileManager.default.fileExists(atPath: library) else {
            throw AppError.message("Disposable preview and Rust library required")
        }
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard ["/private/tmp", "/tmp"].contains(root.deletingLastPathComponent().path),
              root.lastPathComponent.hasPrefix("posle-native-check-") else {
            throw AppError.message("Disposable library required")
        }
        let store = AppStore(preview: true, executor: { _, _, _ in
            throw AppError.message("Project briefing must not run a background job")
        })
        guard store.root.resolvingSymlinksInPath() == root else { throw AppError.message("Project brief fixture root mismatch") }
        store.settings.features.knowledgeBase = true
        store.settings.features.tasks = true
        store.settings.features.assistant = false
        store.settings.features.semanticSearch = false
        let folderID = "brief-client"
        let otherFolderID = "brief-other-client"
        let project = "Пилот"
        let command = LF("Подготовь к созвону по проекту «{0}»", arguments: [project])
        guard store.saveSettings(),
              store.notes.saveFolder(LibraryFolder(id: folderID, name: "Первый клиент")) != nil,
              store.notes.saveFolder(LibraryFolder(id: otherFolderID, name: "Другой клиент")) != nil else {
            throw AppError.message("Could not save project brief settings and folders")
        }

        func request(_ command: String, _ arguments: [String: Any] = [:]) throws -> Data {
            try RustBridge.shared.get().request(root: root, command: command, arguments: arguments)
        }
        let meetingID = "brief-pilot"
        let otherMeetingID = "brief-pilot-other-folder"
        let neighborMeetingID = "brief-other-project"
        let decisionText = "На пилот согласовали пять тестовых мест."
        let segmentID = 7
        let start = 10.0
        func writeTranscript(_ id: String, text: String) throws -> URL {
            let transcript = Transcript(duration: 16, segments: [
                Segment(id: segmentID, start: start, end: 16, speaker: "speaker_1", text: text)
            ], warnings: [], model: "fixture")
            let url = store.meetingDirectory(id).appendingPathComponent("transcript.json")
            try store.write(transcript, url)
            return url
        }
        func meeting(_ id: String, title: String, project: String, folder: String, decision: String,
                     daysAgo: Double) throws -> [URL] {
            let directory = store.meetingDirectory(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var meeting = Meeting(title: title, source: "fixture.wav", status: "ready")
            meeting.id = id
            meeting.duration = 16
            meeting.createdAt = Date().timeIntervalSince1970 - daysAgo * 86_400
            let metadata = directory.appendingPathComponent("meta.json")
            try store.write(meeting, metadata)
            let transcript = try writeTranscript(id, text: decision)
            let fingerprint = SHA256.hash(data: try Data(contentsOf: transcript)).map { String(format: "%02x", $0) }.joined()
            let summary: [String: Any] = [
                "overview": decision, "cards": [], "provider": "fixture", "model": "fixture", "warnings": [],
                "generatedAt": meeting.createdAt + 16, "sourceFingerprint": fingerprint,
                "items": [["kind": "decision", "text": decision, "owner": "", "due": "", "segmentIDs": [segmentID]]]
            ]
            _ = try request("write", ["path": "meetings/" + id + "/summary.json", "value": summary])
            guard store.notes.saveContext(MeetingContext(meetingID: id, folderID: folder, project: project)) else {
                throw AppError.message("Could not save meeting project and folder for " + id)
            }
            return [metadata, transcript, directory.appendingPathComponent("summary.json")]
        }
        let files = try meeting(meetingID, title: "Пилот · предыдущий созвон", project: project, folder: folderID,
                                decision: decisionText, daysAgo: 3)
            + meeting(otherMeetingID, title: "Пилот · другой клиент", project: project, folder: otherFolderID,
                      decision: "Другой клиент согласовал шесть мест.", daysAgo: 1)
            + meeting(neighborMeetingID, title: "Пилот · соседний проект", project: "Пилот 2", folder: folderID,
                      decision: "В соседнем проекте согласовали семь мест.", daysAgo: 2)
        let taskID = "brief-open-task"
        let noteID = "brief-attached-note"
        guard store.notes.save(CapturedNote(id: taskID, text: "Марина проверит доступы перед созвоном.", kind: "task",
                                           meetingID: meetingID, owner: "Марина", due: "2026-12-10", title: "Проверить доступы")) != nil,
              store.notes.save(CapturedNote(id: "brief-closed-task", text: "Список участников уже отправлен.", kind: "task",
                                           meetingID: meetingID, completed: true, title: "Отправить список")) != nil,
              store.notes.save(CapturedNote(id: "brief-other-task", text: "Смета другого клиента.", kind: "task",
                                           meetingID: otherMeetingID, title: "Проверить смету")) != nil,
              store.notes.save(CapturedNote(id: "brief-neighbor-task", text: "Тесты для соседнего проекта.", kind: "task",
                                           meetingID: neighborMeetingID, title: "Запустить соседний тест")) != nil,
              store.notes.save(CapturedNote(id: noteID, text: "Вопрос к созвону: нужна ли отдельная учётная запись?",
                                           meetingID: meetingID, title: "Вопрос про доступ")) != nil,
              store.notes.save(CapturedNote(id: "brief-unlinked-note", text: "Заметка о пилоте без связи со встречей.",
                                           title: "Заметка без связи", folderID: folderID)) != nil else {
            throw AppError.message("Could not save the project brief task and note fixtures")
        }
        store.reloadLibrary()
        store.librarySection = "meetings"
        store.folderSelection = folderID

        func loadBrief(in folder: String) async throws -> JarvisProjectBrief {
            try await JarvisProjectBrief.load(root: root, folderID: folder, project: project)
        }
        func validate(_ source: KnowledgeSource) async throws -> Bool {
            try await JarvisProjectBrief.validate(source, root: root, folderID: folderID, project: project)
        }
        let original = try await loadBrief(in: folderID)
        guard original.project == project, !original.partial,
              let lastMeeting = original.lastMeeting, lastMeeting.meetingID == meetingID,
              original.decisions.count == 1, let decision = original.decisions.first,
              decision.meetingID == meetingID, decision.itemIndex == 0, decision.segmentID == segmentID, decision.start == start,
              decision.excerpt.contains(decisionText),
              original.openTasks.count == 1, let task = original.openTasks.first, task.taskID == "manual:" + taskID,
              original.notes.count == 1, let note = original.notes.first, note.noteID == noteID,
              try await validate(lastMeeting), try await validate(decision), try await validate(task), try await validate(note) else {
            throw AppError.message("Project brief did not isolate the exact project's live sources in the active folder")
        }
        // Opening the briefing only changes current navigation.
        let notesBefore = try request("notes-list")
        let libraryBefore = try files.map { try Data(contentsOf: $0) }
        let knowledgeBefore = try request("kb-snapshot")

        let host = NSHostingView(rootView: MainView().environmentObject(store))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 1040, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let accessibility = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let originalAX = NSApp.accessibilityAttributeValue(accessibility)
        NSApp.accessibilitySetValue(true, forAttribute: accessibility)
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            NSApp.accessibilitySetValue(originalAX, forAttribute: accessibility)
        }

        func contains(_ identifier: String) -> Bool { NativeTabNavigation.contains(identifier, in: host) }
        func enabled(_ identifier: String) -> Bool {
            NativeTabNavigation.nodes(in: host).contains { $0.identifier == identifier && $0.enabled }
        }
        func wait(_ message: @autoclosure () -> String, _ condition: () -> Bool) async throws {
            for _ in 0..<600 {
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AppError.message(message())
        }
        func press(_ identifier: String) async throws {
            try await wait("Project brief control unavailable: " + identifier) { enabled(identifier) }
            try NativeTabNavigation.press(identifier, in: host)
        }
        func capture(_ name: String) throws {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw AppError.message("Project brief screenshot unavailable") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw AppError.message("Project brief PNG unavailable") }
            try png.write(to: root.appendingPathComponent(name), options: .atomic)
        }

        let panel = "jarvis.project-brief"
        let decisionRow = panel + ".decision." + decision.id
        let taskRow = panel + ".task." + task.id
        let noteRow = panel + ".note." + note.id
        func awaitBrief() async throws {
            try await wait("Jarvis did not present a scoped project brief: " + (store.voice.message ?? "")) {
                contains(panel) && enabled(decisionRow) && enabled(taskRow) && enabled(noteRow)
            }
            let prefix = panel + "."
            let visibleSources = Set(NativeTabNavigation.nodes(in: host).compactMap(\.identifier).filter { id in
                ["decision.", "task.", "note.", "meeting."].contains { id.hasPrefix(prefix + $0) }
            })
            guard visibleSources == [decisionRow, taskRow, noteRow], store.voice.projectBrief?.project == project,
                  store.folderSelection == folderID, store.jobs.jobs.isEmpty else {
                throw AppError.message("The native brief included out-of-scope sources or started a model job")
            }
        }
        func enter(_ text: String) async throws {
            let input = "voice-command-text"
            try await wait("Jarvis input unavailable") { contains(input) }
            if let field = NativeTabNavigation.nodes(in: host).filter({ $0.identifier == input }).compactMap({
                $0.object as? NSTextField ?? ($0.object as? NSCell)?.controlView as? NSTextField
            }).first {
                window.makeFirstResponder(field)
            } else {
                try NativeTabNavigation.click(input, in: host, window: window)
            }
            try await wait("Project brief input did not receive focus") { window.firstResponder is NSTextView }
            guard let editor = window.firstResponder as? NSTextView else { throw AppError.message("Jarvis editor unavailable") }
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            try await wait("Jarvis did not accept its input") { store.voice.text == text }
        }
        func ask() async throws {
            try await press("voice.open")
            try await enter(command)
            guard !contains(panel), store.jobs.jobs.isEmpty else { throw AppError.message("Editing the command started a briefing") }
            try await press("jarvis.submit")
            try await awaitBrief()
        }
        func closeJarvis() async throws {
            try await press("jarvis.close")
            try await wait("Jarvis did not close") { !store.voice.isPresented && !contains(panel) }
        }

        try await press("folder.select.all")
        try await wait("The library did not switch to All Folders") { store.folderSelection == nil }
        try await press("voice.open")
        try await enter(command)
        try await press("jarvis.submit")
        try await wait("An ambiguous project must ask for a folder before showing material") {
            !contains(panel) && store.voice.projectBrief == nil && contains("voice-command-text") && store.voice.text == command
                && store.voice.message == L("Проект есть в нескольких папках. Выберите папку для брифа.")
        }
        try await press("folder.select." + folderID)
        try await wait("Choosing a folder lost the original briefing request") { store.folderSelection == folderID && store.voice.text == command }
        try await press("jarvis.submit")
        try await awaitBrief()
        try capture("project-brief.png")
        store.settings.features.tasks = false
        guard store.saveSettings() else { throw AppError.message("Could not disable Tasks for the brief fixture") }
        try await wait("Disabling Tasks left the old task visible in the brief") {
            !contains(taskRow) && store.voice.projectBrief == nil && contains("voice-command-text") && store.voice.text == command
                && store.voice.message == L("Настройки задач изменились. Подготовьте бриф заново.")
        }
        try await press("jarvis.submit")
        try await wait("A fresh brief did not respect current Tasks settings") {
            contains(panel) && enabled(decisionRow) && enabled(noteRow) && !contains(taskRow)
                && store.voice.projectBrief?.openTasks.isEmpty == true
        }
        store.settings.features.tasks = true
        guard store.saveSettings() else { throw AppError.message("Could not enable Tasks for the brief fixture") }
        store.settings.features.knowledgeBase = false
        guard store.saveSettings() else { throw AppError.message("Could not disable Knowledge for the brief fixture") }
        try await wait("Disabling Knowledge exposed an obsolete brief or lost the editable command") {
            !contains(panel) && !contains(decisionRow) && !contains(taskRow) && !contains(noteRow)
                && store.voice.projectBrief == nil && contains("voice-command-text") && store.voice.text == command
                && store.voice.message == L("Включите базу знаний в настройках → Возможности.")
        }
        store.settings.features.knowledgeBase = true
        guard store.saveSettings() else { throw AppError.message("Could not enable Knowledge for the brief fixture") }
        try await press("jarvis.submit")
        try await awaitBrief()
        try await press(decisionRow)
        try await wait("The decision did not open its exact transcript segment") {
            !store.voice.isPresented && store.librarySection == "meetings" && store.selection == meetingID
                && store.tab == "transcript" && store.navigationTarget?.segmentID == segmentID
        }
        try await press("library.contexts")
        try await press("contexts.project-brief")
        try await awaitBrief()
        try await press(taskRow)
        try await wait("The project brief did not open the exact task") {
            !store.voice.isPresented && store.librarySection == "tasks" && store.notes.selectedTaskID == task.taskID
        }
        guard store.folderSelection == folderID, try request("notes-list") == notesBefore,
              try request("kb-snapshot") == knowledgeBefore, try files.map({ try Data(contentsOf: $0) }) == libraryBefore else {
            throw AppError.message("Preparing or following the project brief changed canonical library data")
        }
        print("PASS: Jarvis and the Projects action brief the exact scoped project and open the canonical decision and open task without a model")

        try await ask()
        _ = try writeTranscript(meetingID, text: "Уточнили: число тестовых мест ещё не утверждено.")
        guard try await !validate(decision) else { throw AppError.message("Rust accepted a changed decision citation") }
        try await press(decisionRow)
        try await wait("Stale source did not offer to refresh the project brief") { enabled(panel + ".retry") }
        guard store.voice.isPresented, store.librarySection == "tasks", store.notes.selectedTaskID == task.taskID,
              store.folderSelection == folderID else {
            throw AppError.message("A stale project brief citation navigated away or changed its folder")
        }
        try await press(panel + ".retry")
        let refreshed = try await loadBrief(in: folderID)
        guard let fallbackMeeting = refreshed.lastMeeting, fallbackMeeting.meetingID == meetingID else {
            throw AppError.message("Refreshing the brief did not retain the last eligible meeting")
        }
        try await wait("Refreshing the project brief kept an invalid decision or lost the task") {
            contains(panel) && enabled(taskRow) && enabled(noteRow) && !contains(decisionRow)
                && enabled(panel + ".meeting." + fallbackMeeting.id)
        }
        guard refreshed.decisions.isEmpty, refreshed.openTasks.first?.taskID == task.taskID,
              try request("notes-list") == notesBefore, try request("kb-snapshot") == knowledgeBefore,
              store.folderSelection == folderID, store.jobs.jobs.isEmpty else {
            throw AppError.message("Refreshing the stale project brief changed the library, scope or job queue")
        }
        print("PASS: the stale decision remains unopened and Refresh prepares the same project again with current sources")

        try await press("folder.select." + otherFolderID)
        try await wait("Folder switch kept the old brief or discarded the command") {
            store.folderSelection == otherFolderID && store.voice.projectBrief == nil && !contains(panel)
                && !contains(taskRow) && !contains(noteRow) && contains("voice-command-text") && store.voice.text == command
        }
        let other = try await loadBrief(in: otherFolderID)
        guard let otherDecision = other.decisions.first, otherDecision.meetingID == otherMeetingID,
              let otherTask = other.openTasks.first, otherTask.taskID == "manual:brief-other-task",
              !other.contains(task), !other.contains(note) else {
            throw AppError.message("The second folder did not resolve its own instance of the same project")
        }
        try await press("jarvis.submit")
        try await wait("The original command did not resolve in the new folder") {
            enabled(panel + ".decision." + otherDecision.id) && enabled(panel + ".task." + otherTask.id)
                && !contains(taskRow) && !contains(noteRow)
        }
        try await closeJarvis()
        try await press("voice.open")
        try await wait("Reopening Jarvis showed the previous brief instead of a fresh input") {
            contains("voice-command-text") && store.voice.text.isEmpty && store.voice.projectBrief == nil && !contains(panel)
        }

        let unrelatedDraft = "Уточнить бюджет перед пятницей"
        try await enter(unrelatedDraft)
        try await closeJarvis()
        let draftURL = root.appendingPathComponent("voice-draft.json")
        let savedDraft = try Data(contentsOf: draftURL)
        let savedFields = try JSONSerialization.jsonObject(with: savedDraft) as? [String: Any]
        guard savedFields?["text"] as? String == unrelatedDraft else {
            throw AppError.message("Closing Jarvis did not save its unfinished input")
        }
        try await press("library.contexts")
        try await press("contexts.project-brief")
        try await wait("Opening the brief from Projects overwrote an unrelated draft") {
            contains("voice-command-text") && store.voice.text == unrelatedDraft && store.voice.projectBrief == nil
                && store.voice.message == L("Завершите текущее поручение, чтобы открыть бриф.")
        }
        guard try Data(contentsOf: draftURL) == savedDraft, try request("notes-list") == notesBefore,
              try request("kb-snapshot") == knowledgeBefore, store.jobs.jobs.isEmpty else {
            throw AppError.message("The Projects action rewrote the saved draft, library or job queue")
        }
        print("PASS: an ambiguous project asks for a folder, feature and folder changes clear the brief, reopening starts fresh, and Projects preserves an unrelated draft")
    }
}
#endif
