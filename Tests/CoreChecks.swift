import Foundation
#if SWIFT_PACKAGE
import XCTest
@testable import AfterCore
#endif

#if !SWIFT_PACKAGE
@main
#endif
struct CoreChecks {
    static func expect(_ value: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
        #if SWIFT_PACKAGE
        XCTAssertTrue(value(), message, line: line)
        #else
        precondition(value(), "Line \(line): \(message)")
        #endif
    }

    private static func checkKnowledgeGraphLayout() {
        typealias Edge = KnowledgeGraphLayout.Edge
        let empty = KnowledgeGraphLayout.make(nodeIDs: [], edges: [])
        expect(empty.bounds.size.width == 0 && empty.bounds.size.height == 0 && empty.positions.isEmpty, "empty graph has no occupied area")
        let nodes = ["note:a", "meeting:b", "topic:one", "note:c", "meeting:d", "note:unlinked"]
        let edges = [Edge(source: "note:a", target: "topic:one"), Edge(source: "topic:one", target: "meeting:b"),
                     Edge(source: "note:c", target: "meeting:d")]
        let layout = KnowledgeGraphLayout.make(nodeIDs: nodes, edges: edges)
        let reordered = KnowledgeGraphLayout.make(nodeIDs: Array(nodes.reversed()) + [nodes[0]], edges:
            edges.reversed().map { Edge(source: $0.target, target: $0.source) } + edges + [
                Edge(source: "note:a", target: "note:a"), Edge(source: "note:unlinked", target: "deleted")
            ])
        expect(layout.positions.mapValues { [$0.x, $0.y] } == reordered.positions.mapValues { [$0.x, $0.y] },
               "input order and duplicate or invalid links must not move nodes")
        func contains(_ bounds: CGRect, _ point: CGPoint) -> Bool {
            point.x >= bounds.origin.x && point.x < bounds.origin.x + bounds.size.width
                && point.y >= bounds.origin.y && point.y < bounds.origin.y + bounds.size.height
        }
        expect(layout.positions.count == nodes.count && layout.positions.values.allSatisfy { contains(layout.bounds, $0) },
               "every visible vertex, including isolates, fits inside the scene bounds")
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
        if let isolated = layout.positions["note:unlinked"], let linked = layout.positions["meeting:d"] {
            expect(distance(isolated, linked) > 60, "unrelated components have a visible gap")
        }

        let denseNodes = (0..<80).map { "note:\($0)" }
        var denseEdges: [Edge] = []
        for (index, node) in denseNodes.enumerated() {
            denseEdges.append(contentsOf: denseNodes.dropFirst(index + 1).map { Edge(source: node, target: $0) })
        }
        let dense = KnowledgeGraphLayout.make(nodeIDs: denseNodes, edges: denseEdges)
        let points = Array(dense.positions.values)
        expect(points.count == denseNodes.count && points.allSatisfy { contains(dense.bounds, $0) }, "dense graph retains every vertex")
        expect(max(dense.bounds.size.width, dense.bounds.size.height) < 1_000, "dense layout stays compact enough to fit")
        for (index, point) in points.enumerated() {
            expect(points.dropFirst(index + 1).allSatisfy { distance(point, $0) >= 41.99 }, "dense vertices remain separately selectable")
        }
        print("PASS: deterministic knowledge graph packing and dense-node separation")
    }

