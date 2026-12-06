import AfterPlatform
#if DEBUG
@testable import AfterPlatformMacOS
#else
import AfterPlatformMacOS
#endif
import AfterLocalization
#if DEBUG
import AppKit
import Darwin
import Foundation
import AfterCore
import SwiftUI

@MainActor
enum KnowledgeTopicsNativeChecks {
    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard ProcessInfo.processInfo.arguments.contains("--preview"), let path = env["POSLE_DATA_DIR"],
              let library = env["POSLE_RUST_LIBRARY"], FileManager.default.fileExists(atPath: library) else {
            throw AppError.message("Disposable preview and Rust library required")
        }
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard ["/private/tmp", "/tmp"].contains(root.deletingLastPathComponent().path),
              root.lastPathComponent.hasPrefix("posle-native-check-") else { throw AppError.message("Disposable root required") }
        let store = AppStore(preview: true)
        store.settings.features.knowledgeBase = true
        guard store.saveSettings() else { throw AppError.message("Could not save feature settings") }
        try await MaterialFilterNativeChecks.run(app: store, root: root)
        store.librarySection = "knowledge"
        let host = NSHostingView(rootView: KnowledgeBaseView().environmentObject(store))
        host.sizingOptions = []; host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        let mode = NSAccessibility.Attribute(rawValue:"AXEnhancedUserInterface")
        let prior = NSApp.accessibilityAttributeValue(mode)
        NSApp.accessibilitySetValue(true, forAttribute: mode)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; NSApp.accessibilitySetValue(prior, forAttribute: mode) }
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find("knowledge.materials.empty", in: host) != nil }
        let initialLanguage = UILocalization.shared.language
        let initialOverride = ProcessInfo.processInfo.environment["POSLE_UI_LANGUAGE"]
        for language in [UILanguage.ru, .en] {
            setenv("POSLE_UI_LANGUAGE", language.rawValue, 1)
            guard UILocalization.shared.setLanguage(language) else { throw AppError.message("Cannot set empty-state language") }
            let empty = NSHostingView(rootView: LocalizedInterfaceRoot(content: MainView().environmentObject(store).background(Ink.paper)))
            empty.sizingOptions = []; empty.frame = NSRect(x:0,y:0,width:1040,height:700)
            window.setContentSize(empty.frame.size); window.contentView = empty
            try await wait {
                empty.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                return find("knowledge.materials.new-note", in: empty) != nil &&
                    NativeTabNavigation.isSelected("knowledge.section.materials", in: empty) &&
                    NativeTabNavigation.nodes(in: empty).contains { $0.identifier == "knowledge.topics.refresh" && $0.enabled }
            }
            try captureFrame(empty, to: root.appendingPathComponent("knowledge-empty-" + language.rawValue + ".png"))
        }
        if let initialOverride { setenv("POSLE_UI_LANGUAGE", initialOverride, 1) } else { unsetenv("POSLE_UI_LANGUAGE") }
        _ = UILocalization.shared.setLanguage(initialLanguage)
        window.contentView = host; window.setContentSize(host.frame.size)
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find("knowledge.materials.record", in: host) != nil }
        guard let record = find("knowledge.materials.record", in: host), press(record), store.showingRecord else {
            throw AppError.message("Empty knowledge page did not offer the recording setup")
        }
        store.showingRecord = false
        guard let create = find("knowledge.materials.new-note", in: host), press(create),
              let createdID = store.notes.selectedNoteID, store.librarySection == "inbox",
              store.notes.notes.contains(where: { $0.id == createdID }) else {
            throw AppError.message("Empty knowledge page did not create and open a note")
        }
        guard let created = store.notes.notes.first(where: { $0.id == createdID }) else { throw AppError.message("Missing new note") }
        store.notes.delete(created)
        guard store.notes.save(CapturedNote(id:"orphan-note",text:"Маяк у моря",title:"Одинокая запись")) != nil else {
            throw AppError.message("Could not create ungrouped fixture note")
        }
        store.librarySection = "knowledge"
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find("knowledge.material.note:orphan-note", in: host) != nil }
        guard find("knowledge.material.note:" + createdID, in: host) == nil,
              find("knowledge.topic.note.orphan-note", in: host) == nil else {
            throw AppError.message("Materials leaked Trash or required topic generation")
        }
        guard let first = find("knowledge.material.note:orphan-note", in: host), press(first), store.notes.selectedNoteID == "orphan-note" else {
            throw AppError.message("Ungrouped material could not be opened")
        }
        store.librarySection = "knowledge"
        guard let firstCollectionsTab = find("knowledge.section.collections", in: host), press(firstCollectionsTab) else {
            throw AppError.message("Collections tab unavailable")
        }
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find("knowledge.collections.empty", in: host) != nil &&
                find("knowledge.collections.navigator", in: host) != nil &&
                NativeTabNavigation.nodes(in: host).contains { $0.identifier == "knowledge.collection.create" && $0.enabled }
        }
        guard find("knowledge.collection.detail", in: host) == nil else {
            throw AppError.message("Empty Collections showed a saved collection detail")
        }
        try captureFrame(host, to: root.appendingPathComponent("knowledge-collections-empty.png"))
        guard let createCollection = find("knowledge.collection.create", in:host), press(createCollection) else {
            throw AppError.message("Cannot create a collection without suggested topics")
        }
        try await wait {
            guard let sheet = window.attachedSheet?.contentView else { return false }
            sheet.layoutSubtreeIfNeeded(); return find("knowledge.collection.pick.orphan-note", in:sheet) != nil
        }
        guard let collectionWindow = window.attachedSheet else { throw AppError.message("Collection sheet unavailable") }
        try edit(collectionWindow, placeholder:L("Название подборки"), text:"Маяк — подборка")
        guard let manualSheet = window.attachedSheet?.contentView,
              let manualChoice = find("knowledge.collection.pick.orphan-note", in:manualSheet), press(manualChoice) else {
            throw AppError.message("Cannot choose a note for a new collection")
        }
        try await Task.sleep(for:.milliseconds(150)); manualSheet.layoutSubtreeIfNeeded()
        guard let manualConfirm = find("knowledge.collection.pick.confirm", in:manualSheet), press(manualConfirm) else {
            throw AppError.message("Cannot save a manual collection")
        }
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find("knowledge.collection.detail", in: host) != nil &&
                find("knowledge.collection.note.orphan-note", in: host) != nil
        }
        for name in ["a","b","c","d"] {
            guard store.notes.save(CapturedNote(id:"topic-\(name)",
                text:"Пилотный бюджет, условия договора и закупки", title:"Пилот \(name)")) != nil else {
                throw AppError.message("Could not create fixture notes")
            }
        }
        store.notes.reload(); store.librarySection = "knowledge"
        let bridge=try RustBridge.shared.get()
        func dictionary(_ data: Data) throws -> [String:Any] {
            guard let object=try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
                throw AppError.message("Expected object")
            }
            return object
        }
        func topics() throws -> [String: Any] {
            let snapshot = try dictionary(bridge.request(root: root, command: "kb-snapshot"))
            return try dictionary(bridge.request(root: root, command: "kb-topics", arguments: [
                "expectedWorkspaceRevision": snapshot["workspaceRevision"]!,
                "expectedKBRevision": snapshot["kbRevision"]!
            ]))
        }
        func suggestedTopicID(in response: [String: Any], containing noteID: String) throws -> String {
            let row = (response["topics"] as? [[String: Any]])?.first { topic in
                (topic["sources"] as? [[String: Any]])?.contains { $0["noteID"] as? String == noteID } == true
            }
            guard let id = row?["id"] as? String else { throw AppError.message("Missing suggested topic containing " + noteID) }
            return id
        }
        func pressWhenReady(_ id: String, in view: NSView) async throws {
            try await wait {
                view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                return NativeTabNavigation.nodes(in: view).contains { $0.identifier == id && $0.enabled }
            }
            try NativeTabNavigation.press(id, in: view)
        }
        let suggestionsID = "knowledge.collections.suggestions"
        let candidateNoteID = "knowledge.topic.note.topic-a"
        let savedNoteID = "knowledge.collection.note.topic-a"
        let orphanMemberID = "knowledge.collection.note.orphan-note"
        try await pressWhenReady(suggestionsID, in: host)
        try await pressWhenReady("knowledge.topics.settings", in: host)
        guard find("knowledge.suggestions.heading", in: host) != nil,
              find(orphanMemberID, in: host) == nil,
              store.showingSettings,
              store.settingsSection == (store.isFeatureEnabled(.semanticSearch) ? "semantic" : "features") else {
            throw AppError.message("Suggestions did not focus the suggestions pane or open the appropriate semantic settings")
        }
        store.showingSettings = false
        store.isRecording = true
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find("knowledge.topics.paused", in: host) != nil }
        store.isRecording = false
        let topicID = try suggestedTopicID(in: topics(), containing: "topic-a")
        let openTopicID = "knowledge.topic.open." + topicID
        let saveID = "knowledge.topic.save." + topicID
        let duplicateID = "knowledge.topic.duplicate." + topicID
        try await pressWhenReady(openTopicID, in: host)
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find(candidateNoteID, in: host) != nil }
        try await pressWhenReady(saveID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find("knowledge.collection.detail", in: host) != nil && find(savedNoteID, in: host) != nil
        }
        let collected = try topics()
        guard let collections = collected["collections"] as? [[String: Any]],
              let manualID = collections.first(where: { $0["name"] as? String == "Маяк — подборка" })?["id"] as? String else {
            throw AppError.message("Manual collection did not preserve its chosen name")
        }
        guard let collectionID=collections.first(where: { value in
                (value["sources"] as? [[String:Any]])?.contains { $0["noteID"] as? String == "topic-a" } == true
            })?["id"] as? String else {
            throw AppError.message("Missing saved collection")
        }
        let manualRowID = "knowledge.collection.open." + manualID
        let savedRowID = "knowledge.collection.open." + collectionID
        try await pressWhenReady(manualRowID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find(orphanMemberID, in: host) != nil && find(savedNoteID, in: host) == nil
        }
        try await pressWhenReady(suggestionsID, in: host)
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find(duplicateID, in: host) != nil }
        guard find(candidateNoteID, in: host) == nil, find(saveID, in: host) == nil, find(orphanMemberID, in: host) == nil else {
            throw AppError.message("An identical suggestion still showed duplicate members or a duplicate save action")
        }
        try await pressWhenReady(duplicateID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find(savedNoteID, in: host) != nil && find(orphanMemberID, in: host) == nil &&
                find("knowledge.suggestions.heading", in: host) == nil
        }
        let addID="knowledge.collection.add.\(collectionID)"
        guard let add=find(addID,in:host),press(add) else {throw AppError.message("Cannot add notes to collection")}
        try await wait {
            window.attachedSheet?.contentView?.layoutSubtreeIfNeeded()
            guard let root=window.attachedSheet?.contentView else {return false}
            return find("knowledge.collection.pick.orphan-note",in:root) != nil
        }
        guard let sheet=window.attachedSheet?.contentView,
              let choice=find("knowledge.collection.pick.orphan-note",in:sheet),press(choice) else {
            throw AppError.message("Cannot select the note")
        }
        try await Task.sleep(for:.milliseconds(150))
        sheet.layoutSubtreeIfNeeded(); window.attachedSheet?.displayIfNeeded()
        guard let confirm=find("knowledge.collection.pick.confirm",in:sheet),press(confirm) else {
            throw AppError.message("Cannot select and add the note")
        }
        let removeID="knowledge.collection.remove.\(collectionID).orphan-note"
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            // The same note already belongs to the earlier manual collection.
            // Wait for this add to finish and its exact collection to refresh.
            return window.attachedSheet == nil && NativeTabNavigation.nodes(in: host).contains {
                $0.identifier == removeID && $0.enabled
            } && find(orphanMemberID, in: host) != nil
        }
        let addedTopics = try topics()
        guard (addedTopics["collections"] as? [[String: Any]])?.contains(where: { value in
            value["id"] as? String == collectionID &&
            (value["sources"] as? [[String: Any]])?.contains(where: { $0["noteID"] as? String == "orphan-note" }) == true
        }) == true else { throw AppError.message("Adding the note did not commit to the intended collection") }
        try await pressWhenReady(suggestionsID, in: host)
        try await pressWhenReady(openTopicID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find(candidateNoteID, in: host) != nil && find(duplicateID, in: host) == nil
        }
        try await pressWhenReady(savedRowID, in: host)
        try await pressWhenReady(removeID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find(savedNoteID, in: host) != nil && find(orphanMemberID, in: host) == nil
        }
        func setCollectionHidden(_ hidden: Bool) throws {
            let current = try topics()
            guard let revision = (current["collections"] as? [[String: Any]])?
                .first(where: { $0["id"] as? String == collectionID })?["revision"],
                  let workspaceRevision = current["workspaceRevision"], let kbRevision = current["kbRevision"] else {
                throw AppError.message("Saved collection revision unavailable")
            }
            _ = try bridge.request(root: root, command: "kb-collection-change", arguments: [
                "action": hidden ? "hide" : "unhide", "collectionID": collectionID, "expectedRevision": revision,
                "expectedWorkspaceRevision": workspaceRevision, "expectedKBRevision": kbRevision,
                "operationID": UUID().uuidString.lowercased()
            ])
        }
        try setCollectionHidden(true)
        try await pressWhenReady("knowledge.topics.refresh", in: host)
        let hiddenToggleID = "knowledge.collections.show-hidden"
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find(hiddenToggleID, in: host) != nil && find(savedRowID, in: host) == nil &&
                find(orphanMemberID, in: host) != nil
        }
        try await pressWhenReady(suggestionsID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find("knowledge.suggestions.heading", in: host) != nil
        }
        guard find(duplicateID, in: host) == nil, find(openTopicID, in: host) == nil, find(saveID, in: host) == nil else {
            throw AppError.message("A hidden exact match resurfaced in Suggestions")
        }
        try await pressWhenReady(hiddenToggleID, in: host)
        try await pressWhenReady(duplicateID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find(savedNoteID, in: host) != nil && find(orphanMemberID, in: host) == nil
        }
        try await pressWhenReady(hiddenToggleID, in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find(savedRowID, in: host) == nil && find(orphanMemberID, in: host) != nil
        }
        try setCollectionHidden(false)
        try await pressWhenReady("knowledge.topics.refresh", in: host)
        try await pressWhenReady(suggestionsID, in: host)
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find(duplicateID, in: host) != nil }
        guard let materialsTab = find("knowledge.section.materials", in:host), press(materialsTab) else { throw AppError.message("Materials tab unavailable") }
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find("knowledge.material.note:orphan-note", in: host) != nil
        }
        guard find("knowledge.input", in: host) == nil, find("knowledge.section.ask", in: host) == nil else {
            throw AppError.message("The materials tab still exposes a separate Search or Ask control")
        }
        guard let collectionsTab = find("knowledge.section.collections", in:host), press(collectionsTab) else { throw AppError.message("Collections tab unavailable") }
        try await pressWhenReady(suggestionsID, in: host)
        try await pressWhenReady(duplicateID, in: host)
        try await wait { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); return find(savedNoteID, in: host) != nil }
        try captureFrame(host, to: root.appendingPathComponent("knowledge-topics.png"))
        try await pressWhenReady(savedNoteID, in: host)
        try await wait { store.librarySection == "inbox" && store.notes.selectedNoteID == "topic-a" }
        let meetingDirectory=root.appendingPathComponent("meetings/topic-meeting")
        try FileManager.default.createDirectory(at:meetingDirectory,withIntermediateDirectories:true)
        var topicMeeting=Meeting(title:"Пилот встречи",source:"audio.mp3",status:"ready")
        topicMeeting.id="topic-meeting"; topicMeeting.createdAt = Date().timeIntervalSince1970 + 60; topicMeeting.duration = 125
        try store.write(topicMeeting,meetingDirectory.appendingPathComponent("meta.json"))
        try store.write(Transcript(duration:2,segments:[Segment(id:1,start:0,end:2,speaker:"speaker_1",
            text:"Пилотный бюджет, условия договора и закупки")],warnings:[],model:"fixture"),
            meetingDirectory.appendingPathComponent("transcript.json"))
        let secondDirectory = root.appendingPathComponent("meetings/topic-meeting-later")
        try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
        var later = topicMeeting; later.id = "topic-meeting-later"; later.createdAt += 86_400; later.duration = 240
        try store.write(later, secondDirectory.appendingPathComponent("meta.json"))
        try store.write(Transcript(duration:2,segments:[Segment(id:1,start:0,end:2,speaker:"speaker_1",
            text:"Пилотный бюджет, условия договора и закупки")],warnings:[],model:"fixture"),
            secondDirectory.appendingPathComponent("transcript.json"))
        guard KnowledgeMaterialPresentation.metadata(topicMeeting) != KnowledgeMaterialPresentation.metadata(later),
              KnowledgeMaterialPresentation.suggestionTitle(terms: []) == L("Связанные материалы"),
              KnowledgeMaterialPresentation.suggestionTitle(terms: ["бюджет", "пилот"]) == "Бюджет · пилот" else {
            throw AppError.message("Identical meeting titles or keyword topics have ambiguous labels")
        }
        store.reloadLibrary()
        let mixedResult = try JSONDecoder().decode(MixedTopicResult.self, from: bridge.request(
            root: root, command: "kb-mixed-topics", arguments: ["requestID": UUID().uuidString.lowercased(), "offset": 0]
        ))
        guard let mixedTopicID = mixedResult.topics.first(where: { topic in
            topic.sources.contains { $0.meetingID == "topic-meeting" }
        })?.id else { throw AppError.message("Mixed fixture did not produce the expected meeting suggestion") }
        store.librarySection = "knowledge"
        try await pressWhenReady(suggestionsID, in: host)
        try await pressWhenReady("knowledge.mixed.topic." + mixedTopicID, in: host)
        try await pressWhenReady("knowledge.mixed.source.meeting:topic-meeting", in: host)
        try await wait { store.selection == "topic-meeting" && store.tab == "transcript" }
        guard store.librarySection == "meetings" else {
            throw AppError.message("Mixed topic did not open its exact meeting")
        }
        try await pressWhenReady("knowledge.section.materials", in: host)
        try await wait {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return find("knowledge.suggestions.heading", in: host) == nil
        }
        window.contentView = nil
        // Long titles and multiple suggestions exercise the independent detail pane.
        for (group, text) in [("music", "Оркестр репетиция симфония скрипка дирижёр"),
                              ("space", "Телескоп орбита спутник галактика космонавт"),
                              ("cooking", "Карамель рецепт десерт пекарня конфета"),
                              ("weather", "Циклон прогноз осадки метеостанция ураган"),
                              ("fashion", "Хлопок вышивка фурнитура выкройка рукав"),
                              ("hiking", "Перевал поход палатка тропа альпинизм")] {
            for number in 1...4 {
                guard store.notes.save(CapturedNote(id:"layout-\(group)-\(number)", text:text,
                    createdAt: topicMeeting.createdAt - 3600, updatedAt: topicMeeting.createdAt - 3600,
                    title:"\(text) — \(text) — \(number)")) != nil else {
                    throw AppError.message("Could not create layout fixture")
                }
            }
        }
        store.notes.reload(); store.librarySection = "knowledge"
        let layoutTopics = try topics()
        let musicTopicID = try suggestedTopicID(in: layoutTopics, containing: "layout-music-4")
        let spaceTopicID = try suggestedTopicID(in: layoutTopics, containing: "layout-space-4")
        let musicSourceID = "knowledge.topic.note.layout-music-4"
        let spaceSourceID = "knowledge.topic.note.layout-space-4"
        let originalLanguage = UILocalization.shared.language
        let originalLanguageOverride = ProcessInfo.processInfo.environment["POSLE_UI_LANGUAGE"]
        defer {
            if let originalLanguageOverride { setenv("POSLE_UI_LANGUAGE", originalLanguageOverride, 1) }
            else { unsetenv("POSLE_UI_LANGUAGE") }
            _ = UILocalization.shared.setLanguage(originalLanguage)
        }
        for language in [UILanguage.ru, .en] {
            // Normal --check-* runs pin Russian. Override that diagnostic
            // default explicitly so the English screenshot really is English.
            setenv("POSLE_UI_LANGUAGE", language.rawValue, 1)
            guard UILocalization.shared.setLanguage(language), UILocalization.shared.resolvedLanguage == language.rawValue,
                  L("База знаний") == (language == .ru ? "База знаний" : "Knowledge base") else {
                throw AppError.message("Could not resolve fixture language")
            }
            store.knowledgeSection = "materials"
            let main = NSHostingView(rootView: LocalizedInterfaceRoot(content: MainView().environmentObject(store).background(Ink.paper)))
            main.sizingOptions = []; main.frame = NSRect(x:0,y:0,width:1040,height:700)
            window.makeFirstResponder(nil); window.setContentSize(main.frame.size); window.contentView = main
            try await wait {
                main.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                return find("knowledge.material.meeting:topic-meeting", in:main) != nil &&
                    NativeTabNavigation.isSelected("knowledge.section.materials", in:main) &&
                    NativeTabNavigation.nodes(in:main).contains { $0.identifier == "knowledge.topics.refresh" && $0.enabled }
            }
            let suffix = language == .ru ? "" : "-en"
            try captureFrame(main, to:root.appendingPathComponent("knowledge-materials\(suffix).png"))
            let refreshButtons = NativeTabNavigation.nodes(in:main).filter { $0.identifier?.hasSuffix(".refresh") == true && $0.identifier?.hasPrefix("knowledge.") == true }
            guard refreshButtons.count == 1, let tab = find("knowledge.section.collections", in:main), press(tab) else {
                throw AppError.message("Knowledge must have one refresh action and an operable Collections tab")
            }
            try await wait {
                main.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                return NativeTabNavigation.isSelected("knowledge.section.collections", in:main) &&
                    find("knowledge.collections.navigator", in: main) != nil &&
                    find("knowledge.collection.detail", in: main) != nil &&
                    find("knowledge.collection.detail-scroll", in: main) != nil
            }
            let controls = NativeTabNavigation.nodes(in: main)
            let createFrame = controls.first { $0.identifier == "knowledge.collection.create" }?.frame
            let addFrame = controls.first { $0.identifier == "knowledge.collection.add." + collectionID }?.frame
            let menuFrame = controls.first { $0.identifier == "knowledge.collection.actions." + collectionID }?.frame
            guard let createFrame, let addFrame, let menuFrame,
                  !createFrame.isEmpty, !addFrame.isEmpty, !menuFrame.isEmpty,
                  abs(createFrame.maxY - addFrame.maxY) <= 2,
                  abs(addFrame.midY - menuFrame.midY) <= 2,
                  addFrame.maxX <= menuFrame.minX else {
                throw AppError.message("Collection header buttons do not align in " + language.rawValue)
            }
            try captureFrame(main, to:root.appendingPathComponent("knowledge-full\(suffix).png"))
            try await pressWhenReady(suggestionsID, in: main)
            do {
                try await wait {
                    main.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    return find("knowledge.suggestions.heading", in: main) != nil &&
                        find("knowledge.mixed.topic." + mixedTopicID, in: main) != nil &&
                        find(savedRowID, in: main) != nil && find(manualRowID, in: main) != nil
                }
            } catch {
                try? captureFrame(main, to:root.appendingPathComponent("knowledge-suggestions-failure\(suffix).png"))
                throw error
            }
            try captureFrame(main, to:root.appendingPathComponent("knowledge-suggestions\(suffix).png"))
            guard let navigatorRow = NativeTabNavigation.nodes(in: main).first(where: { $0.identifier == suggestionsID }),
                  let navigatorFrame = navigatorRow.frame, !navigatorFrame.isEmpty,
                  let scroll = descendants(main, as: NSScrollView.self).first(where: {
                      let frame = window.convertToScreen($0.contentView.convert($0.contentView.bounds, to: nil))
                      return frame.minX > navigatorFrame.midX && frame.width > 350
                  }), let document = scroll.documentView else {
                throw AppError.message("Suggestions have no scrollable detail pane beside the fixed navigator at 1040×700")
            }
            func reveal(_ row: String) async throws {
                document.scroll(.zero)
                for _ in 0..<18 {
                    try await Task.sleep(for: .milliseconds(80))
                    main.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    let clip = scroll.contentView
                    let viewport = window.convertToScreen(clip.convert(clip.bounds, to: nil))
                    if let frame = NativeTabNavigation.nodes(in: main).first(where: { $0.identifier == row })?.frame,
                       !frame.isEmpty, viewport.contains(NSPoint(x: frame.midX, y: frame.midY)) { return }
                    let next = min(clip.bounds.minY + scroll.contentSize.height / 2,
                                   document.bounds.height - scroll.contentSize.height)
                    guard next > clip.bounds.minY else { break }
                    document.scroll(NSPoint(x: 0, y: next))
                }
                throw AppError.message("The detail pane could not scroll to " + row)
            }
            let musicRowID = "knowledge.topic.open." + musicTopicID
            let spaceRowID = "knowledge.topic.open." + spaceTopicID
            try await reveal(musicRowID)
            try await pressWhenReady(musicRowID, in: main)
            try await reveal(musicSourceID)
            try await reveal(spaceRowID)
            try await pressWhenReady(spaceRowID, in: main)
            try await reveal(musicRowID)
            guard find(musicSourceID, in: main) == nil else {
                throw AppError.message("Two note suggestions remained expanded")
            }
            try await reveal(spaceSourceID)
            let endFrame = NativeTabNavigation.nodes(in: main).first(where: { $0.identifier == suggestionsID })?.frame
            guard scroll.contentView.bounds.minY > 0, let endFrame,
                  abs(endFrame.midX - navigatorFrame.midX) < 1, abs(endFrame.midY - navigatorFrame.midY) < 1 else {
                throw AppError.message("Scrolling Suggestions did not reach the long note while keeping the navigator fixed")
            }
            try captureFrame(main, to:root.appendingPathComponent("knowledge-full-bottom\(suffix).png"))
            try await pressWhenReady("knowledge.section.materials", in: main)
            try await wait {
                main.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                return find("knowledge.suggestions.heading", in: main) == nil
            }
        }
        print("PASS: empty library creates a note or opens recording setup; ungrouped materials open and form a manual collection")
        print("PASS: one refresh action, readable keyword titles, and dates distinguish equal meeting titles")
        print("PASS: fixed collection navigator and independently scrolling suggestions at 1040×700 in Russian and English")
        print("PASS: mixed topics include published meetings and open their validated transcript")
        print("PASS: focused saved collections, hidden toggle, exact note links, and identical suggestions open the saved collection")
        // Keep the isolated lifecycle controller as the only reader of this fixture's topic index.
        window.orderOut(nil)
        window.contentView = nil
        try await mixedNavigationLifecycle(store: store)
        try await KnowledgeRebuildNativeChecks.run(store: store)
        try await KnowledgeCollectionPickerNativeChecks.run(store: store)
    }
    private static func mixedNavigationLifecycle(store: AppStore) async throws {
        let gate = MixedSourceValidationGate()
        let controller = KnowledgeMixedTopicsController { root, command, arguments in
            if command == "kb-topic-source-validate" { await gate.pause() }
            return try await KnowledgeMixedTopicsController.liveRequest(root: root, command: command, arguments: arguments)
        }
        let previousFolder = store.folderSelection, previousSelection = store.selection
        let previousSection = store.librarySection, previousFeatures = store.settings.features
        defer {
            controller.stop(root: store.root); gate.release()
            store.folderSelection = previousFolder; store.settings.features = previousFeatures
            store.selection = previousSelection; store.librarySection = previousSection
        }
        func loadSource() async throws -> MixedTopicSource {
            store.folderSelection = nil; store.settings.features = previousFeatures
            store.selection = nil; store.librarySection = "knowledge"
            controller.load(store: store, offset: 0)
            try await wait { !controller.busy }
            guard let source = controller.result?.topics.flatMap(\.sources).first(where: { $0.meetingID == "topic-meeting" }) else {
                throw AppError.message("Mixed navigation lifecycle fixture missing: " + (controller.error ?? "no source"))
            }
            return source
        }
        for invalidation in ["dismiss", "folder", "features", "reload", "query"] {
            let source = try await loadSource()
            let differentSource = MixedTopicSource(kind: source.kind, noteID: source.noteID, meetingID: source.meetingID,
                revision: source.revision, title: source.title, fingerprint: source.fingerprint + ".changed",
                source: source.source, partial: source.partial)
            guard controller.open(differentSource, store: store) == nil else {
                throw AppError.message("Mixed navigation accepted an outdated fingerprint merely because its ID matched")
            }
            guard let pending = controller.open(source, store: store) else { throw AppError.message("Mixed navigation did not start") }
            try await wait { gate.waiting }
            switch invalidation {
            case "dismiss": controller.stop(root: store.root)
            case "folder": store.folderSelection = "another-scope"
            case "features": store.settings.features.knowledgeBase = false
            case "query":
                controller.cancelOpening()
                guard controller.result != nil else { throw AppError.message("Query cancellation discarded loaded suggestions") }
            default: controller.load(store: store, offset: 0)
            }
            // The boundary deliberately ignores task cancellation like a
            // blocking FFI call; the real Rust validation still runs afterward.
            gate.release(); await pending.value
            guard store.selection == nil, store.librarySection == "knowledge", !controller.opening, controller.error == nil else {
                throw AppError.message("Late mixed navigation published after " + invalidation)
            }
        }
        let source = try await loadSource()
        guard let pending = controller.open(source, store: store) else { throw AppError.message("Current mixed navigation did not start") }
        try await wait { gate.waiting }; gate.release(); await pending.value
        guard store.selection == "topic-meeting", store.tab == "transcript", controller.error == nil else {
            throw AppError.message("Current mixed source did not open after real Rust validation")
        }
        print("PASS: mixed-source validation cannot reopen a dismissed page or stale folder/features/results/query; exact source fingerprints and current navigation are preserved")
    }
    private static func descendants<T:NSView>(_ root:NSView, as type:T.Type) -> [T] {
        (root as? T).map { [$0] } ?? root.subviews.flatMap { descendants($0, as:type) }
    }
    private static func captureFrame(_ view:NSView, to url:URL) throws {
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        guard let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) else {throw AppError.message("Knowledge snapshot failed")}
        view.cacheDisplay(in:view.bounds,to:bitmap)
        guard let rendered=bitmap.cgImage,
              let opaque=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:bitmap.pixelsWide,pixelsHigh:bitmap.pixelsHigh,
                                          bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,
                                          colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
              let graphics=NSGraphicsContext(bitmapImageRep:opaque) else {throw AppError.message("Opaque knowledge snapshot failed")}
        let bounds=CGRect(x:0,y:0,width:bitmap.pixelsWide,height:bitmap.pixelsHigh)
        graphics.cgContext.setFillColor(NSColor.windowBackgroundColor.cgColor);graphics.cgContext.fill(bounds)
        graphics.cgContext.draw(rendered,in:bounds)
        guard let png=opaque.representation(using:.png,properties:[:]) else {throw AppError.message("Knowledge PNG failed")}
        try png.write(to:url)
    }
    private static func edit(_ window:NSWindow,placeholder:String,text:String) throws {
        func fields(_ root:NSView)->[NSTextField] {
            (root as? NSTextField).map { [$0] } ?? root.subviews.flatMap(fields)
        }
        guard let root=window.contentView,
              let field=fields(root).first(where:{$0.placeholderString==placeholder}) else {
            throw AppError.message("Search field not found")
        }
        window.makeFirstResponder(field)
        guard let editor=field.currentEditor() as? NSTextView else {throw AppError.message("Search editor not available")}
        editor.selectAll(nil); editor.insertText(text,replacementRange:editor.selectedRange())
    }
    private static func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<1500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AppError.message("Knowledge topics UI timed out at line \(line)")
    }
    private static func find(_ id: String, in root: NSView) -> NSObject? {
        // SwiftUI sections expose some rows through accessibilityContents,
        // especially after removing a nested NSScrollView. Use the shared
        // public traversal rather than assuming every row is an AX child.
        NativeTabNavigation.nodes(in:root).first { $0.identifier == id }?.object
    }
    private static func press(_ object: NSObject) -> Bool {
        if let button = object as? NSButton, button.isEnabled { button.performClick(nil); return true }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method, to: Press.self)(object, selector)
    }
}
@MainActor
private final class MixedSourceValidationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func pause() async { await withCheckedContinuation { continuation = $0 } }
    func release() {
        let pending = continuation; continuation = nil; pending?.resume()
    }
}

#endif
