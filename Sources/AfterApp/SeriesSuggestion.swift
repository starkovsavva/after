import AfterCore
import AfterLocalization
import Foundation

/// A suggestion stays in the dialog until the user starts recording or imports.
/// The evidence is ephemeral and never becomes part of a speech job.
struct SeriesSuggestion: Equatable {
    enum Source: Equatable {
        case title
        case calendar(RecordingCalendarEvent)
        case eventHistory(RecordingCalendarEvent)
    }
    let series: MeetingSeries
    let source: Source
    var event: RecordingCalendarEvent? {
        switch source {
        case .title: return nil
        case .calendar(let event), .eventHistory(let event): return event
        }
    }

    static func find(title: String, folderID: String?, event: RecordingCalendarEvent?,
                     meetings: [Meeting], workspace: NotesWorkspace) -> Self? {
        guard !workspace.meetingSeries.isEmpty else { return nil }
        func history(_ input: String) -> MeetingSeries? {
            MeetingSeriesHistory.match(title: input, folderID: folderID, meetings: meetings, workspace: workspace)
        }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = title.isEmpty ? nil : history(title)
        if let event, let key = event.key, let linked = workspace.meetingSeries.first(where: { $0.calendarKey == key }) {
            // Different, user-entered titles can mean the person is recording
            // something else while the calendar event is in progress.
            if let typed, typed.id != linked.id { return nil }
            if title.isEmpty || typed != nil || title.caseInsensitiveCompare(event.title) == .orderedSame {
                return Self(series: linked, source: .calendar(event))
            }
            return nil
        }
        if let typed { return Self(series: typed, source: .title) }
        guard title.isEmpty, let event, let found = history(event.title), found.calendarKey == nil else { return nil }
        return Self(series: found, source: .eventHistory(event))
    }
}

/// A manual choice, including "No series", has priority over every late read.
/// Counts are tied to the selected series, never to its place in a picker.
struct SeriesIntakeChoice {
    private(set) var selected: MeetingSeries?
    private(set) var suggestion: SeriesSuggestion?
    private(set) var rememberedEvent: RecordingCalendarEvent?
    private(set) var manual = false
    var speakerCount: Int?

    mutating func select(_ series: MeetingSeries?) {
        manual = true
        suggestion = nil
        if selected != series { speakerCount = nil; rememberedEvent = nil }
        selected = series
    }

    mutating func refresh(_ proposal: SeriesSuggestion?, currentEvent: RecordingCalendarEvent?) {
        rememberedEvent = rememberedEvent == currentEvent ? currentEvent : nil
        guard !manual else { return }
        if selected != proposal?.series { speakerCount = nil; rememberedEvent = nil }
        selected = proposal?.series
        suggestion = proposal
    }

    mutating func remember(_ event: RecordingCalendarEvent?) {
        rememberedEvent = event
    }

    func destination(folderID: String?, generateCards: Bool? = nil) -> RecordingDestination {
        RecordingDestination(folderID: folderID, generateCards: generateCards, series: selected,
                             speakerCount: speakerCount, suggestion: suggestion, rememberedEvent: rememberedEvent)
    }
}

extension RecordingDestination {
    var calendarEvent: RecordingCalendarEvent? { rememberedEvent ?? suggestion?.event }
}

extension AppStore {
    func suggestSeries(title: String, folderID: String?, event: RecordingCalendarEvent?,
                       excluding newMeetingID: String? = nil) -> SeriesSuggestion? {
        let eligible = newMeetingID.map { id in meetings.filter { $0.id != id } } ?? meetings
        return SeriesSuggestion.find(title: title, folderID: folderID, event: event,
                                     meetings: eligible, workspace: notes.workspace)
    }

    /// Check the exact event shown in the UI across calendar refreshes, the
    /// start click and the potentially long macOS capture permission sheet.
    func validIntake(_ destination: RecordingDestination, title: String, excluding id: String? = nil) -> Bool {
        let event = destination.calendarEvent
        if let event {
            guard effectiveSettings(folderID: destination.folderID).features.calendar,
                  calendar.isCurrentRecordingEvent(event, at: Date(), folderID: destination.folderID) else { return false }
        }
        if let remember = destination.rememberedEvent {
            guard let series = destination.series, series.calendarKey == nil, let key = remember.key,
                  !notes.workspace.meetingSeries.contains(where: { $0.calendarKey == key }) else { return false }
        }
        if let suggestion = destination.suggestion {
            guard suggestion.series == destination.series,
                  suggestSeries(title: title, folderID: destination.folderID, event: event, excluding: id) == suggestion else { return false }
        }
        return true
    }

    func confirmIntake(_ destination: RecordingDestination, title: String) async -> Bool {
        if let event = destination.calendarEvent {
            guard effectiveSettings(folderID: destination.folderID).features.calendar,
                  await calendar.recordingEvent(at: Date(), folderID: destination.folderID) == event else { return false }
        }
        return validIntake(destination, title: title)
    }
}
