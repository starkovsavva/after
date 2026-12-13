import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import Foundation

/// A short-lived proposal for the speaker review sheet. Neither the comparison
/// nor the extracted voice features are added to the transcript or a queued job.
struct VoiceProposal {
    let comparison: VoiceComparison
    let speaker: String
}

extension AppStore {
    private var voiceChanged: AppError {
        .message(L("Сравнение устарело. Сравните голоса заново."))
    }

    /// The loaded transcript can lag behind an edit made from another window.
    /// Check what is actually on screen, with Rust checking the raw digest again
    /// at write time. Rust also owns no-follow reads and speaker eligibility.
    private func verifyVoiceTranscript(_ id: String) throws {
        guard canEditSpeakers(for: id), let segments = transcript?.segments else { throw voiceChanged }
        let current = try RustBridge.shared.get().read(root: root,
            url: meetingDirectory(id).appendingPathComponent("transcript.json"), as: Transcript.self)
        guard current.segments == segments else { throw voiceChanged }
    }

    private func publishVoiceReference(_ saved: MeetingSeries) {
        if let index = notes.workspace.meetingSeries.firstIndex(where: { $0.id == saved.id }) {
            notes.workspace.meetingSeries[index] = saved
        }
    }

    func rememberVoice(meetingID: String, speaker: String, name: String, series: MeetingSeries,
                       contextRevision: Int, transcriptRevision: UInt64) throws {
        struct Snapshot: Decodable { let transcriptSHA256: String }
        guard self.transcriptRevision == transcriptRevision,
              speakerPlan(for: meetingID).series == series, series.voiceReference == nil,
              selected?.speakerNames[speaker] == name, canEditSpeakers(for: meetingID) else { throw voiceChanged }
        let core = try RustBridge.shared.get()
        let snapshot = try core.request(root: root, command: "voice-reference-prepare",
                                        arguments: ["meetingID": meetingID], as: Snapshot.self)
        try verifyVoiceTranscript(meetingID)
        let saved = try core.request(root: root, command: "voice-reference-save", arguments: [
            "seriesID": series.id, "seriesRevision": series.revision, "meetingID": meetingID,
            "contextRevision": contextRevision,
            "speaker": speaker, "name": name, "transcriptSHA256": snapshot.transcriptSHA256
        ], as: MeetingSeries.self)
        publishVoiceReference(saved)
    }

    func forgetVoice(_ series: MeetingSeries) throws {
        guard !isTerminating, series.voiceReference != nil else { throw voiceChanged }
        let saved = try RustBridge.shared.get().request(root: root, command: "voice-reference-clear",
            arguments: ["seriesID": series.id, "seriesRevision": series.revision], as: MeetingSeries.self)
        publishVoiceReference(saved)
    }

    private func checkVoiceScope(_ id: String, series: MeetingSeries, revision: UInt64) throws {
        guard let reference = series.voiceReference, canEditSpeakers(for: id), transcriptRevision == revision,
              speakerPlan(for: id).series == series, folderID(for: id) == reference.folderID,
              !isMeetingMediaProtected(reference.meetingID),
              !jobs.contains(objectID: reference.meetingID, kinds: ["transcribe", "diarize"]) else { throw voiceChanged }
    }

    func compareVoice(meetingID id: String, series: MeetingSeries) async throws -> VoiceProposal? {
        let revision = transcriptRevision
        try checkVoiceScope(id, series: series, revision: revision)
        let core = try RustBridge.shared.get()
        let root = self.root
        let expected = try await Task.detached(priority: .userInitiated) {
            try core.request(root: root, command: "voice-comparison-resolve",
                             arguments: ["meetingID": id], as: VoiceComparison.self)
        }.value
        try Task.checkCancellation()
        try checkVoiceScope(id, series: series, revision: revision)
        guard expected.targetID == id, expected.seriesID == series.id, expected.seriesRevision == series.revision,
              expected.referenceID == series.voiceReference?.meetingID else { throw voiceChanged }
        try verifyVoiceTranscript(id)
        let match = try await runVoiceComparison(expected)
        try Task.checkCancellation()
        try checkVoiceScope(id, series: series, revision: revision)
        guard let match else { return nil }
        guard selected?.speakerNames[match, default: ""].isEmpty == true,
              transcript?.segments.contains(where: { $0.speaker == match }) == true else { throw voiceChanged }
        return VoiceProposal(comparison: expected, speaker: match)
    }

    private func runVoiceComparison(_ expected: VoiceComparison) async throws -> String? {
        #if DEBUG
        if isPreview, let previewVoiceCompare { return try await previewVoiceCompare(expected) }
        #endif
        // A read-only, request-scoped child. Closing its sheet cancels only
        // this process, without affecting transcription or settings utilities.
        let result = try await ProcessRunner().run(rustEngine, arguments: [
            "voice-compare", "--root", root.path, "--backend", backend.path,
            "--meeting", meetingDirectory(expected.targetID).path
        ], event: { _ in })
        guard result?.voiceComparison == expected else { throw voiceChanged }
        return result?.voiceMatch
    }

    func acceptVoice(_ proposal: VoiceProposal, series: MeetingSeries, revision: UInt64) throws {
        let id = proposal.comparison.targetID
        try checkVoiceScope(id, series: series, revision: revision)
        guard let index = meetings.firstIndex(where: { $0.id == id }),
              meetings[index].speakerNames[proposal.speaker, default: ""].isEmpty else { throw voiceChanged }
        let snapshot = try JSONSerialization.jsonObject(with: JSONEncoder().encode(proposal.comparison))
        let saved = try RustBridge.shared.get().request(root: root, command: "voice-comparison-accept",
            arguments: ["meetingID": id, "speaker": proposal.speaker, "comparison": snapshot], as: Meeting.self)
        meetings[index] = saved
    }
}
