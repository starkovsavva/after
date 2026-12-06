import AfterCore
import AfterPlatformMacOS
import Foundation

struct JarvisProjectBrief: Decodable, Equatable, Sendable {
    let project: String
    let folderID: String?
    let lastMeeting: KnowledgeSource?
    let decisions: [KnowledgeSource]
    let openTasks: [KnowledgeSource]
    let notes: [KnowledgeSource]
    let partial: Bool

    func contains(_ source: KnowledgeSource) -> Bool {
        lastMeeting == source || decisions.contains(source) || openTasks.contains(source) || notes.contains(source)
    }

    static func load(root: URL, folderID: String?, project: String) async throws -> Self {
        try await Task.detached(priority: .userInitiated) {
            try RustBridge.shared.get().request(root: root, command: "knowledge-project-brief",
                                              arguments: arguments(folderID: folderID, project: project), as: Self.self)
        }.value
    }

    static func validate(_ source: KnowledgeSource, root: URL, folderID: String?, project: String) async throws -> Bool {
        struct Validation: Decodable { let valid: Bool }
        try Task.checkCancellation()
        return try await Task.detached(priority: .userInitiated) {
            var input = arguments(folderID: folderID, project: project)
            input["source"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(source))
            return try RustBridge.shared.get().request(root: root, command: "knowledge-project-brief-validate",
                                                      arguments: input, as: Validation.self).valid
        }.value
    }

    private static func arguments(folderID: String?, project: String) -> [String: Any] {
        ["folderID": folderID as Any? ?? NSNull(), "project": project]
    }
}
