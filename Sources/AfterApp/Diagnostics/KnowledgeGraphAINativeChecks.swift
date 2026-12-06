#if DEBUG
import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import AppKit
import SwiftUI

@MainActor
enum KnowledgeGraphAINativeChecks {
    private struct Pair: Hashable {
        let sourceID: String
        let targetID: String

        init(_ left: String, _ right: String) {
            sourceID = min(left, right)
            targetID = max(left, right)
        }

        var identifier: String { sourceID + "~" + targetID }
    }

    private struct Edge: Decodable, Equatable {
        let sourceID: String
        let targetID: String
        let relation: String?
        let reason: String?
        var pair: Pair { Pair(sourceID, targetID) }
    }

    private struct Graph: Decodable {
        let edges: [Edge]
        let lastAIOperationID: String?
    }

    private struct Revisions: Decodable, Equatable {
        let workspaceRevision: UInt64
        let kbRevision: UInt64
    }

    private struct Context: Decodable {
        struct Material: Decodable {
            let id: String
            let kind: String
            let excerpt: String
        }

        let snapshot: String
        let folderID: String?
        let instruction: String
        let materials: [Material]
        let existing: [Edge]
    }

    private struct Addition {
        let pair: Pair
        let relation: String
        let reason: String

        var arguments: [String: String] {
            ["sourceID": pair.sourceID, "targetID": pair.targetID, "relation": relation, "reason": reason]
        }
    }

    @MainActor
    private final class FixtureGenerator {
        let root: URL
        let folderID: String
        let manual: Pair
        let first: Addition
        let second: Addition
        let replacement: Addition
        let correction: String
        let automaticFirst: Addition
        let automaticNew: Addition
        let automaticNote: String
        private(set) var instructions: [String] = []

        init(root: URL, folderID: String, manual: Pair, first: Addition, second: Addition,
             replacement: Addition, correction: String, automaticFirst: Addition, automaticNew: Addition,
             automaticNote: String) {
            self.root = root
            self.folderID = folderID
            self.manual = manual
            self.first = first
            self.second = second
            self.replacement = replacement
            self.correction = correction
            self.automaticFirst = automaticFirst
            self.automaticNew = automaticNew
            self.automaticNote = automaticNote
        }

