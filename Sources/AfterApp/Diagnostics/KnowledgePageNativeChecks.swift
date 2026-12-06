#if DEBUG
import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import AppKit
import SwiftUI

@MainActor
enum KnowledgePageNativeChecks {
    static func run() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard ProcessInfo.processInfo.arguments.contains("--preview"),
              let path = environment["POSLE_DATA_DIR"] else {
            throw AppError.message("Disposable preview required")
        }
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard ["/private/tmp", "/tmp"].contains(root.deletingLastPathComponent().path),
              root.lastPathComponent.hasPrefix("posle-native-check-") else {
            throw AppError.message("Disposable library required")
        }
        let folderID = "kb-page-pilot"
        let otherFolderID = "kb-page-other-folder"
        let noteID = "kb-page-note"
        let outsideNoteID = "kb-page-outside"
        let meetingID = "kb-page-meeting"
        let noteTitle = "Решения по первой партии"
        let meetingTitle = "Обсуждение первой партии"
        let question = "Что решили про терракоту?"
        let followUp = "Что именно?"
        let query = "терракота"
        let answerTitle = "Цвет для пилота"
        let noteExcerpt = "Для первой партии выбрали терракоту."
        let transcriptExcerpt = "Для запуска утвердили терракоту."
        struct Sources: Decodable { let sources: [KnowledgeSource] }
        func sources(arguments: [String: Any]) throws -> Sources {
            let data = try RustBridge.shared.get().request(root: root, command: "knowledge-search", arguments: arguments)
            return try JSONDecoder().decode(Sources.self, from: data)
        }
        let store = AppStore(preview: true, executor: { job, cancellation, _ in
            guard job.kind == "voice-plan", let input = job.config.input,
                  let request = try JSONSerialization.jsonObject(with: input) as? [String: Any],
                  request["questionOnly"] as? Bool == true, request["materialsOnly"] as? Bool == true,
                  let text = request["text"] as? String, [question, followUp].contains(text),
                  request["folderID"] as? String == folderID,
                  request["calendar"] == nil else {
                throw AppError.message("The question crossed the wrong queue boundary or scope")
            }
            if text == followUp {
                guard request["previousQuestions"] as? [String] == [question],
                      (request["query"] as? [String])?.last == JarvisNavigation.questionSearchPhrase(question) else {
                    throw AppError.message("The refinement lost its material scope or preceding topic")
                }
            }
            if cancellation.isCancelled { throw CancellationError() }
            // Mock synthesis at the executor. Retrieve actual Rust source DTOs
            // so that clicking a citation uses normal freshness validation.
            let data = try RustBridge.shared.get().request(root: root, command: "knowledge-search", arguments: request)
            let sources = try JSONDecoder().decode(Sources.self, from: data).sources
            guard let note = sources.first(where: { $0.noteID == noteID }),
                  let transcript = sources.first(where: { $0.meetingID == meetingID && $0.segmentID == 7 }),
                  sources.allSatisfy({ $0.noteID == noteID || $0.meetingID == meetingID }) else {
                throw AppError.message("Canonical retrieval missed the scoped note or transcript")
            }
            let answer = KnowledgeAnswer(title: answerTitle, paragraphs: [
                KnowledgeParagraph(text: noteExcerpt, sourceIDs: [note.id, transcript.id])
            ], sources: [note, transcript])
            var event = WorkerEvent(event: "done")
            event.voicePlan = VoicePlan(status: "answered", title: answer.title, detail: "", knowledgeAnswer: answer)
            return event
        })
        store.settings.features.knowledgeBase = true
        store.settings.features.assistant = false
        guard store.saveSettings(),
              store.notes.saveFolder(LibraryFolder(id: folderID, name: "Пилот")) != nil,
              store.notes.saveFolder(LibraryFolder(id: otherFolderID, name: "Другая папка")) != nil,
              var note = store.notes.save(CapturedNote(id: noteID,
                text: noteExcerpt, title: noteTitle, folderID: folderID)),
              store.notes.save(CapturedNote(id: outsideNoteID, text: "Терракота", title: "Заметка вне папки",
                                           folderID: otherFolderID)) != nil else {
            throw AppError.message("Could not save search fixtures")
        }
        var meeting = Meeting(title: meetingTitle, source: "fixture.wav", status: "transcribed")
        meeting.id = meetingID
        let directory = store.meetingDirectory(meetingID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try store.write(meeting, directory.appendingPathComponent("meta.json"))
        try store.write(Transcript(duration: 21, segments: [
            Segment(id: 7, start: 10, end: 16, speaker: "speaker_1", text: transcriptExcerpt),
            Segment(id: 8, start: 16, end: 21, speaker: "speaker_1", text: "Перечитайте решения по первой партии перед пятницей.")
        ], warnings: [], model: "fixture"), directory.appendingPathComponent("transcript.json"))
        store.reloadLibrary()
        guard store.notes.assignMeetingFolder(meetingID, folderID: folderID) else {
            throw AppError.message("Could not scope the meeting fixture")
        }
        let hits = try RustBridge.shared.get().request(root: root, command: "search", arguments: [
            "query": noteTitle, "scope": "all", "folderID": folderID
        ])
        let titleMatches = try JSONDecoder().decode(SearchResponse.self, from: hits).hits
        guard titleMatches.contains(where: { $0.noteID == noteID && $0.materialTitle == noteTitle }),
              titleMatches.contains(where: { $0.meetingID == meetingID && $0.segmentIDs == [8] }) else {
            throw AppError.message("The exact-title fixture must compete with a transcript text match")
        }
        let expected = try sources(arguments: [
            "text": question, "query": query, "folderID": folderID, "materialsOnly": true
        ]).sources
        guard let noteSource = expected.first(where: { $0.noteID == noteID }),
              let transcriptSource = expected.first(where: { $0.meetingID == meetingID && $0.segmentID == 7 }),
              transcriptSource.start == 10 else {
            throw AppError.message("Knowledge sources did not include both canonical citations and the transcript timestamp")
        }
        let noteCitation = "knowledge.source." + noteSource.id
        let transcriptCitation = "knowledge.source." + transcriptSource.id
        store.librarySection = "meetings"
        store.folderSelection = folderID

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
        func rowLabels(_ identifier: String) -> [String] {
            NativeTabNavigation.nodes(in: host).filter { $0.identifier == identifier }.compactMap { node in
                let selector = NSSelectorFromString("accessibilityLabel")
                let label = (node.object as? any NSAccessibilityProtocol)?.accessibilityLabel()
                    ?? (node.object.responds(to: selector) ? node.object.perform(selector)?.takeUnretainedValue() as? String : nil)
                return label ?? node.value
            }
        }
        func wait(_ message: @autoclosure () -> String, _ condition: () -> Bool) async throws {
            for _ in 0..<600 {
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AppError.message(message())
        }
        func enter(_ value: String, in identifier: String) async throws {
            try await wait("Could not find " + identifier) { contains(identifier) }
            if let node = NativeTabNavigation.nodes(in: host).first(where: { $0.identifier == identifier }),
               let field = node.object as? NSTextField ?? (node.object as? NSCell)?.controlView as? NSTextField {
                window.makeFirstResponder(field)
            } else {
                try NativeTabNavigation.click(identifier, in: host, window: window)
            }
            try await wait("The input did not receive focus") { window.firstResponder is NSTextView }
            guard let editor = window.firstResponder as? NSTextView else { throw AppError.message("Input editor missing") }
            editor.selectAll(nil)
            editor.insertText(value, replacementRange: editor.selectedRange())
        }
        func capture(_ name: String) throws {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: root.appendingPathComponent(name))
        }

        let launcher = "voice.open"
        let input = "voice-command-text"
        let submit = "jarvis.submit"
        func openJarvis() async throws {
            try await wait("Jarvis launcher is unavailable") { enabled(launcher) }
            try NativeTabNavigation.press(launcher, in: host)
            try await wait("Jarvis did not show its compact input") { store.voice.isPresented && contains(input) }
        }
        func prepareRequest(_ request: String) async throws {
            try await openJarvis()
            try await enter(request, in: input)
            try await wait("Typing did not enable the Jarvis submit action") {
                enabled(submit) && store.voice.text == request
            }
        }
        func request(_ text: String) async throws {
            try await prepareRequest(text)
            try NativeTabNavigation.press(submit, in: host)
        }
        func navigate(_ identifier: String) async throws {
            try await wait("Native destination control is unavailable: " + identifier) { enabled(identifier) }
            try NativeTabNavigation.press(identifier, in: host)
        }
        let manualNote = "knowledge.material.note:" + noteID
        let notesMatch = "jarvis.hit.manual:" + noteID
        let transcriptMatch = "jarvis.hit." + meetingID + ":segment-7"
        let outsideMatch = "jarvis.hit.manual:" + outsideNoteID

        try await prepareRequest("Открой базу знаний")
        guard store.librarySection == "meetings", store.jobs.jobs.isEmpty else {
            throw AppError.message("Typing in Jarvis ran a command without submission")
        }
        try capture("jarvis-input.png")
        try NativeTabNavigation.press(submit, in: host)
        try await wait("Jarvis did not navigate to Knowledge") {
            !store.voice.isPresented && store.librarySection == "knowledge" && contains(manualNote)
        }
        guard !contains("knowledge.input"), !contains("knowledge.section.ask"),
              !contains("knowledge.search.input"), !contains("knowledge.question.submit"),
              !contains("knowledge.material.note:" + outsideNoteID), store.folderSelection == folderID else {
            throw AppError.message("Knowledge has a standalone Ask/Search control or lost its browse scope")
        }
        try capture("knowledge-browse.png")
        try await navigate(manualNote)
        try await wait("Manual browsing did not reveal the selected note") {
            store.librarySection == "inbox" && store.notes.selectedNoteID == noteID
        }

        try await request("Найди встречу " + meetingTitle)
        try await wait("Jarvis did not open the unique meeting directly") {
            !store.voice.isPresented && store.librarySection == "meetings" && store.selection == meetingID
        }
        try await request("Найди " + noteTitle)
        try await wait("Jarvis did not open the exact note title directly") {
            !store.voice.isPresented && store.librarySection == "inbox" && store.notes.selectedNoteID == noteID
        }
        try await navigate("library.knowledge")
        try await wait("Could not return to Knowledge for untargeted search") { store.librarySection == "knowledge" }
        try await request(query)
        try await wait("Jarvis did not offer choices for the ambiguous search: " + (store.voice.message ?? "")) {
            contains("jarvis.results") && enabled(notesMatch) && enabled(transcriptMatch)
        }
        try capture("jarvis-matches.png")
        guard rowLabels(notesMatch).contains(where: { $0.hasPrefix(noteTitle) }),
              rowLabels(transcriptMatch).contains(where: { $0.hasPrefix(meetingTitle) }) else {
            throw AppError.message("Unexpected Jarvis row labels: note \(rowLabels(notesMatch)), transcript \(rowLabels(transcriptMatch))")
        }
        guard store.voice.isPresented, store.librarySection == "knowledge", store.folderSelection == folderID,
              !contains(outsideMatch), store.jobs.jobs.isEmpty, !store.settings.features.assistant else {
            throw AppError.message("Local Jarvis search changed the page or scope, or required a model")
        }
        try await navigate(transcriptMatch)
        try await wait("The selected search match did not open the exact transcript segment") {
            !store.voice.isPresented && store.librarySection == "meetings" && store.selection == meetingID
                && store.tab == "transcript" && store.navigationTarget?.segmentID == 7
        }
        print("PASS: with Assistant disabled, Jarvis opens native sections and exact matches, and offers scoped choices when matches are ambiguous")

        store.settings.features.semanticSearch = true
        guard store.saveSettings() else { throw AppError.message("Could not enable Semantic Search for the fixture") }
        let semanticTranscript = "jarvis.semantic.hit." + transcriptSource.id
        try await request("Найди по смыслу " + query)
        try await wait("Jarvis did not route the semantic command to the configured search service") {
            enabled(semanticTranscript) && store.voice.jarvisSemantic?.status == .disabled
        }
        try await navigate(semanticTranscript)
        try await wait("The selected semantic result did not open the correct source") {
            !store.voice.isPresented && store.selection == meetingID && store.navigationTarget?.segmentID == 7
        }
        guard store.jobs.jobs.isEmpty else { throw AppError.message("Semantic search fallback started an assistant job") }
        print("PASS: semantic search in Jarvis retains lexical fallback and opens a verified source")

        try await navigate("library.knowledge")
        try await wait("Could not return to Knowledge for a question") { store.librarySection == "knowledge" }
        store.settings.features.assistant = true
        guard store.saveSettings() else { throw AppError.message("Could not enable the model for the question fixture") }
        try await request(query)
        try await wait("A bare Knowledge keyword used the model when Assistant was enabled: " + (store.voice.message ?? "")) {
            contains("jarvis.results") && enabled(notesMatch) && enabled(transcriptMatch)
                && store.jobs.jobs.isEmpty
        }
        try capture("jarvis-matches-assistant-on.png")
        guard rowLabels(notesMatch).contains(where: { $0.hasPrefix(noteTitle) }) else {
            throw AppError.message("Unexpected Jarvis note label with Assistant enabled: \(rowLabels(notesMatch))")
        }
        try await navigate(transcriptMatch)
        try await wait("The result did not reopen the exact transcript segment") {
            !store.voice.isPresented && store.selection == meetingID && store.navigationTarget?.segmentID == 7
        }
        try await navigate("library.knowledge")
        try await wait("Could not return to Knowledge before asking") { store.librarySection == "knowledge" }
        print("PASS: with Assistant enabled, a bare Knowledge keyword still finds titled local results without a model")

        let workspaceURL = root.appendingPathComponent("notes/workspace.json")
        let workspaceBefore = try Data(contentsOf: workspaceURL)
        try await prepareRequest(question)
        guard store.jobs.jobs.isEmpty, !contains("knowledge.answer") else {
            throw AppError.message("Jarvis started an AI job while the question was still a draft")
        }
        try NativeTabNavigation.press(submit, in: host)
        try await wait("Jarvis did not show its sourced answer: " + (store.voice.message ?? "")) {
            contains("knowledge.answer") && enabled(noteCitation) && enabled(transcriptCitation)
        }
        guard store.voice.isPresented, store.voice.knowledgeAnswer?.title == answerTitle,
              store.voice.knowledgeAnswer?.sources.first(where: { $0.id == transcriptSource.id })?.start == 10,
              store.librarySection == "knowledge", store.folderSelection == folderID,
              store.jobs.jobs.count == 1, store.jobs.jobs.first?.kind == "voice-plan", store.jobs.jobs.first?.state == "succeeded",
              try Data(contentsOf: workspaceURL) == workspaceBefore else {
            throw AppError.message("The compact answer changed navigation or workspace data, or lost its source timestamp")
        }
        try await wait("Short answers must fit their content") {
            NativeTabNavigation.nodes(in: host).contains {
                guard $0.identifier == "knowledge.answer", let height = $0.frame?.height else { return false }
                return height > 0 && height < 240
            }
        }
        try capture("jarvis-answer.png")
        try await navigate("jarvis.answer.followup")
        try await enter(followUp, in: input)
        try await navigate(submit)
        try await wait("Jarvis lost the scope or citations in a follow-up") {
            contains("knowledge.answer") && enabled(noteCitation) && enabled(transcriptCitation)
                && store.jobs.jobs.count == 2 && store.jobs.jobs.allSatisfy { $0.state == "succeeded" }
        }
        note.text += " Дату отгрузки согласуют отдельно."
        guard store.notes.save(note) != nil else { throw AppError.message("Could not edit citation fixture") }
        try await navigate(noteCitation)
        try await wait("Jarvis did not reject the changed citation") {
            contains("voice-command-message") && enabled("jarvis.answer.retry") && !enabled(noteCitation)
                && store.voice.message == L("Источник изменился или больше недоступен. Задайте вопрос ещё раз.")
        }
        guard store.voice.isPresented, contains("knowledge.answer"), store.librarySection == "knowledge" else {
            throw AppError.message("The changed citation navigated away or removed the answer")
        }
        guard enabled(transcriptCitation) else {
            throw AppError.message("A stale note blocked an unrelated transcript citation")
        }
        try await navigate("jarvis.answer.retry")
        try await wait("Jarvis did not run the same scoped question with fresh sources") {
            enabled(noteCitation) && enabled(transcriptCitation) && !contains("jarvis.answer.retry")
                && store.voice.text == followUp && store.jobs.jobs.count == 3
                && store.jobs.jobs.allSatisfy { $0.state == "succeeded" }
        }
        try await navigate(transcriptCitation)
        try await wait("The citation did not open the exact transcript segment") {
            !store.voice.isPresented && store.librarySection == "meetings" && store.selection == meetingID
                && store.tab == "transcript" && store.navigationTarget?.segmentID == 7
                && !contains("knowledge.answer")
        }
        try await navigate("library.knowledge")
        try await request(question)
        try await wait("Jarvis did not show a new scoped answer") {
            contains("knowledge.answer") && enabled(transcriptCitation)
        }
        try await navigate("folder.select." + otherFolderID)
        try await wait("Changing the folder must retire the visible answer and its links") {
            store.folderSelection == otherFolderID && store.voice.knowledgeAnswer == nil
                && !contains("knowledge.answer") && !contains(transcriptCitation)
        }
        try await request("Найди " + query)
        try await wait("Jarvis reused old evidence instead of opening the match in the new folder") {
            !store.voice.isPresented && store.librarySection == "inbox" && store.notes.selectedNoteID == outsideNoteID
                && !contains("knowledge.answer") && !contains(transcriptMatch)
        }
        guard store.jobs.jobs.count == 4 else { throw AppError.message("Source navigation or the second local lookup started a model job") }
        print("PASS: compact scoped answers and refinements, exact citations, stale source retry and folder invalidation")
    }
}
#endif
