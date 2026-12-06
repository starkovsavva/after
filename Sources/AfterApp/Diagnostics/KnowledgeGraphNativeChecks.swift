#if DEBUG
import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import AppKit
import SwiftUI

@MainActor
enum KnowledgeGraphNativeChecks {
    private struct Revisions: Decodable, Equatable {
        let workspaceRevision: UInt64
        let kbRevision: UInt64
    }

    private struct Graph: Decodable {
        struct Node: Decodable {
            let id: String
            let materialID: String
            let kind: String
            let title: String
        }

        struct Edge: Decodable {
            let sourceID: String
            let targetID: String
            var pair: [String] { [sourceID, targetID].sorted() }
        }

        let nodes: [Node]
        let edges: [Edge]
        let total: Int
    }

    private struct ToolbarFrames {
        let canvas: NSRect
        let ai: NSRect
        let zoom: NSRect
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
            throw AppError.message("The graph must not run a background job")
        })
        guard store.root.resolvingSymlinksInPath() == root else { throw AppError.message("Graph fixture root mismatch") }
        store.settings.features.knowledgeBase = true
        store.settings.features.assistant = false
        store.settings.features.semanticSearch = false
        guard store.saveSettings() else { throw AppError.message("Could not save graph fixture settings") }
        let pilot = "graph-pilot"
        let purchase = "graph-purchase"
        let privateFolder = "graph-private"
        var features = FolderFeatureOverrides()
        features.knowledgeBase = false
        var overrides = FolderOverrides()
        overrides.features = features
        guard store.notes.saveFolder(LibraryFolder(id: pilot, name: "Пилот")) != nil,
              store.notes.saveFolder(LibraryFolder(id: purchase, name: "Закупки")) != nil,
              store.notes.saveFolder(LibraryFolder(id: privateFolder, name: "Архив", overrides: overrides)) != nil else {
            throw AppError.message("Could not save graph fixture folders")
        }

        func writeTranscript(_ id: String, _ text: String) throws {
            let transcript = Transcript(duration: 16, segments: [
                Segment(id: 7, start: 10, end: 16, speaker: "speaker_1", text: text)
            ], warnings: [], model: "fixture")
            try store.write(transcript, store.meetingDirectory(id).appendingPathComponent("transcript.json"))
        }
        func meeting(_ id: String, _ title: String, folder: String, status: String = "transcribed",
                     kind: String? = nil, transcript: String? = nil) throws {
            var value = Meeting(title: title, source: "fixture.wav", status: status)
            value.id = id
            value.libraryKind = kind
            let directory = store.meetingDirectory(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try store.write(value, directory.appendingPathComponent("meta.json"))
            if let transcript { try writeTranscript(id, transcript) }
            guard store.notes.assignMeetingFolder(id, folderID: folder) else {
                throw AppError.message("Could not assign graph fixture meeting " + id)
            }
        }
        let pilotMeeting = "graph-design"
        let purchaseMeeting = "graph-supplier"
        let unavailableMeeting = "graph-unprocessed"
        let privateMeeting = "graph-private-meeting"
        let deletedMeeting = "graph-deleted-meeting"
        let cardDeck = "graph-cards"
        let excerpt = "Для упаковки выбрали керамику и терракотовый цвет."
        try meeting(pilotMeeting, "Дизайн первой партии", folder: pilot, transcript: excerpt)
        try meeting(purchaseMeeting, "Выбор поставщика", folder: purchase, status: "ready",
                    transcript: "Согласовали логистику и сроки производства.")
        try meeting(unavailableMeeting, "Импорт без транскрипта", folder: pilot, status: "imported")
        try meeting(privateMeeting, "Встреча в закрытой папке", folder: privateFolder, transcript: excerpt)
        try meeting(deletedMeeting, "Встреча в корзине", folder: pilot, transcript: excerpt)
        try meeting(cardDeck, "Учебная колода", folder: pilot, status: "ready", kind: "cards")
        store.reloadLibrary()
        store.trashMeeting(deletedMeeting)
        guard !store.meetings.contains(where: { $0.id == deletedMeeting }) else {
            throw AppError.message("Could not trash the graph fixture meeting")
        }
        store.notice = nil

        func note(_ id: String, _ title: String, text: String, folder: String? = nil,
                  meetingID: String? = nil, kind: String = "note") throws -> CapturedNote {
            let value = CapturedNote(id: id, text: text, kind: kind, meetingID: meetingID, title: title, folderID: folder)
            guard let saved = store.notes.save(value) else { throw AppError.message("Could not create graph note " + id) }
            return saved
        }
        let attached = try note("graph-label", "Этикетка", text: excerpt, meetingID: pilotMeeting)
        let linked = try note("graph-palette", "Палитра для запуска", text: excerpt, folder: pilot)
        let planning = try note("graph-timeline", "График согласования", text: "Образцы согласуем перед поставкой.", folder: pilot)
        let outside = try note("graph-purchase-palette", linked.title, text: "Логистика и сроки производства.", folder: purchase)
        _ = try note("graph-private-note", "Материал из закрытой папки", text: excerpt, folder: privateFolder)
        _ = try note("graph-task", "Задача по упаковке", text: excerpt, folder: pilot, kind: "task")
        let deleted = try note("graph-deleted-note", "Заметка в корзине", text: excerpt, folder: pilot)

        let bridge = try RustBridge.shared.get()
        func request(_ command: String, _ arguments: [String: Any] = [:]) throws -> Data {
            try bridge.request(root: root, command: command, arguments: arguments)
        }
        func revisions() throws -> Revisions { try JSONDecoder().decode(Revisions.self, from: request("kb-snapshot")) }
        func operation() throws -> [String: Any] {
            let current = try revisions()
            return ["operationID": UUID().uuidString.lowercased(), "action": "add",
                    "expectedWorkspaceRevision": current.workspaceRevision, "expectedKBRevision": current.kbRevision]
        }
        func link(_ from: CapturedNote, _ to: CapturedNote) throws {
            var input = try operation()
            input["fromID"] = from.id
            input["toID"] = to.id
            input["expectedFromRevision"] = from.revision
            input["expectedToRevision"] = to.revision
            _ = try request("kb-link-change", input)
        }
        func link(_ note: CapturedNote, to meetingID: String) throws {
            let data = try request("knowledge-meeting-suggestions", ["noteID": note.id, "noteRevision": note.revision])
            guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = response["items"] as? [[String: Any]],
                  let source = items.compactMap({ $0["source"] as? [String: Any] }).first(where: { $0["meetingID"] as? String == meetingID }),
                  source["kind"] as? String == "transcript", source["segmentID"] as? Int == 7 else {
                throw AppError.message("No canonical transcript fragment for graph link from " + note.id)
            }
            var input = try operation()
            input["noteID"] = note.id
            input["noteRevision"] = note.revision
            input["source"] = source
            _ = try request("kb-meeting-link-change", input)
        }
        try link(attached, linked)
        try link(linked, planning)
        try link(linked, outside)
        try link(planning, deleted)
        try link(attached, to: pilotMeeting)
        try link(linked, to: pilotMeeting)
        try link(outside, to: purchaseMeeting)
        store.notes.delete(deleted)
        guard store.notes.workspace.notes.first(where: { $0.id == deleted.id })?.trashedAt != nil else {
            throw AppError.message("Could not trash the graph fixture note")
        }

        let attachedNode = "note:" + attached.id
        let linkedNode = "note:" + linked.id
        let planningNode = "note:" + planning.id
        let outsideNode = "note:" + outside.id
        let designNode = "meeting:" + pilotMeeting
        let vendorNode = "meeting:" + purchaseMeeting
        let pilotNodes: Set<String> = [attachedNode, linkedNode, planningNode, designNode]
        let allNodes = pilotNodes.union([outsideNode, vendorNode])
        let attachedEdge = [attachedNode, designNode].sorted()
        let fragmentEdge = [linkedNode, designNode].sorted()
        let crossFolderEdge = [linkedNode, outsideNode].sorted()
        let pilotEdges: Set<[String]> = [attachedEdge, fragmentEdge, [attachedNode, linkedNode].sorted(), [linkedNode, planningNode].sorted()]
        let allEdges = pilotEdges.union([crossFolderEdge, [outsideNode, vendorNode].sorted()])

        func verify(_ folderID: String? = nil, nodes: Set<String>, edges: Set<[String]>) throws {
            let arguments: [String: Any] = folderID.map { ["folderID": $0] } ?? [:]
            let graph = try JSONDecoder().decode(Graph.self, from: request("kb-graph", arguments))
            guard graph.total == nodes.count, graph.nodes.count == nodes.count, Set(graph.nodes.map(\.id)) == nodes,
                  graph.nodes.allSatisfy({ ["note", "meeting"].contains($0.kind) && $0.id == $0.kind + ":" + $0.materialID }),
                  graph.edges.count == edges.count, Set(graph.edges.map(\.pair)) == edges else {
                throw AppError.message("Graph scope \(folderID ?? "all"): got nodes \(graph.nodes.map(\.id)) and edges \(graph.edges.map(\.pair))")
            }
            for node in graph.nodes where [linkedNode, outsideNode].contains(node.id) {
                guard node.title == linked.title else { throw AppError.message("An equal-title node lost its own material identity") }
            }
        }
        let initialRevisions = try revisions()
        try verify(nodes: allNodes, edges: allEdges)
        try verify(pilot, nodes: pilotNodes, edges: pilotEdges)
        try verify(purchase, nodes: [outsideNode, vendorNode], edges: [[outsideNode, vendorNode].sorted()])
        print("PASS: canonical graph joins live notes and processed meetings, collapses duplicate relations, and excludes hidden, trashed and unsupported materials")

        let accessibility = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let originalAX = NSApp.accessibilityAttributeValue(accessibility)
        NSApp.accessibilitySetValue(true, forAttribute: accessibility)
        defer { NSApp.accessibilitySetValue(originalAX, forAttribute: accessibility) }
        ThemeController.shared.configure(root: root)
        let size = NSSize(width: 1040, height: 700)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.contentView = nil }
        let graphTab = "knowledge.section.graph"
        let graphNode = "knowledge.graph.node."

        func show(dark: Bool) async throws -> NSView {
            let host = NSHostingView(rootView: LocalizedInterfaceRoot(content: MainView().environmentObject(store)
                .environment(\.colorScheme, dark ? .dark : .light).background(Ink.paper)))
            host.sizingOptions = []
            host.frame = NSRect(origin: .zero, size: size)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            try await wait("Knowledge Base did not appear in the sidebar", host: host, window: window) {
                NativeTabNavigation.contains("library.knowledge", in: host)
            }
            return host
        }
        func nodeButtons(in host: NSView) -> Set<String> {
            Set(NativeTabNavigation.nodes(in: host).compactMap { node in
                guard node.enabled, let id = node.identifier, id.hasPrefix(graphNode) else { return nil }
                return String(id.dropFirst(graphNode.count))
            })
        }
        func accessibleText(_ identifier: String, in host: NSView) -> String {
            NativeTabNavigation.nodes(in: host).filter { $0.identifier == identifier }.map { node in
                let selector = NSSelectorFromString("accessibilityLabel")
                let label = (node.object as? any NSAccessibilityProtocol)?.accessibilityLabel()
                    ?? (node.object.responds(to: selector) ? node.object.perform(selector)?.takeUnretainedValue() as? String : nil)
                    ?? ""
                return [node.value ?? "", label].joined(separator: " ")
            }.joined(separator: " ")
        }
        func openGraph(_ host: NSView, nodes: Set<String>) async throws {
            try NativeTabNavigation.press("library.knowledge", in: host)
            try await wait("Knowledge Base did not show the Graph tab", host: host, window: window) {
                NativeTabNavigation.contains(graphTab, in: host)
            }
            try NativeTabNavigation.press(graphTab, in: host)
            try await wait("Graph buttons did not match the visible folder", host: host, window: window) {
                NativeTabNavigation.isSelected(graphTab, in: host) && nodeButtons(in: host) == nodes
            }
        }

        let lightHost = try await show(dark: false)
        try await openGraph(lightHost, nodes: allNodes)
        try capture(lightHost, path: root.appendingPathComponent("knowledge-graph-light.png"))
        _ = try await checkToolbarGeometry(in: lightHost, window: window, size: size, theme: "light")
        try await wait("Graph count was inaccessible: " + accessibleText("knowledge.graph", in: lightHost),
                       host: lightHost, window: window) {
            accessibleText("knowledge.graph", in: lightHost).contains(LF("Связей: {0}", arguments: [String(allEdges.count)]))
        }

        let host = try await show(dark: true)
        try await openGraph(host, nodes: allNodes)
        try capture(host, path: root.appendingPathComponent("knowledge-graph-dark.png"))
        let panels = try await checkToolbarGeometry(in: host, window: window, size: size, theme: "dark")
        try await checkBackgroundDrag(beside: panels.ai, in: panels.canvas, host: host, window: window,
                                      graphNodePrefix: graphNode)
        try await checkBackgroundDrag(beside: panels.zoom, in: panels.canvas, host: host, window: window,
                                      graphNodePrefix: graphNode)
        print("PASS: both themes keep compact graph controls inside the canvas; the background beside each panel pans normally")
        let configuredMode = store.settings.mode
        store.settings.mode = "cloud"
        let setupButton = "knowledge.graph.ai.configure"
        try await wait("Graph did not offer model setup from its toolbar", host: host, window: window) {
            NativeTabNavigation.nodes(in: host).contains { $0.identifier == setupButton && $0.enabled && $0.frame?.isEmpty == false } &&
                !NativeTabNavigation.contains("knowledge.graph.ai.local-model-required", in: host)
        }
        try NativeTabNavigation.click(setupButton, in: host, window: window)
        try await wait("Model setup did not open the AI settings", host: host, window: window) {
            store.showingSettings && store.settingsSection == "ai"
        }
        store.showingSettings = false
        store.settings.mode = configuredMode
        try await wait("Graph controls did not return after closing model settings", host: host, window: window) {
            window.attachedSheet == nil && accessibilityFrame("knowledge.graph.zoom.in", in: host) != nil
        }
        print("PASS: the graph toolbar opens model settings without an inline setup message")
        func checkZoom(_ control: String, shows percentage: String) async throws {
            try NativeTabNavigation.click("knowledge.graph." + control, in: host, window: window)
            try await wait("Graph zoom did not reach \(percentage)%", host: host, window: window) {
                accessibleText("knowledge.graph.zoom.value", in: host).contains(percentage)
            }
        }
        try await checkZoom("zoom.out", shows: "80")
        try await checkZoom("zoom.in", shows: "100")
        try await checkZoom("zoom.in", shows: "125")
        NotificationCenter.default.post(name: .knowledgeLinksChanged, object: store.root)
        try await wait("A link-only refresh hid or reset the current zoom", host: host, window: window) {
            NativeTabNavigation.contains("knowledge.graph.loading", in: host) &&
                accessibleText("knowledge.graph.zoom.value", in: host).contains("125")
        }
        try await wait("Zoom did not survive reloading the same graph", host: host, window: window) {
            !NativeTabNavigation.contains("knowledge.graph.loading", in: host) &&
                accessibleText("knowledge.graph.zoom.value", in: host).contains("125")
        }
        try await checkZoom("fit", shows: "100")
        guard nodeButtons(in: host) == allNodes else { throw AppError.message("Fit did not restore all graph buttons") }
        try NativeTabNavigation.press("folder.select." + pilot, in: host)
        try await wait("Switching folders did not update the open graph", host: host, window: window) {
            store.folderSelection == pilot && NativeTabNavigation.isSelected(graphTab, in: host) && nodeButtons(in: host) == pilotNodes
        }
        try capture(host, path: root.appendingPathComponent("knowledge-graph-folder.png"))

        try NativeTabNavigation.click(graphNode + linkedNode, in: host, window: window)
        try await wait("Graph did not open the exact independent note", host: host, window: window) {
            store.librarySection == "inbox" && store.notes.selectedNoteID == linked.id
        }
        try await openGraph(host, nodes: pilotNodes)
        try NativeTabNavigation.press(graphNode + attachedNode, in: host)
        try await wait("Graph did not open the attached note in its meeting", host: host, window: window) {
            store.librarySection == "meetings" && store.selection == pilotMeeting && store.tab == "notes"
                && store.notes.selectedNoteID == attached.id
        }
        try await openGraph(host, nodes: pilotNodes)
        try NativeTabNavigation.press(graphNode + designNode, in: host)
        try await wait("Graph did not open the exact meeting transcript", host: host, window: window) {
            store.librarySection == "meetings" && store.selection == pilotMeeting && store.tab == "transcript"
        }
        print("PASS: native Graph zoom and fit work, folder changes update the view, and nodes open the exact note, meeting note and transcript")

        try await openGraph(host, nodes: pilotNodes)
        try await checkZoom("zoom.in", shows: "125")
        try writeTranscript(pilotMeeting, "Запись обновлена. Цвет обсудят на следующей встрече.")
        try NativeTabNavigation.press("knowledge.topics.refresh", in: host)
        try await wait("Graph refresh did not remove the stale relation while preserving zoom", host: host, window: window) {
            accessibleText("knowledge.graph", in: host).contains(LF("Связей: {0}", arguments: [String(pilotEdges.count - 1)])) &&
                accessibleText("knowledge.graph.zoom.value", in: host).contains("125")
        }
        try verify(pilot, nodes: pilotNodes, edges: pilotEdges.subtracting([fragmentEdge]))
        try verify(nodes: allNodes, edges: allEdges.subtracting([fragmentEdge]))
        guard try revisions() == initialRevisions, store.jobs.jobs.isEmpty else {
            throw AppError.message("Opening or refreshing the graph changed canonical notes/links or started a job")
        }
        print("PASS: zoom survives same-scope refreshes; source edits remove only stale fragment relations without changing canonical revisions or starting jobs")
    }

    private static func accessibilityFrame(_ identifier: String, in host: NSView) -> NSRect? {
        NativeTabNavigation.nodes(in: host).lazy.filter { $0.identifier == identifier }
            .compactMap(\.frame).first { !$0.isEmpty && [$0.minX, $0.minY, $0.width, $0.height].allSatisfy(\.isFinite) }
    }

    private static func checkToolbarGeometry(in host: NSView, window: NSWindow, size: NSSize, theme: String) async throws -> ToolbarFrames {
        let canvasIDs = ["knowledge.graph.canvas", "knowledge.graph"]
        let aiGroup = "knowledge.graph.ai.toolbar"
        let zoomGroup = "knowledge.graph.zoom.toolbar"
        let automatic = "knowledge.graph.ai.automatic"
        let aiActions = ["knowledge.graph.ai.build", "knowledge.graph.ai.configure"]
        let zoomActions = ["knowledge.graph.zoom.out", "knowledge.graph.zoom.in", "knowledge.graph.fit"]
        let watched = Set(canvasIDs + [aiGroup, zoomGroup, automatic, "knowledge.graph.ai.undo"] + aiActions + zoomActions)
        let tolerance: CGFloat = 2
        var available = ""
        var frames: ToolbarFrames?
        try await wait("Graph toolbar accessibility frames missing in \(theme) theme. AX: \(available)", host: host, window: window) {
            let observed = NativeTabNavigation.nodes(in: host).compactMap { node -> (String, NSRect?, String)? in
                guard let id = node.identifier, watched.contains(id) else { return nil }
                return (id, node.frame, node.role ?? "unknown role")
            }
            available = observed.map { "\($0.0) [\($0.2)] \($0.1.map(String.init(describing:)) ?? "no frame")" }.joined(separator: "; ")
            func frame(_ id: String, matching fits: (NSRect) -> Bool = { _ in true }) -> NSRect? {
                observed.lazy.filter { $0.0 == id }.compactMap { $0.1 }.first {
                    !$0.isEmpty && [$0.minX, $0.minY, $0.width, $0.height].allSatisfy(\.isFinite) && fits($0)
                }
            }
            let windowBounds = window.convertToScreen(host.convert(host.bounds, to: nil)).insetBy(dx: -tolerance, dy: -tolerance)
            let canvas = canvasIDs.lazy.compactMap { id in
                frame(id) { $0.width >= size.width * 0.55 && $0.height >= size.height * 0.55 && windowBounds.contains($0) }
            }.first
            let aiControls = frame(automatic).flatMap { toggle in
                aiActions.lazy.compactMap { frame($0) }.first.map { toggle.union($0) }
            }
            let zoomControls = zoomActions.compactMap { frame($0) }
            let zoomUnion = zoomControls.count == zoomActions.count ? zoomControls.reduce(NSRect.null) { $0.union($1) } : nil
            // Some SwiftUI accessibility trees flatten the control groups. Measure
            // the actual buttons in those trees and prove the surrounding hit area by dragging.
            let ai = frame(aiGroup) { bounds in aiControls.map(bounds.insetBy(dx: -tolerance, dy: -tolerance).contains) ?? true } ?? aiControls
            let zoom = frame(zoomGroup) { bounds in zoomUnion.map(bounds.insetBy(dx: -tolerance, dy: -tolerance).contains) ?? true } ?? zoomUnion
            guard let canvas, let ai, let zoom else { return false }
            frames = ToolbarFrames(canvas: canvas, ai: ai, zoom: zoom)
            return true
        }
        guard let frames else { throw AppError.message("Graph toolbar frames unavailable") }
        let canvas = frames.canvas
        let ai = frames.ai
        let zoom = frames.zoom
        let paddedCanvas = canvas.insetBy(dx: -tolerance, dy: -tolerance)
        let insets = [canvas.maxY - ai.maxY, zoom.minY - canvas.minY, canvas.maxX - ai.maxX, canvas.maxX - zoom.maxX]
        guard abs(host.bounds.width - size.width) <= tolerance, abs(host.bounds.height - size.height) <= tolerance,
              paddedCanvas.contains(ai), paddedCanvas.contains(zoom), !ai.intersects(zoom),
              ai.minY > zoom.maxY, abs(ai.maxX - zoom.maxX) <= 8,
              insets.allSatisfy({ (-tolerance...32).contains($0) }),
              ai.minX >= canvas.minX + 80, zoom.minX >= canvas.minX + 80 else {
            throw AppError.message("Graph toolbar geometry in \(theme): host \(host.bounds), canvas \(canvas), AI \(ai), zoom \(zoom). AX: \(available)")
        }
        return frames
    }

    private static func checkBackgroundDrag(beside panel: NSRect, in canvas: NSRect, host: NSView, window: NSWindow,
                                            graphNodePrefix: String) async throws {
        let nodes = NativeTabNavigation.nodes(in: host).compactMap { node -> (id: String, frame: NSRect)? in
            guard let id = node.identifier, id.hasPrefix(graphNodePrefix), let frame = node.frame, !frame.isEmpty else { return nil }
            return (id, frame)
        }
        // Use the unoccupied part of the panel's own horizontal band. A spanning
        // overlay or a separate toolbar row would swallow this drag of the canvas.
        let offsets: [CGFloat] = [24, 40, 56]
        let starts = offsets.map { NSPoint(x: canvas.minX + $0, y: panel.midY) }
        guard let start = starts.first(where: { point in
            point.x + 40 < panel.minX && !nodes.contains { $0.frame.insetBy(dx: -3, dy: -3).contains(point) }
        }), let reference = nodes.first(where: { $0.frame.maxX + 50 < canvas.maxX }) else {
            throw AppError.message("Graph backdrop drag geometry missing beside \(panel)")
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let events: [(NSEvent.EventType, CGFloat)] = [(.leftMouseDown, 0), (.leftMouseDragged, 8), (.leftMouseDragged, 40), (.leftMouseUp, 40)]
        for (type, dx) in events {
            let point = window.convertPoint(fromScreen: NSPoint(x: start.x + dx, y: start.y))
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw AppError.message("Graph backdrop drag event unavailable")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await wait("Graph backdrop did not pan beside floating controls at \(start)", host: host, window: window) {
            accessibilityFrame(reference.id, in: host).map { $0.midX > reference.frame.midX + 15 } == true
        }
        try NativeTabNavigation.click("knowledge.graph.fit", in: host, window: window)
        try await wait("Fit did not restore the panned graph", host: host, window: window) {
            accessibilityFrame(reference.id, in: host).map { abs($0.midX - reference.frame.midX) < 2 } == true
        }
    }

    private static func wait(_ message: @autoclosure () -> String, host: NSView, window: NSWindow, until: () -> Bool) async throws {
        for _ in 0..<600 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if until() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw AppError.message(message())
    }

    private static func capture(_ view: NSView, path: URL) throws {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw AppError.message("Graph screenshot bitmap is unavailable")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw AppError.message("Graph screenshot encoding failed")
        }
        try png.write(to: path, options: .atomic)
    }
}
#endif