    private static func checkMeetingSeriesHistory() {
        let lessons = MeetingSeries(name: "Практика", person: "Мария", speakerCount: 2, revision: 4)
        let other = MeetingSeries(name: "Группа", person: lessons.person, speakerCount: 5, revision: 2)
        let folder = LibraryFolder(id: "study", name: "Учёба")
        let title = "Английский B2"
        func meeting(_ id: String, _ title: String, at date: Double, status: String = "ready") -> Meeting {
            var value = Meeting(title: title, source: "source.wav", status: status)
            value.id = id
            value.createdAt = date
            return value
        }
        func context(_ meeting: Meeting, series: MeetingSeries?) -> MeetingContext {
            var value = MeetingContext(meetingID: meeting.id, folderID: folder.id, person: lessons.person, revision: 2)
            value.seriesID = series?.id
            return value
        }
        let first = meeting("first", "  2026-09-10  АНГЛИЙСКИЙ\t B2 ", at: 10, status: "imported")
        let second = meeting("second", "Английский B2_2026-09-14_12-30-45", at: 20, status: "transcribed")
        let third = meeting("third", title, at: 30)
        var workspace = NotesWorkspace(contexts: [context(first, series: lessons), context(second, series: lessons)],
                                       folders: [folder])
        workspace.meetingSeries = [other, lessons]
        workspace.contexts[1].speakerCount = 3
        func match(_ title: String, _ meetings: [Meeting], in workspace: NotesWorkspace, folderID: String?) -> MeetingSeries? {
            MeetingSeriesHistory.match(title: title, folderID: folderID, meetings: meetings, workspace: workspace)
        }
        let history = [second, first]
        for input in [title, "английский\u{a0}B2", "Английский B2 13:45", "20.15.00_Английский B2",
                      "2026-10-15 18-40 — Английский B2", "Английский B2 - 2026-12-24"] {
            expect(match(input, history, in: workspace, folderID: folder.id) == lessons,
                   "full normalized title suggests the actual series, preserving its revision and count despite a one-off guest")
        }
        for input in ["Английский", "B2", "Английский B1", "Английский B2 2026", "Английский B2 10-12",
                      "Английский B2 10.12", "Английский B2 25:00", "Английский B2x", lessons.name, lessons.person] {
            expect(match(input, history, in: workspace, folderID: folder.id) == nil,
                   "prefixes, names, different course numbers and ambiguous time fragments never imply membership")
        }
        expect(match(title, [first], in: workspace, folderID: folder.id) == nil,
               "a deleted meeting's surviving context cannot count as evidence")
        expect(match(title, [first, first], in: workspace, folderID: folder.id) == nil, "distinct meeting IDs are required")
        expect(match(title, history, in: workspace, folderID: nil) == nil, "root does not include folders")
        for status in ["recording", "processing", "deleted"] {
            var excluded = second
            excluded.status = status
            expect(match(title, [first, excluded], in: workspace, folderID: folder.id) == nil,
                   "only available completed recordings are eligible")
        }
        var cards = second
        cards.libraryKind = "cards"
        expect(match(title, [first, cards], in: workspace, folderID: folder.id) == nil, "card imports are not meetings")
        var stale = workspace
        stale.meetingSeries = [other]
        expect(match(title, history, in: stale, folderID: folder.id) == nil, "missing series cannot be replaced by a person match")
        stale = workspace
        stale.folders = []
        expect(match(title, history, in: stale, folderID: folder.id) == nil, "a removed folder cannot offer a suggestion")

        var conflict = workspace
        conflict.contexts.append(context(third, series: other))
        expect(match(title, [first, third, second], in: conflict, folderID: folder.id) == nil,
               "conflicting series block a majority vote")
        conflict.contexts[2].folderID = nil
        expect(match(title, history + [third], in: conflict, folderID: folder.id) == lessons,
               "a different folder cannot influence the result")
        conflict.contexts[2] = context(third, series: nil)
        expect(match(title, history + [third], in: conflict, folderID: folder.id) == nil,
               "an unlinked recent meeting vetoes a stale suggestion regardless of input order")
        var earlier = third
        earlier.createdAt = first.createdAt
        expect(match(title, history + [earlier], in: conflict, folderID: folder.id) == nil,
               "a tie with the last opt-out does not count as a fresh assignment")
        earlier.createdAt = 1
        expect(match(title, history + [earlier], in: conflict, folderID: folder.id) == lessons,
               "two later assignments establish fresh evidence")
        for index in workspace.contexts.indices { workspace.contexts[index].folderID = nil }
        expect(match(title, history, in: workspace, folderID: nil) == lessons, "root meetings match within the base library")
        expect(match(title, history + [third], in: workspace, folderID: nil) == nil,
               "an unassigned recording with no context also breaks the streak at the root")

        for generic in ["", "  ", "Встреча", "Zoom_0", "Recording 2026-02-15", "Новая запись", "Google Meet",
                        "Без названия", "Meeting Dec 12, 2026 at 6:00 PM", "Встреча 12 дек. 2026 г., 18:00", "2026-12-12 18:00"] {
            var pair = history
            for index in pair.indices { pair[index].title = generic }
            expect(match(generic, pair, in: workspace, folderID: nil) == nil,
                   "repeated generic and generated titles must not create suggestions")
        }
        print("PASS: exact title and folder-scoped meeting series history, exclusions, opt-outs and one-off guests")
    }

