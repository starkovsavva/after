import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import Foundation

/// Explicit lexical navigation commands never reach the model or the write planner.
enum JarvisNavigation {
    case section(Section)
    case graph(instruction: String?)
    case projectBrief(String?)
    case lookup(Lookup)
    case semantic(String)
    case missingQuery

    enum Section: String {
        case meetings, inbox, knowledge, tasks, calendar, cards, contexts, trash

        var feature: AppFeature? {
            switch self {
            case .knowledge: .knowledgeBase
            case .tasks, .contexts: .tasks
            case .cards: .cards
            case .calendar: .calendar
            default: nil
            }
        }

        fileprivate static let names: [String: Self] = [
            "встречи": .meetings, "список встреч": .meetings, "meetings": .meetings,
            "заметки": .inbox, "входящие заметки": .inbox, "notes": .inbox, "inbox": .inbox,
            "база знаний": .knowledge, "базу знаний": .knowledge, "knowledge base": .knowledge,
            "задачи": .tasks, "список задач": .tasks, "tasks": .tasks,
            "карточки": .cards, "cards": .cards, "flashcards": .cards,
            "календарь": .calendar, "calendar": .calendar,
            "проекты и люди": .contexts, "проекты": .contexts, "projects and people": .contexts, "projects": .contexts,
            "корзина": .trash, "корзину": .trash, "trash": .trash
        ]
    }

    struct Lookup: Sendable {
        enum Kind: String, Sendable {
            case all, meetings, transcript, cards
            // A typed lexical note/task search still excludes other hit kinds.
            case note, task

            var searchScope: String {
                switch self {
                case .meetings: "meeting-titles"
                case .note: "captured-notes"
                case .task: "manual-tasks"
                default: rawValue
                }
            }

            func includes(_ hit: SearchHit) -> Bool {
                switch self {
                case .note: hit.noteID != nil && hit.noteKind == "note"
                case .task: hit.noteID != nil && hit.noteKind == "task"
                default: true
                }
            }
        }
        let query: String
        let kind: Kind
    }

    struct Matches {
        let response: SearchResponse
        let lookup: Lookup
        let root: URL
        let folderID: String?

        var hits: [SearchHit] { response.hits.filter(lookup.kind.includes) }

        /// A partial list or an incomplete index cannot establish uniqueness.
        var directMatch: SearchHit? {
            guard !response.truncated, response.warnings.isEmpty else { return nil }
            let candidates = hits
            let key = JarvisNavigation.normalized(lookup.query)
            let exact = candidates.filter { hit in
                let title: String?
                switch hit.kind {
                case "manual": title = hit.materialTitle
                case "title": title = hit.meetingTitle
                case "card": title = hit.text.split(separator: "\n").first.map(String.init)
                default: title = nil
                }
                return title.map(JarvisNavigation.normalized) == key
            }
            if exact.count == 1 { return exact.first }
            return candidates.count == 1 ? candidates.first : nil
        }
    }

    private static let terminators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
    private static let verbs = ["перейди в", "go to", "switch to", "search for",
                                "найди", "найти", "поищи", "открой", "открыть", "покажи",
                                "find", "search", "open", "show"]
    private static let subjects: [(String, Lookup.Kind)] = [
        ("встречу", .meetings), ("встречи", .meetings), ("meeting", .meetings), ("meetings", .meetings),
        ("реплику", .transcript), ("фразу", .transcript), ("quote", .transcript), ("utterance", .transcript),
        ("карточку", .cards), ("карточки", .cards), ("flashcard", .cards), ("flashcards", .cards),
        ("card", .cards), ("cards", .cards),
        ("заметку", .note), ("заметки", .note), ("note", .note), ("notes", .note),
        ("задачу", .task), ("задачи", .task), ("task", .task), ("tasks", .task)
    ]

    /// Keeps the typed spelling for FTS while allowing a wake name and shell
    /// punctuation around the command.
    static func commandText(_ command: String) -> String {
        var value = command.trimmingCharacters(in: terminators)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let first = value.split(separator: " ").first,
           ["jarvis", "джарвис"].contains(normalized(String(first))) {
            value = String(value.dropFirst(first.count)).trimmingCharacters(in: terminators)
        }
        return value
    }