        func generate(folderID: String?, instruction: String) async throws -> Data {
            let input: [String: Any] = ["folderID": folderID as Any? ?? NSNull(), "instruction": instruction]
            let context = try JSONDecoder().decode(Context.self, from: request(root, "kb-graph-ai-context", input))
            let actualMaterials = Set(context.materials.map(\.id))
            let hasNewNote = actualMaterials.contains(automaticNote)
            var materialIDs = Set([manual, first.pair, second.pair].flatMap { [$0.sourceID, $0.targetID] })
            if hasNewNote { materialIDs.insert(automaticNote) }
            guard folderID == self.folderID, context.folderID == folderID, context.instruction == instruction,
                  actualMaterials == materialIDs, context.materials.count == materialIDs.count,
                  context.materials.contains(where: { $0.kind == "meeting" && $0.excerpt.contains("терракотовую") }),
                  context.materials.filter({ $0.kind == "note" }).count == materialIDs.count - 1,
                  context.existing.contains(where: { $0.pair == manual && $0.relation == "manual" }) else {
                throw AppError.message("Graph AI generation lost its selected scope, materials, or original attachment")
            }
            let existing = Set(context.existing.map(\.pair))
            let built: Set<Pair> = [manual, first.pair, second.pair]
            let additions: [Addition]
            let removals: [[String: String]]
            if instruction.isEmpty, !hasNewNote, existing == [manual] {
                additions = [first, second]
                removals = []
            } else if instruction.isEmpty {
                guard existing == (hasNewNote ? built.union([automaticFirst.pair]) : built),
                      !hasNewNote || context.materials.contains(where: {
                          $0.id == automaticNote && $0.excerpt.contains("контрольные образцы")
                      }) else {
                    throw AppError.message("Automatic graph generation used stale links or missed the new note")
                }
                additions = [hasNewNote ? automaticNew : automaticFirst]
                removals = []
            } else {
                guard instruction == correction, !hasNewNote, existing == built,
                      context.existing.contains(where: { $0.pair == first.pair && $0.reason == first.reason }) else {
                    throw AppError.message("Jarvis lost the correction text or the existing AI relationships")
                }
                additions = [replacement]
                removals = [["sourceID": first.pair.sourceID, "targetID": first.pair.targetID]]
            }
            instructions.append(instruction)
            try Task.checkCancellation()
            var proposal = input
            proposal["snapshot"] = context.snapshot
            proposal["changes"] = ["additions": additions.map(\.arguments), "removals": removals]
            return try request(root, "kb-graph-ai-preview", proposal)
        }
    }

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
            throw AppError.message("Graph generation or Jarvis correction used the background planner")
        })
        guard store.root.resolvingSymlinksInPath() == root else { throw AppError.message("Graph AI fixture root mismatch") }
        store.settings.features.knowledgeBase = true
        store.settings.features.assistant = true
        store.settings.features.semanticSearch = false
        store.settings.mode = "local"

        let pilot = "graph-ai-pilot"
        let outside = "graph-ai-outside"
        guard store.saveSettings(),
              store.notes.saveFolder(LibraryFolder(id: pilot, name: "Пилот")) != nil,
              store.notes.saveFolder(LibraryFolder(id: outside, name: "Другая папка")) != nil else {
            throw AppError.message("Could not save graph AI fixture folders and settings")
        }
        let meetingID = "graph-ai-review"
        let labelID = "graph-ai-label"
        let testID = "graph-ai-test"
        let sampleID = "graph-ai-sample"
        let meetingTitle = "Разбор первой партии"
        let labelTitle = "Согласование этикетки"
        let testTitle = "Испытание упаковки"
        let transcriptText = "Выбрали терракотовую этикетку и согласовали испытание упаковки."
        var meeting = Meeting(title: meetingTitle, source: "fixture.wav", status: "transcribed")
        meeting.id = meetingID
        let directory = store.meetingDirectory(meetingID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try store.write(meeting, directory.appendingPathComponent("meta.json"))
        try store.write(Transcript(duration: 16, segments: [
            Segment(id: 7, start: 10, end: 16, speaker: "speaker_1", text: transcriptText)
        ], warnings: [], model: "fixture"), directory.appendingPathComponent("transcript.json"))
        store.reloadLibrary()
        guard store.notes.assignMeetingFolder(meetingID, folderID: pilot),
              store.notes.save(CapturedNote(id: labelID, text: "Этикетку согласовали на разборе.", meetingID: meetingID, title: labelTitle)) != nil,
              store.notes.save(CapturedNote(id: testID, text: "Проверяем стойкость покрытия упаковки.", title: testTitle, folderID: pilot)) != nil,
              store.notes.save(CapturedNote(id: sampleID, text: "Образцы упаковки изготовлены для первой партии.",
                                           title: "Образцы упаковки", folderID: pilot)) != nil,
              store.notes.save(CapturedNote(id: "graph-ai-excluded", text: transcriptText,
                                           title: "Материал из другой папки", folderID: outside)) != nil else {
            throw AppError.message("Could not seed graph AI materials")
        }
        let meetingNode = "meeting:" + meetingID
        let labelNode = "note:" + labelID
        let testNode = "note:" + testID
        let sampleNode = "note:" + sampleID
        let manual = Pair(labelNode, meetingNode)
        let first = Addition(pair: Pair(labelNode, testNode), relation: "logical", reason: "Стойкость покрытия влияет на читаемость этикетки.")
        let second = Addition(pair: Pair(sampleNode, meetingNode), relation: "topic", reason: "На встрече согласовали образцы для первой партии.")
        let replacement = Addition(pair: Pair(testNode, meetingNode), relation: "logical", reason: "Проверку упаковки поручили по итогам встречи.")
        let correction = "Убери связь между «\(labelTitle)» и «\(testTitle)» и свяжи испытание со встречей «\(meetingTitle)» по итогам обсуждения"
        let automaticNoteID = "graph-ai-control-samples"
        let automaticNote = "note:" + automaticNoteID
        let automaticFirst = Addition(pair: Pair(sampleNode, testNode), relation: "topic", reason: "Образцы нужны для испытания покрытия.")
        let automaticNew = Addition(pair: Pair(automaticNote, meetingNode), relation: "logical", reason: "Контрольные образцы добавлены по итогам разбора.")
        let generator = FixtureGenerator(root: root, folderID: pilot, manual: manual, first: first,
                                         second: second, replacement: replacement, correction: correction,
                                         automaticFirst: automaticFirst, automaticNew: automaticNew, automaticNote: automaticNote)
        var interruptNextAnalysisForRecording = false
        store.knowledgeGraphAI = KnowledgeGraphAIController(store: store, generate: { [weak store] folderID, instruction in
            if interruptNextAnalysisForRecording, let store {
                interruptNextAnalysisForRecording = false
                store.cancelKnowledgeGraphGeneration()
                store.startingRecording = true
                throw CancellationError()
            }
            return try await generator.generate(folderID: folderID, instruction: instruction)
        })

        func revisions() throws -> Revisions { try JSONDecoder().decode(Revisions.self, from: request(root, "kb-snapshot")) }
        func graph() throws -> Graph {
            try JSONDecoder().decode(Graph.self, from: request(root, "kb-graph", ["folderID": pilot]))
        }
        func verify(_ graph: Graph, additions: [Addition]) throws {
            let expected = Set(additions.map(\.pair) + [manual])
            guard graph.edges.count == expected.count, Set(graph.edges.map(\.pair)) == expected,
                  graph.edges.contains(where: { $0.pair == manual && $0.relation == nil && $0.reason == nil }) else {
                throw AppError.message("Graph added an unexpected pair or changed the original attachment")
            }
            for addition in additions {
                guard graph.edges.contains(where: { $0.pair == addition.pair && $0.relation == addition.relation && $0.reason == addition.reason }) else {
                    throw AppError.message("Graph did not preserve the AI relation and reason for " + addition.pair.identifier)
                }
            }
        }
        let original = try revisions()
        try verify(graph(), additions: [])

        let host = NSHostingView(rootView: LocalizedInterfaceRoot(content: MainView().environmentObject(store).background(Ink.paper)))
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

        func roots() -> [NSView] {
            if let sheet = window.attachedSheet?.contentView { return [sheet, host] }
            return [host]
        }
        func wait(_ message: @autoclosure () -> String, until: () throws -> Bool) async throws {
            for _ in 0..<650 {
                for root in roots() { root.layoutSubtreeIfNeeded(); root.window?.displayIfNeeded() }
                if try until() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AppError.message(message())
        }
        func nodes(_ id: String) -> [NativeTabNavigation.Node] {
            roots().flatMap { NativeTabNavigation.nodes(in: $0).filter { $0.identifier == id } }
        }
        func visible(_ id: String) -> Bool { !nodes(id).isEmpty }
        func text(_ nodes: [NativeTabNavigation.Node]) -> String {
            nodes.map { node in
                let selector = NSSelectorFromString("accessibilityLabel")
                let label = (node.object as? any NSAccessibilityProtocol)?.accessibilityLabel()
                    ?? (node.object.responds(to: selector) ? node.object.perform(selector)?.takeUnretainedValue() as? String : nil)
                    ?? ""
                return [node.value ?? "", label].joined(separator: " ")
            }.joined(separator: " ")
        }
        func press(_ id: String) async throws {
            try await wait("Graph AI control unavailable: " + id) { nodes(id).contains(where: \.enabled) }
            for root in roots() {
                if (try? NativeTabNavigation.press(id, in: root)) != nil { return }
            }
            throw AppError.message("Graph AI control cannot be pressed: " + id)
        }
        func capture(_ name: String) throws {
            guard let view = roots().first, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                throw AppError.message("Graph AI screenshot unavailable")
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw AppError.message("Graph AI screenshot was not encoded")
            }
            try png.write(to: root.appendingPathComponent(name), options: .atomic)
        }
        func awaitPreview(additions: [Addition], removes: Pair? = nil) async throws {
            try await wait("Graph AI did not show the validated preview") {
                visible("knowledge.graph.ai.review") && additions.allSatisfy { visible("knowledge.graph.ai.add." + $0.pair.identifier) }
                    && (removes.map { visible("knowledge.graph.ai.remove." + $0.identifier) } ?? true)
                    && additions.allSatisfy { text(NativeTabNavigation.nodes(in: window.attachedSheet?.contentView ?? host)).contains($0.reason) }
            }
        }
        func graphShows(linkCount: Int) -> Bool {
            text(nodes("knowledge.graph")).contains(LF("Связей: {0}", arguments: [String(linkCount)]))
        }
        func closeReview() async throws {
            try await press("knowledge.graph.ai.close")
            try await wait("Graph AI review did not dismiss") { window.attachedSheet == nil && !store.knowledgeGraphAI.isPresented }
        }
        func submitCorrection() async throws {
            try await press("voice.open")
            let id = "voice-command-text"
            try await wait("Jarvis input unavailable") { visible(id) }
            if let field = nodes(id).compactMap({ $0.object as? NSTextField ?? ($0.object as? NSCell)?.controlView as? NSTextField }).first {
                window.makeFirstResponder(field)
            } else {
                try NativeTabNavigation.click(id, in: host, window: window)
            }
            try await wait("Jarvis input did not receive focus") { window.firstResponder is NSTextView }
            guard let editor = window.firstResponder as? NSTextView else { throw AppError.message("Jarvis input editor unavailable") }
            let command = "Перестрой связи: " + correction
            editor.selectAll(nil)
            editor.insertText(command, replacementRange: editor.selectedRange())
            try await wait("Jarvis did not accept the correction text") { store.voice.text == command }
            guard generator.instructions == ["", ""], !visible("knowledge.graph.ai.review") else {
                throw AppError.message("Typing a Jarvis correction started generation without submission")
            }
            try await press("jarvis.submit")
        }

        try await press("folder.select." + pilot)
        try await press("library.knowledge")
        try await press("knowledge.section.graph")
        try await wait("Scoped graph did not load") {
            visible("knowledge.graph.node." + meetingNode) && visible("knowledge.graph.node." + testNode)
                && store.folderSelection == pilot
        }
        try await press("knowledge.graph.ai.build")
        try await awaitPreview(additions: [first, second])
        guard try revisions() == original else { throw AppError.message("Graph AI preview wrote changes without confirmation") }
        try verify(graph(), additions: [])
        guard var edited = store.notes.workspace.notes.first(where: { $0.id == testID }) else {
            throw AppError.message("Missing graph AI fixture note")
        }
        edited.text += " Сравним с контрольным образцом."
        guard store.notes.save(edited) != nil else { throw AppError.message("Could not edit graph AI fixture note") }
        let editedRevisions = try revisions()
        try await press("knowledge.graph.ai.apply")
        try await wait("A stale graph preview did not offer to refresh") {
            visible("knowledge.graph.ai.error") && visible("knowledge.graph.ai.refresh") && !visible("knowledge.graph.ai.apply")
        }
        guard try revisions() == editedRevisions else { throw AppError.message("A stale graph preview changed the library") }
        try verify(graph(), additions: [])
        try await press("knowledge.graph.ai.refresh")
        try await awaitPreview(additions: [first, second])
        try capture("knowledge-graph-ai-review.png")
        try await press("knowledge.graph.ai.apply")
        try await wait("Graph AI did not report applied changes") { visible("knowledge.graph.ai.applied") }
        try await closeReview()
        let built = try graph()
        let builtRevisions = try revisions()
        guard built.lastAIOperationID != nil, builtRevisions.kbRevision == editedRevisions.kbRevision + 1 else {
            throw AppError.message("Graph AI apply did not publish one canonical receipt")
        }
        try verify(built, additions: [first, second])
        try await wait("Graph did not return after applying the build") {
            visible("knowledge.graph.node." + testNode) && graphShows(linkCount: 3)
        }
        try capture("knowledge-graph-ai-built.png")
        print("PASS: Graph selects scoped notes and a processed meeting, rejects a stale preview, and saves fresh AI links only on Apply")

        try await submitCorrection()
        try await awaitPreview(additions: [replacement], removes: first.pair)
        guard !store.voice.isPresented, store.librarySection == "knowledge", store.folderSelection == pilot,
              try revisions() == builtRevisions else {
            throw AppError.message("Jarvis correction leaked its scope or wrote changes before review")
        }
        try verify(graph(), additions: [first, second])
        try capture("knowledge-graph-ai-correction.png")
        try await press("knowledge.graph.ai.apply")
        try await wait("Jarvis correction was not applied") { visible("knowledge.graph.ai.applied") }
        try await closeReview()
        let corrected = try graph()
        guard corrected.lastAIOperationID != nil, corrected.lastAIOperationID != built.lastAIOperationID else {
            throw AppError.message("Jarvis correction did not commit a separate canonical receipt")
        }
        try verify(corrected, additions: [replacement, second])

        try await press("knowledge.graph.ai.undo")
        try await wait("Undo did not restore the previous AI relationships") {
            guard let restored = try? graph() else { return false }
            return Set(restored.edges.map(\.pair)) == [manual, first.pair, second.pair]
        }
        try verify(graph(), additions: [first, second])
        guard try revisions().kbRevision == editedRevisions.kbRevision + 3,
              generator.instructions == ["", "", correction], store.jobs.jobs.isEmpty else {
            throw AppError.message("Graph build, correction, and undo did not remain three local atomic transactions")
        }
        print("PASS: Jarvis accepts a natural-language correction, reviews it in the graph, and undoes it without touching the original attachment")

        let beforeAutomatic = try revisions()
        let toggleID = "knowledge.graph.ai.automatic"
        func setAutomatic(_ enabled: Bool) async throws {
            try await wait("Graph automatic toggle unavailable") { nodes(toggleID).contains(where: \.enabled) }
            try NativeTabNavigation.click(toggleID, in: host, window: window)
            try await wait("Graph automatic toggle did not change") { store.knowledgeGraphAI.automaticEnabled == enabled }
        }
        func waitForAutomaticGraph(_ changes: [Addition]) async throws {
            try await wait("Automatic AI links did not appear in the graph. Enabled: \(store.knowledgeGraphAI.automaticEnabled). Model requests: \(generator.instructions.count). Error: \(store.knowledgeGraphAI.error ?? "none")") {
                guard window.attachedSheet == nil, !store.knowledgeGraphAI.isPresented, !visible("knowledge.graph.ai.apply") else {
                    throw AppError.message("Automatic graph links opened a review or requested Apply")
                }
                return graphShows(linkCount: changes.count + 1)
            }
            try verify(graph(), additions: changes)
        }
        guard !store.knowledgeGraphAI.automaticEnabled else { throw AppError.message("Automatic graph analysis did not require opt-in") }
        interruptNextAnalysisForRecording = true
        try await setAutomatic(true)
        try await wait("Recording did not pause automatic graph analysis") {
            store.startingRecording && store.knowledgeGraphAI.activity == nil
        }
        guard try revisions() == beforeAutomatic, generator.instructions == ["", "", correction] else {
            throw AppError.message("Canceling analysis for recording changed the graph")
        }
        store.startingRecording = false
        try await waitForAutomaticGraph([first, second, automaticFirst])
        guard try revisions().kbRevision == beforeAutomatic.kbRevision + 1 else {
            throw AppError.message("Resumed graph analysis did not commit exactly one update")
        }

        guard store.notes.save(CapturedNote(id: automaticNoteID, text: "Подготовили контрольные образцы покрытия.",
                                           title: "Контрольные образцы", folderID: pilot)) != nil else {
            throw AppError.message("Could not add a note while automatic graph links were enabled")
        }
        try await waitForAutomaticGraph([first, second, automaticFirst, automaticNew])
        guard visible("knowledge.graph.node." + automaticNote), try revisions().kbRevision == beforeAutomatic.kbRevision + 2,
              generator.instructions == ["", "", correction, "", ""], store.jobs.jobs.isEmpty else {
            throw AppError.message("New note did not produce exactly one scoped automatic update")
        }
        try capture("knowledge-graph-ai-automatic.png")
        try await setAutomatic(false)
        print("PASS: automatic graph analysis resumes after recording interrupts it; a new note connects without a review or Apply")
    }

    private static func request(_ root: URL, _ command: String, _ arguments: [String: Any] = [:]) throws -> Data {
        try RustBridge.shared.get().request(root: root, command: command, arguments: arguments)
    }
}
#endif
