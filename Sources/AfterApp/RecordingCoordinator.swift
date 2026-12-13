import AfterPlatform
import AfterPlatformMacOS
import AfterLocalization
import AppKit
import Foundation
import AfterCore

/// Destination and per-meeting choices are captured before audio checks or permission sheets.
/// A nil folder explicitly means the base library, even if sidebar selection changes.
struct RecordingDestination: Equatable {
    var folderID: String?
    var generateCards: Bool? = nil
    var series: MeetingSeries? = nil
    var speakerCount: Int? = nil
    var suggestion: SeriesSuggestion? = nil
    var rememberedEvent: RecordingCalendarEvent? = nil
}

extension AppStore {
    func validateSeriesChoice(_ destination: RecordingDestination) -> Bool {
        if let series = destination.series, !notes.workspace.meetingSeries.contains(series) {
            error = L("Серия изменилась или удалена. Выберите серию заново.")
            return false
        }
        return true
    }

    // At this point the import or hardware start is committed. A rejected
    // series revision must not enter the capture cancellation/cleanup path.
    func applyInitialSeries(_ destination: RecordingDestination, to id: String, title: String) -> Bool {
        guard var series = destination.series else { return true }
        guard validIntake(destination, title: title, excluding: id) else {
            error = L("Подсказка изменилась. Выберите серию перед распознаванием.")
            return false
        }
        do {
            if let key = destination.rememberedEvent?.key {
                series.calendarKey = key
                try saveSpeakerPlan(context: notes.context(for: id), series: series,
                                    speakerCount: destination.speakerCount, writeSeries: true)
            } else {
                try assignSeries(series, to: id, speakerCount: destination.speakerCount)
            }
            return true
        } catch {
            self.error = LF("Не удалось назначить серию. Проверьте её перед распознаванием. {0}",
                            arguments: [error.localizedDescription])
            return false
        }
    }