    static func parse(_ command: String) -> Self? {
        if let brief = projectBriefCommand(command) { return brief }
        let text = commandText(command)
        let lowered = normalized(text)
        if let graph = graphCommand(text, normalized: lowered) { return graph }
        if verbs.contains(lowered) { return .missingQuery }
        guard let verb = verbs.first(where: { lowered.hasPrefix($0 + " ") }) else { return nil }
        var argument = String(text.dropFirst(verb.count + 1)).trimmingCharacters(in: terminators)
        // The existing assistant resolves compound instructions and time
        // constraints using its typed commands and current date.
        if ["и открой ", "и открыть ", "and open "].contains(where: normalized(argument).hasPrefix) { return nil }
        for prefix in ["раздел ", "вкладку ", "страницу ", "the ", "section ", "tab "] {
            if normalized(argument).hasPrefix(prefix) {
                argument = String(argument.dropFirst(prefix.count)).trimmingCharacters(in: terminators)
            }
        }
        let semanticPrefixes = ["по смыслу", "by meaning", "semantically"]
        if let prefix = semanticPrefixes.first(where: { normalized(argument) == $0 || normalized(argument).hasPrefix($0 + " ") }) {
            let query = String(argument.dropFirst(prefix.count)).trimmingCharacters(in: terminators)
            return query.isEmpty ? .missingQuery : .semantic(query)
        }
        if let section = Section.names[normalized(argument)] { return .section(section) }
        if verbs.prefix(3).contains(verb) { return .missingQuery }
        for prefix in ["a ", "an "] where normalized(argument).hasPrefix(prefix) {
            argument = String(argument.dropFirst(prefix.count))
            break
        }
        let subjectWord = argument.split(separator: " ", maxSplits: 1).first
        let subject = subjectWord.flatMap { word in subjects.first { $0.0 == normalized(String(word)) } }
        if let subject, let subjectWord {
            argument = String(argument.dropFirst(subjectWord.count)).trimmingCharacters(in: terminators)
            let description = normalized(argument)
            if ["где ", "которую ", "которая ", "в которой ", "where ", "that ", "which "].contains(where: description.hasPrefix) {
                return nil
            }
            if subject.1 == .meetings, hasMeetingTimeConstraint(argument) { return nil }
            for qualifier in ["под названием ", "с названием ", "про ", "о ", "about ", "named "] {
                if normalized(argument).hasPrefix(qualifier) {
                    argument = String(argument.dropFirst(qualifier.count)).trimmingCharacters(in: terminators)
                    break
                }
            }
        }
        guard !argument.isEmpty, !subjects.contains(where: { $0.0 == normalized(argument) }) else { return .missingQuery }
        return .lookup(Lookup(query: argument, kind: subject?.1 ?? .all))
    }

    private static func projectBriefCommand(_ command: String) -> Self? {
        let whitespace = CharacterSet.whitespacesAndNewlines
        var text = command.trimmingCharacters(in: whitespace)
        if let wake = text.split(whereSeparator: \.isWhitespace).first,
           ["jarvis", "джарвис"].contains(normalized(String(wake))) {
            text = String(text.dropFirst(wake.count)).trimmingCharacters(in: whitespace)
        }
        let starters = ["подготовь меня к ", "подготовь бриф к ", "подготовь к ", "бриф к ",
                        "prepare me for ", "prepare for ", "brief for "]
        guard let start = starters.first(where: { text.lowercased().hasPrefix($0) }) else { return nil }
        let rest = String(text.dropFirst(start.count))
        let occasions = ["следующему созвону", "следующему синку", "следующей встрече", "созвону", "синку", "встрече",
                         "the next meeting", "the next sync", "next meeting", "next sync", "my meeting", "my sync", "a meeting", "a sync", "meeting", "sync"]
        for occasion in occasions where rest.lowercased().hasPrefix(occasion) {
            let tail = rest.dropFirst(occasion.count)
            if tail.trimmingCharacters(in: terminators).isEmpty { return .projectBrief(nil) }
            guard tail.first?.isWhitespace == true else { continue }
            let argument = tail.trimmingCharacters(in: whitespace)
            let separators = ["по проекту ", "для проекта ", "по ", "for project ", "on project ", "for ", "on "]
            if separators.contains(where: { normalized(argument) == $0.dropLast() }) { return .projectBrief(nil) }
            guard let separator = separators.first(where: { argument.lowercased().hasPrefix($0) }) else { return nil }
            var project = argument.dropFirst(separator.count).trimmingCharacters(in: whitespace)
            for (opening, closing) in [("«", "»"), ("“", "”"), ("\"", "\"")] where project.hasPrefix(opening) {
                let quoted = project.trimmingCharacters(in: whitespace.union(CharacterSet(charactersIn: ".?!")))
                if quoted.count >= 2, quoted.hasSuffix(closing) {
                    project = quoted.dropFirst().dropLast().trimmingCharacters(in: whitespace)
                }
                break
            }
            return .projectBrief(project.isEmpty ? nil : project)
        }
        return nil
    }

