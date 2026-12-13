import AfterCore
import AfterLocalization
import AfterPlatformMacOS
import Foundation

extension AppStore {
    var meetingSeries: [MeetingSeries] {
        notes.workspace.meetingSeries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func speakerPlan(for meetingID: String) -> MeetingSpeakerPlan {
        let context = notes.context(for: meetingID)
        return MeetingSpeakerPlan(context: context, series: notes.workspace.meetingSeries.first { $0.id == context.seriesID })
    }

    func effectiveSpeakerCount(for meetingID: String) -> Int {
        speakerPlan(for: meetingID).count(default: settings.speakerCount)
    }

    func currentSpeakerPlan(for meetingID: String) throws -> MeetingSpeakerPlan {
        try RustBridge.shared.get().request(root: root, command: "speaker-plan-resolve",
            arguments: ["meetingID": meetingID], as: MeetingSpeakerPlan.self)
    }

    /// A new request resolves the committed meeting, even if a different window
    /// edited the series. A queue retry keeps the original job's frozen arguments.
    func transcriptionArguments(for meetingID: String) throws -> [String] {
        let count = try currentSpeakerPlan(for: meetingID).count(default: settings.speakerCount)
        return ["--speakers", String(count)] + (settings.diarization ? [] : ["--no-diarization"])
    }

    func assignSeries(_ series: MeetingSeries, to meetingID: String, speakerCount: Int? = nil) throws {
        try saveSpeakerPlan(context: notes.context(for: meetingID), series: series, speakerCount: speakerCount)
    }

    @discardableResult
    func saveSpeakerPlan(context: MeetingContext, series: MeetingSeries?, speakerCount: Int?,
                         writeSeries: Bool = false) throws -> MeetingSpeakerPlan {
        guard !isTerminating else { throw CancellationError() }
        var arguments: [String: Any] = ["meetingID": context.meetingID, "revision": context.revision]
        if let speakerCount { arguments["speakerCount"] = speakerCount }
        if let series {
            arguments["seriesID"] = series.id
            arguments["seriesRevision"] = series.revision
            if writeSeries {
                arguments["saveSeries"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(series))
            }
        }
        let saved = try RustBridge.shared.get().request(root: root, command: "speaker-plan-save",
            arguments: arguments, as: MeetingSpeakerPlan.self)
        var snapshot = notes.workspace
        snapshot.contexts.removeAll { $0.meetingID == context.meetingID }
        snapshot.contexts.append(saved.context)
        if let updated = saved.series {
            snapshot.meetingSeries.removeAll { $0.id == updated.id }
            snapshot.meetingSeries.append(updated)
        }
        notes.workspace = snapshot
        return saved
    }

    func saveMeetingSeries(_ series: MeetingSeries, clearCalendarKey: Bool = false) throws {
        guard !isTerminating else { throw CancellationError() }
        let input = try JSONSerialization.jsonObject(with: JSONEncoder().encode(series))
        var arguments: [String: Any] = ["series": input]
        if clearCalendarKey { arguments["clearCalendarKey"] = true }
        let saved = try RustBridge.shared.get().request(root: root, command: "series-save",
            arguments: arguments, as: MeetingSeries.self)
        notes.workspace.meetingSeries = notes.workspace.meetingSeries.filter { $0.id != saved.id } + [saved]
    }

    func deleteMeetingSeries(_ series: MeetingSeries) throws {
        guard !isTerminating else { throw CancellationError() }
        _ = try RustBridge.shared.get().request(root: root, command: "series-delete",
            arguments: ["id": series.id, "revision": series.revision])
        // Unlinking advances the revision of every affected context.
        if !notes.reload() { notes.workspace.meetingSeries.removeAll { $0.id == series.id } }
    }
}