    func startRecording(systemAudio: Bool, video: Bool = false, title: String) async {
        await startRecording(systemAudio: systemAudio, video: video, title: title,
                             destination: RecordingDestination(folderID: folderSelection))
    }
    func startRecording(systemAudio: Bool, video: Bool = false, title: String, destination: RecordingDestination) async {
        guard !isTerminating, !startingRecording, !isRecording else { return }
        guard ![.authorizing, .capturing].contains(voice.phase) else {
            error = L("Завершите диктовку поручения перед записью встречи.")
            return
        }
        if let folderID = destination.folderID, notes.folder(folderID) == nil {
            error = L("Папка удалена. Выберите другую папку перед записью.")
            return
        }
        guard validateSeriesChoice(destination) else { return }
        cancelKnowledgeRebuildGeneration()
        cancelKnowledgeGraphGeneration()
        startingRecording = true
        setSemanticRecordingActivity(true)
        defer {
            startingRecording = false; startingRecordingID = nil; recordingStartTask = nil; pendingRecordingFailure = nil
            if !isRecording { setSemanticRecordingActivity(false) }
        }
        if destination.calendarEvent != nil || destination.suggestion != nil {
            guard await confirmIntake(destination, title: title) else {
                if !Task.isCancelled { error = L("Подсказка изменилась. Проверьте серию и повторите запуск.") }
                return
            }
            guard !isTerminating, !Task.isCancelled, validateSeriesChoice(destination) else { return }
        }
        // Snapshot before any permission prompt. Finalization must use this meeting's
        // quality even if the default settings change before an interrupted job resumes.
        let audioQuality = settings.recordAudioQuality
        let videoQuality = settings.recordVideoQuality
        pause(); error = nil; audioLevels.clear()
        processAfterRecording = true
        var meeting = Meeting(title: title.isEmpty ? LF("Встреча {0}", arguments: [String(describing: Date().formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(UILocale())))]) : title,
                              source: systemAudio || video ? "recording.mov" : "recording.m4a", status: "recording", focus: "")
        meeting.recordingTracks = systemAudio; meeting.speakerNames["self"] = L("Вы")
        meeting.hasVideo = video
        meeting.recordingAudioQuality = audioQuality.rawValue
        meeting.recordingVideoQuality = video ? videoQuality.rawValue : nil
        meeting.recordingDisplayUUID = nil
        meeting.generateCards = destination.generateCards
        let destinationFolderID = destination.folderID
        let directory = meetingDirectory(meeting.id)
        // Capture is independent of model preparation and generation.
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            startingRecordingID = meeting.id
            pendingRecordingFailure = nil
            // Own cancellation before the backend's first executor hop. The
            // backend may not have reserved its permission/picker state yet.
            let sourceURL = directory.appendingPathComponent(meeting.source)
            let start = Task { [recorder] in
                try await recorder.start(url: sourceURL, systemAudio: systemAudio, video: video,
                                         videoQuality: videoQuality, audioQuality: audioQuality,
                                         displayID: nil, expectedDisplayUUID: nil)
            }
            recordingStartTask = start
            try await withTaskCancellationHandler { try await start.value }
                onCancel: { start.cancel() }
            // A backend can finish just before Cancel reaches this actor. Its
            // completed value is still a success, but this start was canceled.
            guard !start.isCancelled else { throw CancellationError() }
            try Task.checkCancellation()
            guard !isTerminating else { throw CancellationError() }
            if let failure = pendingRecordingFailure {
                if failure.userInitiated { throw CancellationError() }
                throw AppError.message(failure.message)
            }
            try write(meeting, directory.appendingPathComponent("meta.json"))
            let folderAssigned = destinationFolderID.map { notes.assignMeetingFolder(meeting.id, folderID: $0) } ?? true
            isRecording = true; recordingID = meeting.id; recordingDate = Date()
            GuidanceController.shared.recordUsage("recording", root: root)
            recordingSleepLease.setActive(true, reason: L("After записывает встречу"))
            jobs.setRecording(true)
            // Start already opens this meeting; its sidebar must describe the same destination.
            folderSelection = notes.context(for: meeting.id).folderID; libraryFilter = ""
            reloadLibrary(); librarySection = "meetings"; selection = meeting.id; tab = "notes"; loadSelection()
            if !folderAssigned {
                recordingDestinationFailures.insert(meeting.id)
                error = L("Запись началась без папки. Выберите папку после сохранения встречи.")
            } else if !applyInitialSeries(destination, to: meeting.id, title: title) {
                recordingDestinationFailures.insert(meeting.id)
            } else {
                applyDefaultNoteTemplate(to: meeting.id)
            }
            showingRecord = false
        } catch is CancellationError {
            try? await recorder.stop()
            // This directory belongs to this uncommitted start, never an existing meeting.
            try? FileManager.default.removeItem(at: directory)
            self.error = nil
        } catch {
            try? await recorder.stop()
            // A denied permission or unavailable device can fail before any
            // source exists. Keep actual tracks, but do not leave empty starts.
            if let contents = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil), contents.isEmpty {
                try? FileManager.default.removeItem(at: directory)
            }
            self.error = error.localizedDescription
        }
    }
    func cancelRecordingStart() async {
        guard startingRecording else { return }
        recordingStartTask?.cancel()
        await recorder.cancelPendingStart()
    }
    func stopRecording(finalize: Bool = true) async {
        guard let id = recordingID, isRecording, !stoppingRecording else { return }
        let duration = Date().timeIntervalSince(recordingDate ?? Date())
        let destinationFailed = recordingDestinationFailures.remove(id) != nil
        let transcribeAfterSave = processAfterRecording && !destinationFailed
        stoppingRecording = true
        finalizingMeetingIDs.insert(id)
        defer {
            if finalizingMeetingIDs.remove(id) != nil, selection == id { prepareSelectedPlayback() }
        }
        var captureError: Error?
        do { try await recorder.stop() } catch { captureError = error }
        // Release this capture exactly once, before any queued work awaits.
        // An older finalization must never clear the next meeting's recorder.
        isRecording = false; recordingID = nil; recordingDate = nil; stoppingRecording = false
        setSemanticRecordingActivity(false)
        jobs.setRecording(false)
        recordingSleepLease.setActive(false, reason: "")
        updateMeeting(id) { $0.status = "imported"; $0.duration = duration }
        if let captureError {
            error = LF("Запись остановлена. Проверьте сохранённые дорожки: {0}", arguments: [String(describing: captureError.localizedDescription)])
            return
        }
        guard finalize, !isTerminating else {
            notice = L("Исходная запись сохранена. Обработку можно запустить после открытия приложения.")
            return
        }
        do {
            try await worker("finalize", id: id)
            if let fresh: Meeting = read(meetingDirectory(id).appendingPathComponent("meta.json")),
               let index = meetings.firstIndex(where: { $0.id == id }) { meetings[index] = fresh }
            finalizingMeetingIDs.remove(id)
            if selection == id { prepareSelectedPlayback() }
            if destinationFailed {
                notice = L("Запись сохранена. Проверьте папку и серию встречи перед распознаванием.")
            } else if transcribeAfterSave && runtimeReady { await processMeeting(id) }
            else { notice = runtimeReady ? L("Встреча записана и сохранена в MP3.") : L("Встреча сохранена в MP3. Для транскрипции подготовьте распознавание в настройках.") }
        } catch is CancellationError {
            notice = Self.stoppedProcessingMessage
        } catch {
            self.error = LF("Исходная запись сохранена. Преобразование в MP3: {0}", arguments: [String(describing: error.localizedDescription)])
        }
    }
    private func setSemanticRecordingActivity(_ active: Bool) {
        // A lock held by this app process is released even on a crash. Capture
        // never waits for model inference; the transport sees the lock and stops.
        // Unavailable semantic infrastructure must not prevent audio recording.
        _ = try? RustBridge.shared.get().request(root: root, command: "semantic-runtime-activity", arguments: ["recording": active])
    }
    func prepareForTermination() async {
        guard !isTerminating else { return }
        isTerminating = true
        SemanticIndexController.shared.stop()
        trackerSync.stop()
        processAfterRecording = false
        cancellationRequested = true
        runner.cancel(); cancelKnowledgeRebuildGeneration()
        voice.cancelWork()
        let queueShutdown = Task { await jobs.shutdown() }
        recordingStartTask?.cancel()
        await recorder.cancelPendingStart()
        // A permission prompt may still be resolving. Once capture has started,
        // flush only its original tracks; encoding and inference can resume later.
        while startingRecording || stoppingRecording { try? await Task.sleep(for: .milliseconds(25)) }
        if isRecording { await stopRecording(finalize: false) }
        await queueShutdown.value
        while busy || voice.isWorking { try? await Task.sleep(for: .milliseconds(25)) }
    }

}