    private static func graphCommand(_ text: String, normalized: String) -> Self? {
        if ["открой граф", "открой граф базы знаний", "open graph", "open knowledge graph"].contains(normalized) {
            return .graph(instruction: nil)
        }
        let direct = ["свяжи ", "убери связь ", "удали связь ", "разъедини ", "connect ", "remove link ", "remove connection "]
        if direct.contains(where: normalized.hasPrefix) { return .graph(instruction: text) }
        let commands = ["построй связи в графе", "перестрой связи в графе", "построй связи", "перестрой связи",
                        "найди связи", "исправь связи", "перестрой граф", "build graph links", "rebuild graph links",
                        "find graph connections", "rebuild knowledge graph"]
        for prefix in commands where normalized.hasPrefix(prefix) {
            let rest = text.dropFirst(prefix.count)
            guard rest.isEmpty || rest.first?.isWhitespace == true || rest.first?.isPunctuation == true else { continue }
            return .graph(instruction: rest.trimmingCharacters(in: terminators))
        }
        return nil
    }

    /// With Assistant disabled, an unadorned keyword/title is still useful.
    /// Questions and mutation phrases go through the normal permission gate.
    static func keyword(_ command: String) -> Lookup? {
        let text = commandText(command)
        let key = normalized(text)
        let actionWords = questionWords + [
                           "спроси", "ответь", "ask", "answer",
                           "создай", "добавь", "удали", "отметь", "измени", "обнови", "сделай", "запиши",
                           "create", "add",
                           "remove", "delete", "edit", "mark", "update", "make", "record"]
        guard !command.contains("?"), !text.isEmpty,
              text.split(separator: " ").count <= 12,
              !(actionWords + verbs).contains(where: { key == $0 || key.hasPrefix($0 + " ") }) else { return nil }
        return Lookup(query: text, kind: .all)
    }

    /// A single term or an explicitly quoted phrase in Knowledge is a local
    /// lookup even when answers are enabled. Leave conversational requests and
    /// the task/note selection follow-ups on their established routes.
    static func isKnowledgeKeyword(_ lookup: Lookup, command: String) -> Bool {
        guard AssistantReadPlan.parseFollowUp(lookup.query) == nil else { return false }
        if !lookup.query.contains(where: \.isWhitespace) { return true }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return [("\"", "\""), ("«", "»"), ("“", "”")].contains {
            trimmed.hasPrefix($0.0) && trimmed.hasSuffix($0.1)
        }
    }

    static func titleMatches(_ query: String, _ title: String) -> Bool {
        normalized(query) == normalized(title)
    }

    private static let questionWords = ["что", "кто", "когда", "как", "где", "зачем", "почему", "сколько",
                                        "what", "who", "when", "how", "where", "why", "which"]

    private static func hasMeetingTimeConstraint(_ argument: String) -> Bool {
        let value = normalized(argument)
        guard !["под названием ", "с названием ", "named "].contains(where: value.hasPrefix) else { return false }
        let qualifiers = ["вчера", "сегодня", "позавчера", "на прошлой неделе", "на этой неделе",
                          "yesterday", "today", "last week", "this week"]
        return qualifiers.contains { value == $0 || value.hasSuffix(" " + $0) || value.hasPrefix($0 + " ") }
    }

    static func asksAboutKnowledge(_ text: String, inKnowledgeBase: Bool) -> Bool {
        let command = normalized(commandText(text))
        let explicit = ["по базе знаний", "в базе знаний", "knowledge base"].contains(where: command.contains)
        guard inKnowledgeBase || explicit else { return false }
        return text.contains("?") || (questionWords + ["спроси", "ответь", "ask", "answer"]).contains {
            command == $0 || command.hasPrefix($0 + " ")
        }
    }

    static func questionSearchPhrase(_ question: String) -> String {
        let words = question.split { !$0.isLetter && !$0.isNumber }.prefix(20).joined(separator: " ")
        var phrase = ""
        for scalar in words.unicodeScalars.prefix(160) {
            guard phrase.utf8.count + scalar.utf8.count <= 512 else { break }
            phrase.unicodeScalars.append(scalar)
        }
        return phrase
    }

    static func search(_ lookup: Lookup, root: URL, folderID: String?) async throws -> SearchResponse {
        try await Task.detached(priority: .userInitiated) {
            let input: [String: Any] = ["query": lookup.query, "scope": lookup.kind.searchScope,
                                        "limit": 40, "folderID": folderID as Any? ?? NSNull()]
            let data = try RustBridge.shared.get().request(root: root, command: "search", arguments: input)
            return try JSONDecoder().decode(SearchResponse.self, from: data)
        }.value
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: terminators).lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct JarvisSemanticMatches {
    let sources: [KnowledgeSource]
    let warnings: [String]
    let status: KnowledgeSearchController.SemanticStatus
    let root: URL
    let folderID: String?
}
