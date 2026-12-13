import AfterPlatform
#if DEBUG
@testable import AfterPlatformMacOS
#else
import AfterPlatformMacOS
#endif
#if DEBUG
import AppKit
import Foundation
import AfterCore

/// Deterministic task/calendar merge and private persistence checks. No calendar access prompt,
/// EKEventStore instance, user events, Google/Yandex accounts or network requests.
@MainActor
enum CalendarNativeChecks {
    static func run() async throws {
        guard ProcessInfo.processInfo.arguments.contains("--preview"),
              let path = ProcessInfo.processInfo.environment["POSLE_DATA_DIR"] else {
            throw AppError.message("Calendar checks need an explicit preview fixture")
        }
        let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard ["/tmp", "/private/tmp"].contains(root.deletingLastPathComponent().path),
              root.lastPathComponent.hasPrefix("posle-native-check-"),
              !FileManager.default.fileExists(atPath: root.appendingPathComponent("calendar-data").path) else {
            throw AppError.message("Calendar checks need an empty /private/tmp/posle-native-check-* fixture")
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let link = CalendarTaskLink(taskID: "note:123", calendarID: "test", title: "Подготовить вопросы", start: now, end: now.addingTimeInterval(1800),
                                    lastTaskText: "Подготовить вопросы", lastTaskCompleted: false, lastEventTitle: "○ Подготовить вопросы")
        let unchanged = CalendarTaskMerge.decide(link: link, taskText: link.lastTaskText, taskCompleted: false, remoteTitle: link.lastEventTitle, writable: true)
        try expect(unchanged.remoteTitle == nil && unchanged.taskCompleted == nil && !unchanged.conflict, "An unchanged link must not write anything")
        let complete = CalendarTaskMerge.decide(link: link, taskText: link.lastTaskText, taskCompleted: true, remoteTitle: link.lastEventTitle, writable: true)
        try expect(complete.remoteTitle == "✓ Подготовить вопросы" && complete.taskCompleted == nil, "Local completion must update only the managed title")
        let externalDone = CalendarTaskMerge.decide(link: link, taskText: link.lastTaskText, taskCompleted: false, remoteTitle: "✓ Подготовить вопросы", writable: true)
        try expect(externalDone.taskCompleted == true && externalDone.remoteTitle == nil, "Calendar completion must update the task without rewriting the event")
        let externalName = CalendarTaskMerge.decide(link: link, taskText: link.lastTaskText, taskCompleted: false, remoteTitle: "○ Внешнее название блока", writable: true)
        try expect(externalName.remoteTitle == nil && externalName.taskCompleted == nil && !externalName.conflict, "External block rename must be preserved")
        let combined = CalendarTaskMerge.decide(link: link, taskText: link.lastTaskText, taskCompleted: true, remoteTitle: "○ Внешнее название блока", writable: true)
        try expect(combined.remoteTitle == "✓ Внешнее название блока", "Completion must preserve an independently renamed calendar block")
        var canonical = link; canonical.eventID = "original-event"
        try expect(canonical.isCanonicalEvent(identifier: "original-event", url: canonical.marker), "Original managed event lost its task identity")
        try expect(!canonical.isCanonicalEvent(identifier: "duplicated-event", url: canonical.marker), "A copied calendar block with the same URL must not edit the original task block")
        try expect(!canonical.isCanonicalEvent(identifier: "original-event", url: nil), "An unrelated or unmarked event must not inherit a task link")
        var pending = link; pending.eventID = ""
        try expect(!pending.isCanonicalEvent(identifier: "", url: pending.marker), "A pending creation intent cannot impersonate an existing event")
        print("PASS: task/calendar completion merges, external rename preservation, canonical event identity and no redundant writes")
        let simultaneous = CalendarTaskMerge.decide(link: link, taskText: "Моя правка", taskCompleted: false, remoteTitle: "○ Правка календаря", writable: true)
        try expect(simultaneous.conflict && simultaneous.remoteTitle == nil && simultaneous.taskCompleted == nil, "Simultaneous edits must not overwrite each other")
        let readOnly = CalendarTaskMerge.decide(link: link, taskText: "Моя правка", taskCompleted: false, remoteTitle: link.lastEventTitle, writable: false)
        try expect(readOnly.writeBlocked && readOnly.remoteTitle == nil, "Read-only/recurring calendar cannot be rewritten")
        let unknown = CalendarTaskMerge.decide(link: link, taskText: link.lastTaskText, taskCompleted: false, remoteTitle: "Завершено, готово, [done]", writable: true)
        try expect(unknown.taskCompleted == nil && unknown.remoteTitle == nil, "Unknown title text must not fabricate completion")
        var conflicted = link; conflicted.conflict = true
        let sticky = CalendarTaskMerge.decide(link: conflicted, taskText: link.lastTaskText, taskCompleted: false, remoteTitle: link.lastEventTitle, writable: true)
        try expect(sticky.conflict && sticky.remoteTitle == nil, "An unresolved conflict cannot silently disappear")
        try expect(CalendarTaskLink.plainTitle("✓ Договор") == "Договор" && CalendarTaskLink.plainTitle("Готово") == "Готово", "Prefix parsing must preserve plain titles")
        print("PASS: simultaneous edits stay protected, missing markers do not fabricate status and read-only events stay untouched")
        let object: [String: Any] = ["id": "summary:meeting:0", "meetingID": "meeting", "title": "Демо", "text": "Проверить договор", "owner": "", "due": "", "completed": false, "segmentIDs": [1, 2]]
        var summaryTask = try JSONDecoder().decode(LibraryTask.self, from: JSONSerialization.data(withJSONObject: object))
        let originalSignature = CalendarTaskLink.signature(for: summaryTask)
        var legacy = CalendarTaskLink(taskID: summaryTask.id, calendarID: "fixture", title: summaryTask.text,
            start: now, end: now.addingTimeInterval(600), lastTaskText: summaryTask.text,
            lastTaskCompleted: false, lastEventTitle: summaryTask.text)
        legacy.sourceSignature = originalSignature
        var stable = summaryTask; stable.id = "summary:meeting:source-hash"
        try expect(legacy.replacement(in: [stable])?.id == stable.id, "Legacy calendar link must migrate only to an exact source fingerprint")
        var duplicate = stable; duplicate.id += "-duplicate"
        try expect(legacy.replacement(in: [stable, duplicate]) == nil, "Ambiguous source identity must not retarget a calendar link")
        var changed = stable; changed.segmentIDs = [99]
        try expect(legacy.replacement(in: [changed]) == nil, "A reused summary position must not acquire an old calendar link")
        var canonicalJSON = object
        canonicalJSON["id"] = "manual:canonical"; canonicalJSON["noteID"] = "canonical"
        canonicalJSON["text"] = "Проверить договор и дополнение"
        canonicalJSON["taskOrigin"] = ["meetingID": "meeting", "itemSignature": "source-hash", "sourceText": "Проверить договор", "segmentIDs": [1, 2], "summaryTaskID": "summary:meeting:source-hash"]
        let canonicalTask = try JSONDecoder().decode(LibraryTask.self, from: JSONSerialization.data(withJSONObject: canonicalJSON))
        try expect(legacy.replacement(in: [canonicalTask])?.id == canonicalTask.id, "Materialization must preserve the original calendar association despite task additions")
        summaryTask.text = "Другая задача на том же месте"
        try expect(CalendarTaskLink.signature(for: summaryTask) != originalSignature, "Regenerated summary index must not impersonate the original task")
        summaryTask.text = "Проверить договор"; summaryTask.segmentIDs = [4, 9]
        try expect(CalendarTaskLink.signature(for: summaryTask) != originalSignature, "Changed source references must invalidate a summary task link")
        summaryTask.noteID = "stable-note"
        try expect(CalendarTaskLink.signature(for: summaryTask) == nil, "Manual note edits must retain their stable identity")
        print("PASS: regenerated summary tasks cannot silently inherit another task's calendar block")
        let missingView = try JSONDecoder().decode(CalendarViewPreferences.self, from: Data("{}".utf8))
        let unknownView = try JSONDecoder().decode(CalendarViewPreferences.self, from: Data("{\"displayMode\":\"future-mode\"}".utf8))
        try expect(missingView.displayMode == .week && unknownView.displayMode == .week, "Missing/future calendar views must retain a usable default")
        for mode in CalendarDisplayMode.allCases {
            let data = try JSONEncoder().encode(CalendarViewPreferences(displayMode: mode))
            try expect(try JSONDecoder().decode(CalendarViewPreferences.self, from: data).displayMode == mode, "Calendar mode codec roundtrip failed")
        }
        try CalendarStore.verifyDisplayEventBoundaries()
        print("PASS: day boundaries, all-day exclusive ends, hidden calendars and view preferences work without calendar access")
        try CalendarStore.verifyPrivatePersistence(at: root)
        print("PASS: stable private calendar links roundtrip, symlinks/corrupt files are preserved, previews never instantiate EventKit")
        try await CalendarConnectionChecks.run(root: root)
        try await recordingEvents(root: root, now: now)
        print("13 native calendar checks passed")
    }

    private static func recordingEvents(root: URL, now: Date) async throws {
        typealias Event = CalendarReadSnapshot.Event
        let fixture = CalendarReadFixture()
        fixture.status = .fullAccess
        let sources = ["synthetic", "other"].map {
            CalendarReadSnapshot.Source(id: $0, title: $0, account: "Fixture", writable: false,
                                        red: 0, green: 0, blue: 0, alpha: 1)
        }
        var rows: [Event] = []
        var reads: [CalendarReadRequest] = []
        var hold = false
        let client = CalendarReadClient(authorizationStatus: { fixture.status }, requestAccess: fixture.client.requestAccess,
            read: { request in
                if request.forRecording {
                    reads.append(request)
                    if hold { _ = try await fixture.client.read(request) }
                    return CalendarReadSnapshot(sources: sources, events: rows, defaultCalendarID: nil)
                }
                let agenda = CalendarReadFixture.snapshot(for: request, title: "Agenda")
                return CalendarReadSnapshot(sources: sources, events: agenda.events, defaultCalendarID: nil)
            })
        let store = CalendarStore(root: root, preview: true, readClient: client)
        defer { store.stop(); fixture.finish() }

        func row(_ id: String = "current", title: String = "Lesson", offset: TimeInterval = -300,
                 duration: TimeInterval = 1800, allDay: Bool = false, calendarID: String = "synthetic",
                 marker: URL? = nil, recurringID: String? = "lesson", cancelled: Bool = false, declined: Bool = false) -> Event {
            let start = now.addingTimeInterval(offset)
            return Event(id: id, title: title, start: start, end: start.addingTimeInterval(duration), allDay: allDay,
                         calendarID: calendarID, writable: false, marker: marker, recurringID: recurringID,
                         cancelled: cancelled, declined: declined)
        }
        func lookup(_ events: [Event], folderID: String? = "folder", after: TimeInterval = 0) async -> RecordingCalendarEvent? {
            rows = events
            return await store.recordingEvent(at: now.addingTimeInterval(after), folderID: folderID)
        }
        let disconnected = await lookup([row()])
        try expect(disconnected == nil && reads.isEmpty && fixture.accessRequests == 0, "Recording initiated a connection")
        await store.connect()
        try await CalendarConnectionChecks.settle { store.connected && !store.refreshing }
        let date = store.selectedDate, refreshed = store.lastRefreshed
        guard let first = await lookup([row()]) else { throw AppError.message("Current recording event missing") }
        try expect(first.key == "0bc29d226cb87a41cd14a987d8d50ce668e23b13c5950711a01225d22038c4df",
                   "The scoped recording key changed format")
        let same = await lookup([row()], after: 1)
        let moved = await lookup([row("next", title: "Renamed", offset: 604800)], after: 604800)
        let rootFolder = await lookup([row()], folderID: nil)
        let otherSource = await lookup([row(calendarID: "other")])
        let otherSeries = await lookup([row(recurringID: "different")])
        let single = await lookup([row(recurringID: nil)])
        let blank = await lookup([row(recurringID: "  ")])
        try expect(same == first && moved != first && moved?.key == first.key,
                   "The occurrence must be recheckable while the series key survives title/time changes")
        try expect([rootFolder, otherSource, otherSeries].allSatisfy { $0?.key != nil && $0?.key != first.key },
                   "Recording key leaked between folders, calendars or unrelated series")
        try expect(single?.title == "Lesson" && single?.key == nil && blank?.title == "Lesson" && blank?.key == nil,
                   "An occurrence ID or title became a persistent recurrence")
        try expect(date == store.selectedDate && refreshed == store.lastRefreshed && store.events.map(\.title) == ["Agenda"]
                   && reads.allSatisfy { $0.end.timeIntervalSince($0.start) == 600 } && fixture.accessRequests == 0,
                   "Recording changed the displayed agenda, asked for access or made an unbounded read")
        print("PASS: recording lookup uses a stable, scoped recurrence key and leaves the visible calendar untouched")

        let ignored = [row(allDay: true), row(cancelled: true), row(declined: true), row(calendarID: "missing"),
                       row(marker: URL(string: "posle://calendar-task/copied")), row(offset: -60, duration: 60),
                       row(offset: 301), row(duration: 0)]
        let none = await lookup(ignored)
        let boundary = await lookup(ignored + [row(offset: 300)])
        let two = await lookup([row(), row("second", offset: 300)])
        try expect(none == nil && boundary?.start == now.addingTimeInterval(300) && two == nil,
                   "An excluded event was selected, the five-minute boundary was lost, or an overlap was guessed")
        guard let short = await lookup([row(offset: -1, duration: 3)]),
              let conflict = await lookup([row(), row("later", offset: 303)]) else {
            throw AppError.message("A unique recording event should be available before the next conflict")
        }
        try expect(store.isCurrentRecordingEvent(short, at: now, folderID: "folder")
            && !store.isCurrentRecordingEvent(short, at: now.addingTimeInterval(2), folderID: "folder")
            && !store.isCurrentRecordingEvent(conflict, at: now.addingTimeInterval(3), folderID: "folder")
            && !store.isCurrentRecordingEvent(first, at: now, folderID: "other")
            && !store.isCurrentRecordingEvent(first, at: now.addingTimeInterval(301), folderID: "folder"),
            "The synchronous recording check accepted a stale, conflicting or out-of-scope event")
        print("PASS: recording excludes After tasks, declined, cancelled, all-day and ambiguous events, including later overlaps")

        hold = true
        rows = [row()]
        for index in 0..<4 {
            let pending = Task { await store.recordingEvent(at: now, folderID: "folder") }
            try await CalendarConnectionChecks.settle { fixture.reads.count == index + 1 }
            switch index {
            case 0: pending.cancel()
            case 1: fixture.status = .denied
            case 2: store.toggleVisible("synthetic")
            default: store.disconnect()
            }
            fixture.complete(index)
            let result = await pending.value
            try expect(result == nil, "A late recording read survived cancellation, revocation, hiding or disconnect")
            if index == 1 {
                hold = false
                let count = reads.count
                let denied = await lookup([row()])
                try expect(denied == nil && reads.count == count && !store.isCurrentRecordingEvent(first, at: now, folderID: "folder"),
                           "Revoked access allowed a recording lookup or a cached selection")
                fixture.status = .fullAccess
                hold = true
            } else if index == 2 {
                hold = false
                let filtered = await lookup([row(), row("visible", title: "Visible", calendarID: "other")])
                try expect(filtered?.title == "Visible" && reads.last?.visibleCalendarIDs == ["other"],
                           "The client returned a hidden calendar and the recording lookup used it")
                store.toggleVisible("synthetic")
                try expect(!store.isCurrentRecordingEvent(first, at: now, folderID: "folder"),
                           "A visibility change revived an old selection")
                hold = true
            }
        }
        try expect(fixture.accessRequests == 0 && !store.connected && store.links.isEmpty,
                   "Recording lookup requested permission or created a task link")
        print("PASS: late reads fail closed on cancellation, lost permission, hidden calendars and disconnect")
    }
    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw AppError.message(message) }
    }
}
#endif
