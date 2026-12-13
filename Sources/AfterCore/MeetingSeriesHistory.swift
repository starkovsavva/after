import Foundation

/// A suggestion for a new meeting, based only on the caller's live library.
/// Imports supply the file stem, just as the storage layer does for the title.
public enum MeetingSeriesHistory {
    public static func match(title: String, folderID: String?, meetings: [Meeting],
                             workspace: NotesWorkspace) -> MeetingSeries? {
        guard !workspace.meetingSeries.isEmpty else { return nil }
        let key = normalized(title)
        guard !isGeneric(key) else { return nil }
        if let folderID, !workspace.folders.contains(where: { $0.id == folderID }) { return nil }

        let contexts = Dictionary(grouping: workspace.contexts, by: \.meetingID)
        var seriesID: String?
        var linked: [String: Double] = [:]
        var lastUnlinked = -Double.infinity
        for meeting in meetings {
            guard meeting.libraryKind != "cards", !meeting.id.isEmpty, meeting.createdAt.isFinite,
                  ["imported", "transcribed", "ready"].contains(meeting.status) else { continue }
            let rows = contexts[meeting.id] ?? []
            guard rows.first?.folderID == folderID, normalized(meeting.title) == key else { continue }
            guard rows.count <= 1 else { return nil }
            guard let id = rows.first?.seriesID else {
                // Older data cannot distinguish a deliberate opt-out from a missing link.
                // Require two fresh assignments after either, including in the base library.
                lastUnlinked = max(lastUnlinked, meeting.createdAt)
                continue
            }
            if let seriesID, seriesID != id { return nil }
            seriesID = id
            linked[meeting.id] = meeting.createdAt
        }

        guard let seriesID, !seriesID.isEmpty, linked.values.filter({ $0 > lastUnlinked }).count >= 2 else { return nil }
        let matches = workspace.meetingSeries.filter { $0.id == seriesID }
        // A meeting-level guest count must never become the default for the next meeting.
        return matches.count == 1 ? matches.first : nil
    }

    // Only trim separated, edge-positioned timestamps. In particular, keep "B2", "2026",
    // "10-12", version numbers and all punctuation in the actual title intact.
    private static let edgeStamp: NSRegularExpression? = {
        let day = #"[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])"#
        let hour = #"(?:[01][0-9]|2[0-3])"#
        let minute = #"[0-5][0-9]"#
        let clock = hour + "(?::\(minute)(?::\(minute))?|-\(minute)-\(minute)|[.]\(minute)[.]\(minute))"
        // Short 10-12 and 10.12 are ambiguous by themselves. Accept them only beside an ISO date.
        let dated = day + "(?:[ _t](?:\(clock)|\(hour)[.-]\(minute)))?"
        let stamp = "(?:\(dated)|\(clock))"
        let separator = "(?: [-–—] |[ _])"
        return try? NSRegularExpression(pattern: "^\(stamp)\(separator)|\(separator)\(stamp)$")
    }()

    private static func normalized(_ title: String) -> String {
        let key = title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let edgeStamp, key.contains(where: \.isNumber) else { return key }
        return edgeStamp.stringByReplacingMatches(in: key, range: NSRange(key.startIndex..., in: key), withTemplate: "")
    }

    private static func isGeneric(_ key: String) -> Bool {
        // Inspect words only for rejecting placeholders. The match itself uses the full key.
        let words = key.split { !$0.isLetter }
        return words.allSatisfy { genericWords.contains(String($0)) }
    }

    private static let genericWords: Set<String> = [
        "встреча", "встречи", "событие", "новая", "новое", "новый", "без", "названия", "темы",
        "запись", "записи", "экрана", "созвон", "звонок", "конференция", "видеозапись", "аудиозапись",
        "аудио", "видео", "файл", "синк", "планёрка", "планерка", "стендап", "зум",
        "untitled", "new", "meeting", "event", "call", "recording", "audio", "video", "screen", "only",
        "file", "conference", "zoom", "teams", "microsoft", "google", "meet", "webex", "sync", "standup", "daily",
        // After's default title contains an abbreviated, localized date and time.
        "г", "в", "янв", "февр", "фев", "мар", "апр", "май", "мая", "июн", "июл", "авг", "сент", "сен", "окт", "нояб", "ноя", "дек",
        "am", "pm", "at", "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]
}
