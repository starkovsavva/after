import AfterPlatform
#if DEBUG
@testable import AfterPlatformMacOS
#else
import AfterPlatformMacOS
#endif
#if DEBUG
import Foundation
import AfterCore

@MainActor
enum ReleaseNotesNativeChecks {
    static func run() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("after-release-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
            if try !value() { throw AppError.message(message) }
        }
        func fixture(_ name: String, _ values: [String: Any]) throws -> URL {
            let root = parent.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try JSONSerialization.data(withJSONObject: values).write(to: root.appendingPathComponent("guidance.json"))
            return root
        }
        func preferences(_ root: URL) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("guidance.json"))) as! [String: Any]
        }
        let knowledgeRoot = try fixture("knowledge-upgrade", ["introSeen": true, "knownVersion": "0.17.6.5", "lastLaunchedVersion": "0.17.6.5"])
        let knowledge = GuidanceController(version: "0.18.0")
        knowledge.configure(root: knowledgeRoot, preview: false)
        knowledge.updateFeatures(AppFeatures())
        knowledge.considerStartup(hasMeetings: true)
        let latestUpdates = knowledge.featureGroups.flatMap(\.updates)
        try expect(knowledge.presentation == .whatsNew && knowledge.previousVersion == "0.17.6.5", "Knowledge release preserves the previous installed version")
        try expect(Set(latestUpdates.map(\.id)).isSuperset(of: ["knowledgeBase", "semanticSearch", "tasks", "assistant", "recording"]), "The release explains each shipped workflow")
        try expect(knowledge.featureGroups.contains { $0.group == .disabled && $0.updates.contains { $0.id == "knowledgeBase" } }, "Announcing a new optional feature does not enable it")
        try expect(!latestUpdates.flatMap(\.changes).contains { $0.id == "recording.microphone-route" }, "Already installed release changes must not appear as new")
        knowledge.complete()
        let knowledgeReopen = GuidanceController(version: "0.18.0")
        knowledgeReopen.configure(root: knowledgeRoot, preview: false)
        knowledgeReopen.considerStartup(hasMeetings: true)
        try expect(knowledgeReopen.presentation == nil, "This release is announced once after completion")
        let patchRoot = try fixture("patch-upgrade", ["introSeen": true, "knownVersion": "0.18.0", "lastLaunchedVersion": "0.18.0"])
        let patch = GuidanceController(version: "0.18.1")
        patch.configure(root: patchRoot, preview: false)
        patch.updateFeatures(AppFeatures())
        patch.considerStartup(hasMeetings: true)
        let patchUpdates = patch.featureGroups.flatMap(\.updates)
        let earlierChangeIDs = Set(ReleaseNotesCatalog.updates(from: "0.17.6.5", through: "0.18.0").flatMap(\.changes).map(\.id))
        try expect(patch.presentation == .whatsNew && patch.previousVersion == "0.18.0" && patch.previousVersionIsExact,
                   "The patch must retain its exact installed baseline")
        try expect(patch.changeCounts.added == 0 && patch.changeCounts.changed == 1 && patch.changeCounts.fixed == 5,
                   "0.18.1 announces only its interface change and five fixes")
        try expect(!patchUpdates.contains { $0.isNewFeature } && !patch.featureGroups.contains { $0.group == .new },
                   "The patch must not announce fixes as new features")
        try expect(earlierChangeIDs.isDisjoint(with: Set(patchUpdates.flatMap(\.changes).map(\.id))),
                   "An upgrade from 0.18.0 must not repeat its historical additions")
        let patchRoutes = ["knowledgeBase": "features", "queue": "ai", "summary": "ai", "transcription": "speech"]
        try expect(Set(patchUpdates.map(\.id)) == Set(patchRoutes.keys), "The patch must explain exactly its shipped fixes and interface updates")
        patch.complete()
        let patchReopen = GuidanceController(version: "0.18.1")
        patchReopen.configure(root: patchRoot, preview: false)
        patchReopen.updateFeatures(AppFeatures())
        patchReopen.considerStartup(hasMeetings: true)
        try expect(patchReopen.presentation == nil, "A completed patch announcement must not repeat on launch")
        for (feature, route) in patchRoutes {
            patchReopen.presentWhatsNew(); patchReopen.selectFeature(feature); patchReopen.openFeatureSettings(feature)
            try expect(patchReopen.takeAction() == .settings(route) && patchReopen.takeAction() == nil,
                       "Patch settings actions must route once to the correct section: " + feature)
        }
        print("PASS: 0.18.0→0.18.1 contains only current fixes/interface changes, preserves historical notes, routes settings correctly and announces once")
        let materialRoot = try fixture("material-filters-upgrade", ["introSeen": true, "knownVersion": "0.18.2", "lastLaunchedVersion": "0.18.2"])
        let material = GuidanceController(version: "0.18.3")
        material.configure(root: materialRoot, preview: false)
        material.updateFeatures(AppFeatures()); material.considerStartup(hasMeetings: true)
        let materialUpdates = material.featureGroups.flatMap(\.updates)
        try expect(material.presentation == .whatsNew && material.previousVersion == "0.18.2" &&
                   Set(materialUpdates.map(\.id)) == ["notes", "cards", "appearance"],
                   "0.18.3 upgrade must announce exactly notes, cards and appearance changes")
        try expect(material.changeCounts.added == 0 && material.changeCounts.changed == 3 && material.changeCounts.fixed == 3,
                   "0.18.3 must contain three interface updates and three provenance/editor fixes")
        try expect(materialUpdates.first { $0.id == "notes" }?.requiredFeature == nil &&
                   materialUpdates.first { $0.id == "notes" }?.settingsSection == "notes" &&
                   materialUpdates.first { $0.id == "cards" }?.requiredFeature == .cards &&
                   materialUpdates.first { $0.id == "cards" }?.settingsSection == "ai" &&
                   materialUpdates.first { $0.id == "appearance" }?.requiredFeature == nil &&
                   materialUpdates.first { $0.id == "appearance" }?.settingsSection == "appearance",
                   "Release settings must route notes and appearance directly while keeping cards feature-gated")
        try expect(!materialUpdates.flatMap(\.changes).contains { change in
            let text = change.textKey.lowercased()
            return text.contains("смыслов") || text.contains("по смыслу") || text.contains("свободн")
        }, "0.18.3 must not claim a semantic or freephrase filter")

        let currentVersion = "0.19.0"
        let currentRoot = try fixture("current-upgrade", [
            "introSeen": true, "knownVersion": "0.18.3", "lastLaunchedVersion": "0.18.3"
        ])
        let current = GuidanceController(version: currentVersion)
        current.configure(root: currentRoot, preview: false)
        current.considerStartup(hasMeetings: true)

        try expect(current.presentation == .whatsNew && current.previousVersion == "0.18.3" && current.previousVersionIsExact,
                   "The 0.19.0 upgrade must show What’s New from the exact installed 0.18.3 baseline")
        let currentUpdates = current.featureGroups.flatMap(\.updates)
        let expectedChanges: [String: Set<String>] = [
            "knowledgeBase": ["knowledge.graph", "knowledge.collections-workspace"],
            "assistant": ["assistant.library-answers"],
            "projects": ["projects.meeting-brief"],
            "cards": ["cards.example-stays-open"]
        ]
        for (featureID, expectedIDs) in expectedChanges {
            let shownIDs = currentUpdates.first { $0.id == featureID }?.changes.map(\.id) ?? []
            try expect(expectedIDs.isSubset(of: Set(shownIDs)), "0.19.0 must explain the shipped changes for " + featureID)
        }
        let currentChangeIDs = Set(currentUpdates.flatMap(\.changes).map(\.id))
        let pastChangeIDs = ReleaseNotesCatalog.updates(from: "0.17.6.1", through: "0.18.3").flatMap(\.changes).map(\.id)
        try expect(currentChangeIDs.isDisjoint(with: pastChangeIDs), "0.19.0 must exclude changes from already installed versions")
        try expect(current.featureGroups.contains { $0.group == .disabled && $0.updates.contains { $0.id == "knowledgeBase" } },
                   "Graph and Collections release notes must retain the Knowledge Base feature gate")
        current.selectFeature("cards")
        current.complete()
        try expect(try preferences(currentRoot)["knownVersion"] as? String == currentVersion, "Closing What’s New must persist acceptance of 0.19.0")
        let currentReopen = GuidanceController(version: currentVersion)
        currentReopen.configure(root: currentRoot, preview: false)
        currentReopen.considerStartup(hasMeetings: true)
        try expect(currentReopen.presentation == nil, "An accepted 0.19.0 release must not open again on launch")
        currentReopen.presentWhatsNew()
        let reopenedChangeIDs = Set(currentReopen.featureGroups.flatMap(\.updates).flatMap(\.changes).map(\.id))
        try expect(reopenedChangeIDs == currentChangeIDs && !currentReopen.isUnread("cards") && currentReopen.isUnread("knowledgeBase"),
                   "Manual reopening must keep the same release changes and per-feature read state")
        print("PASS: exact 0.18.3→0.19.0 upgrade shows only current changes, retains feature gating and read status, and announces once")

        let nextRoot = try fixture("architecture-upgrade", [
            "introSeen": true, "knownVersion": "0.19.0", "lastLaunchedVersion": "0.19.0"
        ])
        let next = GuidanceController(version: "0.20.0")
        next.configure(root: nextRoot, preview: false)
        next.considerStartup(hasMeetings: true)
        let nextIDs = Set(next.featureGroups.flatMap(\.updates).flatMap(\.changes).map(\.id))
        try expect(next.presentation == .whatsNew &&
                   next.previousVersion == "0.19.0" && next.previousVersionIsExact &&
                   nextIDs == ["recording.track-integrity", "notes.background-save", "notes.reload-failure",
                               "knowledge.note-search", "queue.meeting-refresh"],
                   "Only new changes belong to the exact 0.19.0 to 0.20.0 upgrade")
        next.complete()
        let again = GuidanceController(version: "0.20.0")
        again.configure(root: nextRoot, preview: false)
        again.considerStartup(hasMeetings: true)
        try expect(again.presentation == nil, "An accepted 0.20.0 release must not open twice")
        print("PASS: 0.19.0 to 0.20.0 shows current changes once")

        let rows = GuidanceController(version: "0.21.0")
        rows.configure(root: nextRoot, preview: false)
        rows.considerStartup(hasMeetings: true)
        let rowsIDs = Set(rows.featureGroups.flatMap(\.updates).flatMap(\.changes).map(\.id))
        try expect(ReleaseNotesCatalog.latestVersion == "0.21.0" && rows.presentation == .whatsNew &&
                   rows.previousVersion == "0.20.0" && rows.previousVersionIsExact &&
                   rowsIDs == ["notes.row-storage", "knowledge.meeting-index", "assistant.local-hybrid"],
                   "0.21.0 must describe the storage change, meeting index and hybrid search")
        rows.complete()
        let reopenRows = GuidanceController(version: "0.21.0")
        reopenRows.configure(root: nextRoot, preview: false)
        reopenRows.considerStartup(hasMeetings: true)
        try expect(reopenRows.presentation == nil, "An accepted 0.21.0 upgrade must not open twice")
        print("PASS: 0.20.0 to 0.21.0 shows current changes once")

        let root = try fixture("upgrade", ["introSeen": true, "knownVersion": "0.17.6.4", "lastLaunchedVersion": "0.17.6.4"])
        for (name, history) in [("empty-prior-guide", ["knownVersion": "0.17.6.4"]),
                                ("empty-prior-launch", ["lastLaunchedVersion": "0.17.6.4"])] {
            let existingRoot = try fixture(name, history)
            let existing = GuidanceController(version: "0.17.6.5")
            existing.configure(root: existingRoot, preview: false)
            existing.considerStartup(hasMeetings: false)
            try expect(existing.presentation == .whatsNew, "A previous guide or exact launch must take precedence over intro in an empty library")
        }
        let delayed = GuidanceController(version: "0.17.6.5")
        delayed.configure(root: root, preview: false)
        delayed.considerStartup(hasMeetings: true, canPresent: false)
        try expect(delayed.presentation == nil, "Busy or dirty editors must defer release notes")
        try expect(try preferences(root)["knownVersion"] as? String == "0.17.6.4", "Deferring must not accept an unseen update")
        let controller = GuidanceController(version: "0.17.6.5")
        controller.configure(root: root, preview: false)
        try expect(controller.previousVersion == "0.17.6.4" && controller.previousVersionIsExact,
                   "Pending release must keep its exact previous launch across restart")
        controller.seedUsage(["recording"])
        controller.considerStartup(hasMeetings: true)
        try expect(controller.presentation == .whatsNew, "A patch upgrade must present after the work/draft gate clears")
        try expect(controller.featureGroups.first?.group == .new, "New workflows must be discoverable before existing updates")
        try expect(controller.featureGroups.contains { $0.group == .used && $0.updates.contains { $0.id == "recording" } },
                   "Observed recording usage must personalize the used group")
        try expect(controller.featureGroups.contains { $0.group == .disabled && $0.updates.contains { $0.id == "calendar" } },
                   "Disabled optional workflows must remain distinct from used workflows")
        try expect(controller.changeCounts.added == 2 && controller.changeCounts.changed == 1 && controller.changeCounts.fixed == 6,
                   "Release counts must come from the exact current catalogue")
        controller.selectFeature("recording")
        try expect(!controller.isUnread("recording") && controller.isUnread("calendar"), "Only the viewed feature must become read")
        controller.finishPresentation()
        try expect(controller.isUnread("calendar"), "Closing release notes must not mark hidden features as read")
        let reopened = GuidanceController(version: "0.17.6.5")
        reopened.configure(root: root, preview: false)
        reopened.considerStartup(hasMeetings: true)
        try expect(reopened.presentation == nil, "An accepted version must not interrupt every launch")
        reopened.presentWhatsNew()
        try expect(!reopened.isUnread("recording") && reopened.isUnread("calendar"), "Per-feature read state must survive reopening")
        reopened.selectFeature("calendar")
        reopened.openFeatureSettings("calendar")
        try expect(reopened.presentation == nil && reopened.takeAction() == .settings("features") && reopened.takeAction() == nil,
                   "Disabled feature settings must queue once after the guide closes")
        reopened.presentWhatsNew(); reopened.selectFeature("sources"); reopened.openFeatureSettings("sources")
        try expect(reopened.takeAction() == .settings("ai"), "Each enabled workflow must route to its settings section")

        let legacyRoot = try fixture("legacy", ["introSeen": true, "knownVersion": "0.17.6.2", "knownFeatureRelease": "0.16"])
        let legacy = GuidanceController(version: "0.17.6.5")
        legacy.configure(root: legacyRoot, preview: false)
        try expect(legacy.previousVersion == "0.17.6.2" && !legacy.previousVersionIsExact,
                   "Legacy guide version must never be claimed as an exact previous app launch")
        legacy.considerStartup(hasMeetings: true)
        let historical = legacy.featureGroups.flatMap(\.updates).flatMap(\.changes).map(\.id)
        try expect(historical.contains("recording.video-pool") && historical.contains("appearance.icon") && !historical.contains("summary.profile-unicode"),
                   "Skipped versions must include actual later releases and exclude the baseline release")
        try expect(Set(historical).count == historical.count, "Merged feature notes must not repeat a change ID")
        legacy.finishPresentation()
        let downgrade = GuidanceController(version: "0.17.6.4")
        downgrade.configure(root: legacyRoot, preview: false)
        downgrade.considerStartup(hasMeetings: true)
        try expect(downgrade.presentation == nil, "A downgrade must not automatically show an upgrade announcement")
        downgrade.presentWhatsNew(); downgrade.finishPresentation()
        try expect(try preferences(legacyRoot)["knownVersion"] as? String == "0.17.6.5", "Manual viewing on a downgrade must not lower the accepted release")
        let returnToCurrent = GuidanceController(version: "0.17.6.5")
        returnToCurrent.configure(root: legacyRoot, preview: false)
        returnToCurrent.considerStartup(hasMeetings: true)
        try expect(returnToCurrent.presentation == nil, "Returning to an already accepted version must not repeat its announcement")

        let usageRoot = try fixture("usage", ["introSeen": true])
        let usage = GuidanceController(version: "0.17.6.5")
        usage.configure(root: usageRoot, preview: false)
        usage.seedUsage([])
        var features = AppFeatures(); features.calendar = true
        usage.updateFeatures(features)
        try expect(usage.featureGroups.contains { $0.group == .other && $0.updates.contains { $0.id == "calendar" } },
                   "An enabled feature without actual usage must remain Other")
        usage.recordUsage("calendar")
        try expect(usage.featureGroups.contains { $0.group == .used && $0.updates.contains { $0.id == "calendar" } },
                   "Observed navigation may promote an enabled feature to Used")
        usage.recordUsage("actual meeting text must never be stored")
        usage.recordUsage("import", root: parent.appendingPathComponent("foreign-library"))
        usage.recordUsage("cards"); usage.recordUsage("semanticSearch")
        let storedUsage = try preferences(usageRoot)["usedFeatureIDs"] as? [String] ?? []
        try expect(Set(storedUsage) == ["calendar", "cards", "semanticSearch"], "Only known feature IDs for this library may persist, even before they have release notes")
        let original = try Data(contentsOf: usageRoot.appendingPathComponent("guidance.json"))
        let preview = GuidanceController(version: "0.17.6.5")
        preview.configure(root: usageRoot, preview: true)
        preview.seedUsage(["import"]); preview.presentWhatsNew(); preview.selectFeature("recording"); preview.complete()
        try expect(try Data(contentsOf: usageRoot.appendingPathComponent("guidance.json")) == original, "Preview must not change release or usage preferences")
        print("PASS: release version migration, deferred startup, exact/legacy baselines, skipped releases, grouping, per-feature unread and settings routes")
    }
}
#endif
