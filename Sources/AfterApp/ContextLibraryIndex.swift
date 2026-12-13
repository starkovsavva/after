import AfterCore
import AfterLocalization
import Foundation

/// A directory derived from the current folder's visible meetings. Series are
/// library-wide templates, but their history only includes the supplied meetings.
struct ContextLibraryIndex {
    struct Entry: Identifiable {
        let id: String
        let title: String
        let series: MeetingSeries?
        let meetings: [Meeting]
        var subtitle: String {
            guard let series else { return "" }
            return [series.person, series.project].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        var pickerTitle: String {
            subtitle.isEmpty ? title : title + " · " + subtitle
        }
    }

    let entries: [Entry]
    let mode: String
    var labels: [String] { entries.map(\.title) }

    static func label(_ context: MeetingContext, mode: String) -> String {
        (mode == "project" ? context.project : context.person).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func key(_ value: String, mode: String) -> String {
        mode == "series" ? value : value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: UILocale())
    }

    init(meetings: [Meeting], contexts: [MeetingContext], mode: String, series: [MeetingSeries] = []) {
        self.mode = mode
        let byMeeting = Dictionary(contexts.map { ($0.meetingID, $0) }, uniquingKeysWith: { _, newer in newer })
        var titles: [String: String] = [:]
        var groups: [String: [Meeting]] = [:]
        for meeting in meetings {
            guard let context = byMeeting[meeting.id] else { continue }
            let title = mode == "series" ? context.seriesID ?? "" : Self.label(context, mode: mode)
            let id = Self.key(title, mode: mode)
            guard !id.isEmpty else { continue }
            if titles[id] == nil { titles[id] = title }
            groups[id, default: []].append(meeting)
        }
        func history(_ id: String) -> [Meeting] {
            (groups[id] ?? []).sorted {
                $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
            }
        }
        let rows: [Entry]
        if mode == "series" {
            rows = series.map { Entry(id: $0.id, title: $0.name, series: $0, meetings: history($0.id)) }
        } else {
            rows = titles.map { Entry(id: $0.key, title: $0.value, series: nil, meetings: history($0.key)) }
        }
        entries = rows.sorted {
            if mode == "series", $0.meetings.isEmpty != $1.meetings.isEmpty { return !$0.meetings.isEmpty }
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    func meetings(for label: String) -> [Meeting] {
        let id = Self.key(label, mode: mode)
        return entries.first { $0.id == id }?.meetings ?? []
    }

    func matching(_ query: String) -> [Entry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return entries }
        return entries.filter { $0.pickerTitle.localizedStandardContains(term) }
    }
}

/// Session navigation only. No library metadata is written when browsing.
struct ContextBrowserSelection: Equatable {
    var folderID: String?
    var mode = "project"
    var choices: [String: String] = [:]

    mutating func select(_ value: String, in destination: String) {
        mode = destination
        choices[destination] = ContextLibraryIndex.key(value, mode: destination)
    }
}