    static func main() throws {
        checkKnowledgeGraphLayout()
        checkMeetingSeriesHistory()
        // Swift String equality treats canonically equivalent Unicode as equal;
        // the Rust profile guard and fingerprints compare the actual bytes.
        let unicodeJSON = ["text": "й ё café и\u{306} е\u{308} e\u{301} 🧑🏽‍💻 𐐷 \" \\ / \n\t\u{0}", "й": "ё"]
        let environmentJSON = WorkerEnvironment.json(try JSONEncoder().encode(unicodeJSON))
        expect(environmentJSON.utf8.allSatisfy { $0 < 0x80 }, "worker JSON transport must contain only ASCII")
        let decodedEnvironment = try JSONDecoder().decode([String: String].self, from: Data(environmentJSON.utf8))
        for (key, value) in unicodeJSON {
            expect(decodedEnvironment[key].map { Array($0.utf8) } == Array(value.utf8), "worker JSON preserves exact Unicode bytes and JSON escapes")
        }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/printenv")
        process.arguments = ["POSLE_UNICODE_JSON_CHECK"]
        process.environment = ["POSLE_UNICODE_JSON_CHECK": environmentJSON]
        process.standardOutput = pipe
        try process.run()
        let childOutput = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        expect(process.terminationStatus == 0, "worker environment probe must exit successfully")
        let childJSON = try JSONDecoder().decode([String: String].self, from: childOutput)
        for (key, value) in unicodeJSON {
            expect(childJSON[key].map { Array($0.utf8) } == Array(value.utf8), "Foundation.Process must preserve exact worker JSON after child decoding")
        }
        print("PASS: exact Unicode JSON transport through the real macOS process environment")

        expect(Exporter.timestamp(-2) == "00:00", "negative timestamp")
        expect(Exporter.timestamp(65.8) == "01:05", "minute timestamp")
        expect(Exporter.timestamp(3725) == "1:02:05", "hour timestamp")
        for invalid in [Double.nan, .infinity, -.infinity, Double.greatestFiniteMagnitude, Double(Int.max)] {
            expect(Exporter.timestamp(invalid) == "00:00", "invalid timestamp cannot trap")
        }
        expect(Exporter.timestamp(3_600_000_000_000) == "1000000000:00:00", "large valid hour value keeps full precision")
        let malformedTiming = try JSONDecoder().decode(Transcript.self, from: Data(#"{"duration":1e100,"segments":[{"id":0,"start":1e100,"end":1e100,"speaker":"speaker_1","text":"Повреждённое время","overlap":false}],"warnings":[],"model":"fixture"}"#.utf8))
        expect(Exporter.timestamp(malformedTiming.segments[0].start) == "00:00", "oversized JSON timestamp cannot crash rendering")
        print("PASS: timestamps, oversized JSON values and non-finite input")

        var meeting = Meeting(title: "Встреча / Meeting", source: "source.mov")
        meeting.speakerNames["speaker_1"] = "Аня"
        meeting.generateCards = true
        meeting.meetingPurpose = "Синк с руководителем о прогрессе"
        meeting.completedTasks = ["commitment-1"]; meeting.recordingTracks = true; meeting.hasVideo = true
        meeting.recordingAudioQuality = "high"; meeting.recordingVideoQuality = "native"; meeting.recordingDisplayUUID = "display-fixture"
        let copy = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        expect(copy == meeting, "metadata round trip")
        var legacyMeetingObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(meeting)) as! [String: Any]
        for key in ["recordingAudioQuality", "recordingVideoQuality", "recordingDisplayUUID", "meetingPurpose"] { legacyMeetingObject.removeValue(forKey: key) }
        let legacyMeeting = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: legacyMeetingObject))
        expect(legacyMeeting.recordingAudioQuality == nil && legacyMeeting.recordingVideoQuality == nil && legacyMeeting.recordingDisplayUUID == nil, "old recordings do not fabricate quality or monitor metadata")
        expect(legacyMeeting.meetingPurpose == nil && copy.meetingPurpose == meeting.meetingPurpose, "meeting purpose remains optional on legacy metadata and persists when specified")
        expect(copy.speakerName("speaker_1") == "Аня", "speaker rename")
        expect(copy.speakerName("speaker_2") == "Участник 2", "speaker fallback")
        expect(copy.speakerName("unknown") == "Голос не определён", "unknown speaker")
        print("PASS: metadata, recording options and speaker names")

        let transcript = Transcript(duration: 100, segments: [Segment(id: 7, start: 65, end: 71, speaker: "speaker_1", text: "Send 25 units by Friday.")], warnings: [], model: "test")
        let summary = Summary(overview: "Обсудили поставку.", items: [Insight(kind: "action", text: "Отправить 25 штук", owner: "Аня", due: "в пятницу", segmentIDs: [7])], cards: [], provider: "local", model: "test", generatedAt: 0, warnings: [])
        let text = Exporter.markdown(meeting: meeting, transcript: transcript, summary: summary)
        expect(text.contains("Отправить 25 штук · Аня · в пятницу [01:05]"), "sourced deadline")
        expect(text.contains("01:05 · Аня"), "renamed speaker export")
        print("PASS: sourced Markdown export")

        let card = Flashcard(id: "1", kind: "phrase", front: "<script>\tphrase", back: "Line1\nLine2 & more", context: "A\tB", segmentIDs: [0])
        let tsv = Exporter.anki(cards: [card], title: "Sync")
        expect(tsv.contains("#html:true"), "Anki HTML directive")
        expect(tsv.contains("&lt;script&gt;"), "escaped card HTML")
        expect(tsv.contains("Line1<br>Line2 &amp; more"), "multiline card")
        let rows = tsv.split(separator: "\n").filter { !$0.hasPrefix("#") }
        expect(rows.count == 1, "one card row")
        expect(rows[0].split(separator: "\t").count == 3, "three Anki columns")
        print("PASS: Anki TSV export and escaping")

