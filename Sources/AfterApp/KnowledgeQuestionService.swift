import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import Foundation

extension AppStore {
    /// Direct questions use only the captured folder scope and the shared
    /// read-only planner branch. The executor snapshots calendar access when
    /// the request actually starts, so the queue never stores event data.
    func planLibraryQuestion(_ text: String, query: String, folderID: String?, materialsOnly: Bool = false,
                             previousQuestions: [String] = [], additionalQueries: [String] = []) async throws -> VoicePlan {
        let now = Date()
        var input: [String: Any] = [
            "text": text, "query": query, "questionOnly": true,
            "folderID": folderID.map { $0 as Any } ?? NSNull(),
            "now": now.timeIntervalSince1970, "timeZoneOffsetMinutes": TimeZone.current.secondsFromGMT(for: now) / 60
        ]
        if materialsOnly { input["materialsOnly"] = true }
        if !previousQuestions.isEmpty { input["previousQuestions"] = previousQuestions }
        if !additionalQueries.isEmpty { input["query"] = [query] + additionalQueries }
        let data = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        guard let plan = try await worker("voice-plan", input: data)?.voicePlan, plan.status == "answered" else {
            throw AppError.message(L("Не удалось получить ответ по библиотеке."))
        }
        return plan
    }

    nonisolated static func knowledgeSourceIsCurrent(_ source: KnowledgeSource, root: URL,
                                                      folderID: String?, calendar: KnowledgeCalendarSnapshot? = nil,
                                                      materialsOnly: Bool = false) throws -> Bool {
        struct Validation: Decodable { var valid: Bool }
        var arguments: [String: Any] = ["source": try JSONSerialization.jsonObject(with: JSONEncoder().encode(source))]
        if let folderID { arguments["folderID"] = folderID }
        if let calendar { arguments["calendar"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(calendar)) }
        if materialsOnly { arguments["materialsOnly"] = true }
        let data = try RustBridge.shared.get().request(root: root, command: "knowledge-validate-source", arguments: arguments)
        return try JSONDecoder().decode(Validation.self, from: data).valid
    }

    /// EventKit can change while the worker is answering. Re-read only the
    /// cited events and drop claims that can no longer be verified.
    func validateKnowledgeCalendarAnswer(_ answer: KnowledgeAnswer, question: String, folderID: String?) async throws -> KnowledgeAnswer {
        let cited = Set(answer.paragraphs.flatMap(\.sourceIDs))
        let events = answer.sources.filter { $0.kind == "calendar" && cited.contains($0.id) }
        guard !events.isEmpty else { return answer }
        let snapshot = calendar.knowledgeSnapshot(question: question, includingEventIDs: Set(events.compactMap(\.eventID)))
        let root = root
        let invalid = await Task.detached(priority: .userInitiated) {
            Set(events.filter {
                (try? Self.knowledgeSourceIsCurrent($0, root: root, folderID: folderID, calendar: snapshot)) != true
            }.map(\.id))
        }.value
        try Task.checkCancellation()
        guard !invalid.isEmpty else { return answer }
        var checked = answer
        checked.paragraphs.removeAll { $0.sourceIDs.contains(where: invalid.contains) }
        let remaining = Set(checked.paragraphs.flatMap(\.sourceIDs))
        checked.sources.removeAll { !remaining.contains($0.id) }
        let warning = L("События календаря изменились во время ответа. Устаревшие утверждения убраны; задайте вопрос ещё раз.")
        if !checked.warnings.contains(warning) { checked.warnings.append(warning) }
        if checked.paragraphs.isEmpty {
            checked.title = L("Источники изменились")
            checked.paragraphs = [KnowledgeParagraph(text: L("Не удалось подтвердить ответ по актуальным событиям календаря."))]
        }
        return checked
    }
}