        for (raw, expected) in [("manual", MaterialCreationOrigin.manual), ("ai", .ai), ("imported", .imported), ("future-origin", .unknown)] {
            let json: [String: Any] = ["id":"origin", "kind":"phrase", "front":"front", "back":"back", "context":"", "segmentIDs":[7], "creationOrigin":raw]
            let decoded = try JSONDecoder().decode(Flashcard.self, from: JSONSerialization.data(withJSONObject: json))
            expect(decoded.creationOrigin == expected, "origin uses per-card metadata rather than a transcript link")
            expect(MaterialOriginFilter.all.includes(decoded.creationOrigin), "all includes imported/future material")
            expect(MaterialOriginFilter.manual.includes(decoded.creationOrigin) == (expected == .manual || expected == .imported), "created-by-me includes imports but excludes unknown and generated records")
            expect(MaterialOriginFilter.ai.includes(decoded.creationOrigin) == (expected == .ai), "AI choice includes only canonical AI records")
        }
        let legacyCard = try JSONDecoder().decode(Flashcard.self, from: Data(#"{"id":"legacy","kind":"phrase","front":"front","back":"back","context":"","segmentIDs":[7]}"#.utf8))
        expect(legacyCard.creationOrigin == .unknown, "legacy citation does not fabricate AI origin")
        print("PASS: legacy/future material origin and independent source semantics")

        var filters = MaterialFilterSet()
        expect(filters.activeCount == 0 && filters.includesOrigin(.unknown) && filters.includesKind("future"), "empty criteria admit every material")
        filters.origins = [.manual, .ai]
        filters.kinds = ["phrase"]
        filters.topicIDs = ["collection:one", "mixed:two"]
        expect(filters.activeCount == 3, "counter counts fields rather than values")
        expect(filters.includesOrigin(.manual) && filters.includesOrigin(.ai) && filters.includesOrigin(.imported) && !filters.includesOrigin(.unknown), "origin choices are unioned, imports belong to me and unknown is not reclassified")
        expect(filters.includesKind("phrase") && !filters.includesKind("concept"), "kind condition restricts material type")
        let restoredFilters = try JSONDecoder().decode(MaterialFilterSet.self, from: JSONEncoder().encode(filters))
        expect(restoredFilters == filters, "complete conditions survive persistence")
        let partialFilters = try JSONDecoder().decode(MaterialFilterSet.self, from: Data(#"{"meaning":"рабочие встречи"}"#.utf8))
        expect(partialFilters.activeCount == 0 && partialFilters.origins.isEmpty, "removed preview phrase never becomes an invisible filter")
        let savedFilters = String(decoding: try JSONEncoder().encode(partialFilters), as: UTF8.self)
        expect(!savedFilters.contains("meaning"), "removed preview phrase is not saved by the current model")
        expect(MaterialCreationOrigin.selectableOrigins == [.ai, .manual], "only AI and created-by-me are selectable origin criteria")
        let encodedImportedOrigin = try JSONEncoder().encode(MaterialCreationOrigin.imported)
        expect(String(decoding: encodedImportedOrigin, as: UTF8.self) == #""imported""#, "filter grouping must not change canonical imported provenance")
        let ownMaterials = MaterialFilterSet(origins: [.manual])
        let aiMaterials = MaterialFilterSet(origins: [.ai])
        for origin in MaterialCreationOrigin.allCases {
            expect(ownMaterials.includesOrigin(origin) == (origin == .manual || origin == .imported), "created-by-me groups manual and imported canonical origins only")
            expect(aiMaterials.includesOrigin(origin) == (origin == .ai), "AI filter must not accept imported or unknown material")
        }
        let legacyOriginCriteria: [([String], Set<MaterialCreationOrigin>)] = [
            ([], []), (["imported"], [.manual]), (["manual", "imported"], [.manual]),
            (["unknown"], []), (["future-origin"], []), (["unknown", "future-origin"], []),
            (["ai", "unknown"], [.ai]), (["imported", "unknown"], [.manual]),
            (["ai", "imported", "unknown", "future-origin"], [.ai, .manual])
        ]
        for (raw, expected) in legacyOriginCriteria {
            let payload: [String: Any] = ["origins": raw, "topicIDs": ["mixed:kept"], "kinds": ["phrase"]]
            let normalized = try JSONDecoder().decode(MaterialFilterSet.self, from: JSONSerialization.data(withJSONObject: payload))
            expect(normalized.origins == expected && normalized.activeCount == (expected.isEmpty ? 2 : 3), "saved origin criteria normalize without an invisible active condition")
            expect(normalized.topicIDs == ["mixed:kept"] && normalized.kinds == ["phrase"], "origin migration preserves other filter fields")
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(normalized)) as! [String: Any]
            expect(Set(encoded["origins"] as! [String]) == Set(expected.map(\.rawValue)), "persisted origins keep the same wire key with only selectable values")
        }
        var mutableCriteria = MaterialFilterSet(origins: [.imported, .unknown])
        expect(mutableCriteria.origins == [.manual], "direct initialization normalizes legacy choices")
        mutableCriteria.origins = [.unknown]
        expect(mutableCriteria.activeCount == 0 && mutableCriteria.includesOrigin(.unknown), "unknown-only criteria clear to the unrestricted list")
        mutableCriteria.origins.formUnion([.ai, .imported, .unknown])
        expect(mutableCriteria.origins == [.ai, .manual] && !mutableCriteria.includesOrigin(.unknown), "public set mutation cannot introduce hidden origin choices")
        mutableCriteria.origins.remove(.manual)
        expect(mutableCriteria.origins == [.ai] && !mutableCriteria.includesOrigin(.imported), "removing created-by-me also excludes imported material")
        print("PASS: composable material filter conditions and persistence")

        let old = ReviewState(due: "2020-01-01T00:00:00.123+00:00", count: 2, lastRating: 3)
        let future = ReviewState(due: "2090-01-01T00:00:00.123+00:00", count: 2, lastRating: 3)
        expect(old.isDue, "past review date")
        expect(!future.isDue, "future FSRS date")
        print("PASS: FSRS date compatibility")
        let legacySettings = Data(#"{"mode":"cloud","localModel":"qwen:old","cloudModel":"custom-cloud","language":"en","diarization":false,"speakerCount":3,"autoSummary":false,"focus":"Keep precise details"}"#.utf8)
        var settings = try JSONDecoder().decode(AppSettings.self, from: legacySettings)
        expect(settings.mode == "cloud" && settings.localModel == "qwen:old", "old provider and model retained")
        expect(settings.cloudModel == "custom-cloud" && settings.language == "en", "old cloud and language retained")
        expect(!settings.diarization && settings.speakerCount == 3 && !settings.autoSummary, "old processing options retained")
        expect(settings.focus == "Keep precise details", "old focus retained")
        expect(settings.localProvider == "managed" && settings.asrModelPath.isEmpty, "new settings default without reset")
        expect(settings.summaryUserContext.isEmpty, "legacy settings do not invent a personal profile")
        settings.summaryUserContext = "Я стажёр в команде разработки"
        settings.localProvider = "lmstudio"; settings.localModel = "local/qwen"
        settings.asrModelPath = "/tmp/parakeet"; settings.asrModelFormat = "onnx"
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        expect(restored.summaryUserContext == settings.summaryUserContext, "explicit summary context persists independently of provider")
        expect(restored.localProvider == "lmstudio" && restored.localModel == "local/qwen", "external model selection round trip")
        expect(restored.resolvedLocalEndpoint == "http://127.0.0.1:1234", "LM Studio default endpoint")
        expect(restored.asrModelPath == "/tmp/parakeet" && restored.asrModelFormat == "onnx", "ASR selection round trip")
        expect(!restored.autoSummary && restored.focus == "Keep precise details", "unrelated settings preserved")
        let minimal = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        expect(minimal.localModel == AppSettings.qualityLocalModel && minimal.diarization, "minimal settings defaults")
        expect(minimal.recordAudioQuality == .standard && minimal.recordVideoQuality == .compact && minimal.recordDisplayUUID.isEmpty, "new recording defaults migrate independently")
        settings.recordAudioQuality = .high; settings.recordVideoQuality = .native; settings.recordDisplayUUID = "stable-display-uuid"
        let recordingSettings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        expect(recordingSettings.recordAudioQuality == .high && recordingSettings.recordVideoQuality == .native && recordingSettings.recordDisplayUUID == "stable-display-uuid", "recording profiles and stable monitor selection survive reopen")
        let futureSettings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"recordAudioQuality":"future-profile","recordVideoQuality":"8k","localModel":"keep-model","focus":"Keep details"}"#.utf8))
        expect(futureSettings.recordAudioQuality == .standard && futureSettings.recordVideoQuality == .compact && futureSettings.localModel == "keep-model" && futureSettings.focus == "Keep details", "unknown future profiles fall back without resetting unrelated settings")
        expect(minimal.features == AppFeatures() && settings.features == AppFeatures(), "base-only defaults also apply to legacy settings")
        let partialFeatures = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"features":{"cards":true},"localModel":"keep-model"}"#.utf8))
        expect(partialFeatures.features.cards && !partialFeatures.features.assistant && !partialFeatures.features.tasks, "partial opt-in never enables unrelated features")
        expect(!partialFeatures.features.knowledgeBase, "legacy settings do not enable the knowledge foundation")
        var chosenFeatures = partialFeatures
        chosenFeatures.features.tasks = true
        let featureCopy = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(chosenFeatures))
        expect(featureCopy.features == chosenFeatures.features && featureCopy.localModel == "keep-model", "feature choices round trip without changing models")
        var futureFeatures = chosenFeatures
        futureFeatures.features.knowledgeBase = true
        let futureCopy = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(futureFeatures))
        expect(futureCopy.features.knowledgeBase && AppFeatures.allEnabled.knowledgeBase, "knowledge opt-in survives settings serialization")
        expect(!minimal.allowsSection("cards") && !minimal.allowsSection("contexts") && minimal.allowsSection("inbox"), "section policy keeps notes and hides optional projects")
        expect(copy.generateCards == true && legacyMeeting.generateCards == true, "explicit per-meeting cards opt-in survives metadata changes")
        legacyMeetingObject.removeValue(forKey: "generateCards")
        let minimalMeeting = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: legacyMeetingObject))
        expect(minimalMeeting.generateCards == nil, "old meeting has no implicit card opt-in")
        let legacyWorkspace = try JSONDecoder().decode(NotesWorkspace.self, from: Data("{}".utf8))
        expect(legacyWorkspace.folders.isEmpty && legacyWorkspace.notes.isEmpty, "legacy workspace acquires no invented folder membership")
        let overrides = try JSONDecoder().decode(FolderOverrides.self, from: Data(#"{"features":{"cards":true,"tasks":false},"mode":"cloud","cloudProvider":"custom","cloudEndpoint":"https://example.invalid/v1","cloudModel":"folder-model","generateCards":true}"#.utf8))
        var globalProfile = AppSettings(); globalProfile.features.tasks = true
        let appliedProfile = overrides.apply(to: globalProfile)
        expect(appliedProfile.features.cards && !appliedProfile.features.tasks && !appliedProfile.features.assistant, "sparse folder feature overrides distinguish inheritance from explicit false")
        let knowledgeOverrides = try JSONDecoder().decode(FolderOverrides.self, from: Data(#"{"features":{"knowledgeBase":true}}"#.utf8))
        expect(knowledgeOverrides.apply(to: globalProfile).features.knowledgeBase && !globalProfile.features.knowledgeBase,
               "knowledge folder override is inherited without changing the global choice")
        expect(!globalProfile.features.cards && globalProfile.features.tasks && globalProfile.mode == "local", "folder selection leaves global defaults unchanged")
        expect(appliedProfile.cloudProvider == "custom" && appliedProfile.cloudModel == "folder-model" && appliedProfile.cloudEndpoint == "https://example.invalid/v1", "folder model stays bound to its exact provider and endpoint")
        let sparseFolder = String(decoding: try JSONEncoder().encode(overrides), as: UTF8.self)
        expect(!sparseFolder.contains("apiKey") && !sparseFolder.contains("localModel") && !sparseFolder.contains("assistant"), "folder encoding retains sparse inheritance and no credentials")
        let folder = LibraryFolder(id: "english", name: "Английский", overrides: overrides)
        let folderRoundtrip = try JSONDecoder().decode(LibraryFolder.self, from: JSONEncoder().encode(folder))
        expect(folderRoundtrip == folder, "stable folder profile roundtrip")
        var context = MeetingContext(meetingID: meeting.id); context.folderID = folder.id
        let contextRoundtrip = try JSONDecoder().decode(MeetingContext.self, from: JSONEncoder().encode(context))
        expect(contextRoundtrip.folderID == folder.id, "meeting membership uses stable folder ID")
        let earlier = try JSONDecoder().decode(MeetingContext.self, from: Data(#"{"meetingID":"a","person":"A","project":"E","revision":1}"#.utf8))
        var plan = MeetingSpeakerPlan(context: earlier, series: nil)
        expect(legacyWorkspace.meetingSeries.isEmpty && plan.count(default: 6) == 6, "older contexts inherit the global default")
        let lessons = MeetingSeries(name: "English", person: "A", speakerCount: 2)
        plan.series = lessons
        expect(plan.count(default: 6) == 6, "equal person labels do not imply membership")
        plan.context.seriesID = lessons.id
        expect(plan.count(default: 6) == 2, "a selected series includes the local speaker")
        plan.context.speakerCount = 3
        expect(plan.count(default: 6) == 3 && plan.series?.speakerCount == 2, "one guest cannot change the next lesson")
        plan.context.speakerCount = 0
        let auto = try JSONDecoder().decode(MeetingContext.self, from: JSONEncoder().encode(plan.context))
        expect(MeetingSpeakerPlan(context: auto, series: lessons).count(default: 6) == 0, "explicit auto survives encoding")
        var folderNote = CapturedNote(text: "Lesson notes"); folderNote.folderID = folder.id
        let noteRoundtrip = try JSONDecoder().decode(CapturedNote.self, from: JSONEncoder().encode(folderNote))
        expect(noteRoundtrip.folderID == folder.id, "independent note folder identity survives storage")
        print("PASS: folder profiles, sparse inheritance, model isolation and legacy membership")
        print("PASS: settings migration and external model selection")
        var linked = summary
        linked.overviewClaims = [OverviewClaim(text: "Обсудили поставку.", itemIndices: [0])]
        expect(linked.hasVerifiedOverviewClaims(transcript: transcript), "linked overview resolves a real fact and source")
        let currentSummary = try JSONDecoder().decode(Summary.self, from: JSONEncoder().encode(linked))
        expect(currentSummary.overviewClaims == linked.overviewClaims, "claim links persist")
        var legacyObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(linked)) as! [String: Any]
        legacyObject.removeValue(forKey: "overviewClaims")
        let legacySummary = try JSONDecoder().decode(Summary.self, from: JSONSerialization.data(withJSONObject: legacyObject))
        expect(legacySummary.overviewClaims.isEmpty && legacySummary.items == linked.items, "old summaries preserve facts with no fabricated claim links")
        linked.overview = "Ручная правка."
        expect(!linked.hasVerifiedOverviewClaims(transcript: transcript), "edited prose cannot borrow old claim links")
        linked.overview = summary.overview; linked.overviewClaims[0].itemIndices = [17]
        expect(!linked.hasVerifiedOverviewClaims(transcript: transcript), "out of range fact links rejected")
        linked.overviewClaims[0].itemIndices = [0]; linked.items[0].segmentIDs = [99]
        expect(!linked.hasVerifiedOverviewClaims(transcript: transcript), "missing source link rejected")
        linked.items[0].segmentIDs = []
        expect(!linked.hasVerifiedOverviewClaims(transcript: transcript), "uncited fact cannot support claim")
        expect(!summary.hasVerifiedOverviewClaims(transcript: nil), "no transcript does not fabricate evidence")
        print("PASS: legacy summaries, linked claims and stale source safety")
        var cloud = try JSONDecoder().decode(AppSettings.self, from: legacySettings)
        expect(cloud.cloudProvider == "openai" && cloud.cloudAPI == "responses" && cloud.cloudModel == "custom-cloud", "Legacy cloud settings keep OpenAI and model")
        cloud.switchCloudProvider("openrouter"); cloud.cloudModel = "vendor/model"
        cloud.switchCloudProvider("custom"); cloud.cloudEndpoint = "https://example.com/gateway/v1"; cloud.cloudModel = "my-model"; cloud.cloudOutput = "json"
        cloud.switchCloudProvider("openrouter"); expect(cloud.cloudModel == "vendor/model", "Provider models stay independent")
        cloud.switchCloudProvider("custom"); expect(cloud.cloudModel == "my-model" && cloud.cloudOutput == "json" && cloud.resolvedCloudEndpoint.contains("gateway"), "Custom connection restores endpoint and output mode")
        let providerCopy = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(cloud))
        expect(providerCopy.cloudProvider == "custom" && providerCopy.cloudAPI == "chat", "Cloud protocol settings roundtrip with exact acronym")
        expect(providerCopy.speechMode == "local" && providerCopy.speechLocalModel == "parakeet-v3", "Speech model defaults migrate without an implicit cloud upload")
        cloud.cloudEndpoint = "https://user:password@example.com/v1"; expect(cloud.validatedCloudEndpoint() == nil, "URL credentials are refused")
        cloud.cloudEndpoint = "http://example.com/v1"; expect(cloud.validatedCloudEndpoint() == nil, "Remote plaintext HTTP is refused")
        print("PASS: cloud provider migration, independent profiles, exact API format and endpoint validation")
        expect(cloud.cloudReasoning == "none" && cloud.chatGPTAccountID.isEmpty, "Legacy settings never connect a subscription or enable reasoning implicitly")
        let apiProfile = cloud.cloudModel
        cloud.switchCloudProvider("chatgpt")
        expect(cloud.cloudModel.isEmpty && cloud.cloudAPI == "responses", "Subscription model must come from the signed-in account catalog")
        cloud.cloudEndpoint = "https://other-provider.invalid/v1"
        expect(cloud.resolvedCloudEndpoint == "https://api.openai.com/v1", "Subscription credentials cannot be redirected to a custom endpoint")
        cloud.chatGPTAccountID = "synthetic-account"; cloud.cloudModel = "catalog-model"; cloud.cloudReasoning = "low"
        let subscription = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(cloud))
        expect(subscription.chatGPTAccountID == "synthetic-account" && subscription.cloudReasoning == "low", "Queued subscription settings keep non-secret account identity and chosen reasoning")
        cloud.switchCloudProvider("custom")
        expect(cloud.cloudModel == apiProfile, "Switching to subscription preserves the independent API profile")
        cloud.switchCloudProvider("chatgpt")
        expect(cloud.cloudModel == "catalog-model" && cloud.cloudProviderTitle == "ChatGPT", "Returning to subscription restores the selected catalog model")
        expect(cloud.validatedCloudEndpoint()?.host == "api.openai.com", "Subscription uses the fixed public OpenAI endpoint")
        print("PASS: subscription migration, account-pinned snapshots, fixed endpoint and independent provider profiles")
        let compact = RecordingVideoQuality.compact.dimensions(width: 1440, height: 900, scale: 2)
        expect(compact == RecordingVideoDimensions(width: 1152, height: 720), "Retina 16:10 stays full-display 16:10 at 720p")
        let clear = RecordingVideoQuality.clear.dimensions(width: 1440, height: 900, scale: 2)
        expect(clear == RecordingVideoDimensions(width: 1728, height: 1080), "1080p preserves the whole 16:10 display")
        expect(RecordingVideoQuality.native.dimensions(width: 1728, height: 1117, scale: 2)
            == RecordingVideoDimensions(width: 3456, height: 2234), "native uses backing pixels instead of Retina points")
        expect(RecordingVideoQuality.compact.dimensions(width: 900, height: 1440, scale: 2)
            == RecordingVideoDimensions(width: 720, height: 1152), "portrait displays keep orientation and aspect")
        expect(RecordingVideoQuality.compact.dimensions(width: 3440, height: 1440)
            == RecordingVideoDimensions(width: 1280, height: 534), "ultrawide display fits without center crop")
        expect(RecordingVideoQuality.clear.dimensions(width: 640, height: 480)
            == RecordingVideoDimensions(width: 640, height: 480), "small displays are not upscaled")
        expect(RecordingVideoQuality.native.dimensions(width: 1513, height: 983)
            == RecordingVideoDimensions(width: 1512, height: 982), "odd source sizes round down to H.264 even output bounds")
        for invalid in [Double.nan, .infinity, -.infinity, 0, -1, Double.greatestFiniteMagnitude] {
            expect(RecordingVideoQuality.native.dimensions(width: invalid, height: 900) == nil, "invalid display width is rejected")
            expect(RecordingVideoQuality.native.dimensions(width: 1440, height: 900, scale: invalid) == nil, "invalid pixel scale is rejected")
        }
        expect(RecordingDisplaySelection.resolve(requested: 2, available: [1, 2], main: 1) == 2, "explicit selected monitor wins over main")
        expect(RecordingDisplaySelection.resolve(requested: 9, available: [1, 2], main: 1) == nil, "disconnected monitor never silently switches")
        expect(RecordingDisplaySelection.resolve(requested: nil, available: [1, 2], main: 2) == 2, "default captures current main display")
        expect(RecordingDisplaySelection.resolve(requested: nil, available: [2], main: 1) == nil, "missing main never selects an unrelated monitor")
        expect(RecordingAudioQuality.allCases.map(\.bitRate) == [64_000, 128_000, 192_000], "audio quality controls source encoding bitrate")
        expect(RecordingVideoQuality.compact.bitRate(for: compact!) < RecordingVideoQuality.clear.bitRate(for: clear!), "higher resolution has enough encoding bitrate")
        expect(RecordingVideoQuality.native.bitRate(for: .init(width: Int.max, height: Int.max)) == 40_000_000, "bitrate arithmetic cannot overflow")
        let qualityCopy = try JSONDecoder().decode(RecordingVideoQuality.self, from: JSONEncoder().encode(RecordingVideoQuality.native))
        expect(qualityCopy == .native && RecordingVideoQuality.allCases.allSatisfy { $0.frameRate == 30 }, "quality persists and every preset keeps 30 fps")
        print("PASS: full-display recording profiles, Retina geometry, aspect ratio, audio bitrates and disconnected-display safety")
        try taskSnapshotCompatibility()
        print("12 Swift checks passed")
    }

    private static func taskSnapshotCompatibility() throws {
        let artifact: [String: Any] = ["id": "artifact-1", "title": "Saved checks", "kind": "checks", "text": "Recorded result"]
        let material: [String: Any] = ["id": "material-1", "kind": "note", "title": "Frozen source", "noteID": "note-1",
                                       "segmentIDs": [], "shared": true, "text": "Original frozen text", "noteRevision": 7,
                                       "sourceFingerprint": "frozen-source", "futureMaterial": ["keep": true]]
        let supported: [String: Any] = [
            "task": ["id": "manual:fixture", "title": "Frozen title", "text": "Frozen description", "status": "doing",
                     "owner": "", "due": "", "project": "", "revision": 2, "futureTask": "keep"],
            "materials": [material], "contextVersion": "recorded-v1", "generatedAt": 1_700_000_000, "truncated": false,
            "futureSnapshot": ["unsigned": UInt64.max, "signed": Int64.min, "values": [true, NSNull(), "keep"]]
        ]
        func decode(_ snapshot: Any?) throws -> TaskWorkspace {
            let base = TaskWorkspace(id: "manual:fixture", title: "Current title", text: "Current description", revision: 3,
                                     materials: [TaskMaterial(kind: "note", title: "Current source", noteID: "note-1")],
                                     materialCount: 1, historyCount: 1)
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
            var event: [String: Any] = ["id": "report-1", "kind": "report", "text": "Saved agent report", "actor": "Codex",
                                        "createdAt": 1_700_000_000, "artifacts": [artifact]]
            event["snapshot"] = snapshot
            object["history"] = [event]
            return try JSONDecoder().decode(TaskWorkspace.self, from: JSONSerialization.data(withJSONObject: object))
        }
        func recordedSnapshot(_ task: TaskWorkspace) throws -> Any? {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(task)) as! [String: Any]
            return (object["history"] as? [[String: Any]])?.first?["snapshot"]
        }
        func equalJSON(_ first: Any, _ second: Any) throws -> Bool {
            let firstData = try JSONSerialization.data(withJSONObject: ["value": first], options: [.sortedKeys])
            let secondData = try JSONSerialization.data(withJSONObject: ["value": second], options: [.sortedKeys])
            return firstData == secondData
        }
        var incomplete = supported
        incomplete.removeValue(forKey: "generatedAt")
        var future = supported
        var futureTask = future["task"] as! [String: Any]; futureTask["status"] = "future-status"; future["task"] = futureTask
        let unsupported: [Any] = [[String: Any](), incomplete, future, "future recorded format", [true, NSNull(), UInt64.max, Int64.min]]
        for value in unsupported {
            let task = try decode(value), event = task.history[0]
            expect(task.title == "Current title" && task.materials.count == 1 && task.history.count == 1,
                   "An unsupported historical snapshot must not discard its task, materials or history")
            expect(event.snapshot == nil && event.hasUnsupportedSnapshot && event.text == "Saved agent report" &&
                   event.artifacts.first?.text == "Recorded result", "An unsupported snapshot must remain distinct from a valid empty context and preserve its report/artifacts")
            let restored = try recordedSnapshot(task)
            expect(restored != nil, "Unsupported recorded JSON must remain in task exports")
            let sameJSON = try equalJSON(restored!, value)
            expect(sameJSON, "Unsupported snapshot JSON, including full-width integers, must round-trip")
        }
        let valid = try decode(supported), snapshot = valid.history[0].snapshot!
        expect(!valid.history[0].hasUnsupportedSnapshot && snapshot.task.title == "Frozen title" &&
               snapshot.materials[0].text == "Original frozen text", "Supported snapshots must render their recorded values, never current task data")
        let exported = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
        let sameExport = try equalJSON(exported, supported)
        expect(sameExport, "Snapshot export must retain unknown task, material and context fields")
        let encoded = String(decoding: try JSONEncoder().encode(valid), as: UTF8.self)
        expect(encoded.contains("18446744073709551615") && encoded.contains("-9223372036854775808"),
               "Recorded JSON must not round large Rust integers through Double")
        for value in [nil, NSNull()] as [Any?] {
            let event = try decode(value).history[0]
            expect(event.snapshot == nil && !event.hasUnsupportedSnapshot, "Absent and null snapshots mean no recorded snapshot")
        }
        print("PASS: event-local unsupported snapshots preserve task/report/artifacts and lossless frozen JSON exports")
    }
}

#if SWIFT_PACKAGE
final class CoreChecksTests: XCTestCase {
    func testContracts() throws { try CoreChecks.main() }
}
#endif
