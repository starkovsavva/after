import AfterLocalization
import AppKit
import AfterCore
import SwiftUI

struct JarvisResultScroll<Content: View>: View {
    let maximumHeight: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                contentHeight = $0
            }
        }
        .frame(height: min(contentHeight ?? maximumHeight, maximumHeight))
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// Evidence stays next to the claim it supports. Navigation revalidates the
/// original before opening; model text can never create an application route.
struct KnowledgeAnswerView: View {
    @ObservedObject private var theme = ThemeController.shared
    let answer: KnowledgeAnswer
    let openingID: String?
    var staleSourceIDs: Set<String> = []
    let open: (KnowledgeSource) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(answer.title).font(AppTypography.heading).accessibilityAddTraits(.isHeader)
            JarvisResultScroll(maximumHeight: 300) { answerBody.padding(.trailing, 3) }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("knowledge.answer")
    }

    private var answerBody: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Array(answer.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                VStack(alignment: .leading, spacing: 8) {
                    Text(paragraph.text).font(AppTypography.body).lineSpacing(4)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(sources(for: paragraph)) { source in
                        Button { open(source) } label: {
                            citation(source)
                        }.buttonStyle(.plain).disabled(openingID != nil || staleSourceIDs.contains(source.id))
                            .help(source.excerpt).accessibilityIdentifier("knowledge.source." + source.id)
                    }
                }
            }
            ForEach(Array(answer.warnings.enumerated()), id: \.offset) { _, warning in
                Text(warning).font(AppTypography.caption).foregroundStyle(Ink.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if answer.truncated && answer.warnings.isEmpty {
                Text(L("Ответ подготовлен по части найденных материалов. Уточните тему или период, чтобы сузить поиск."))
                    .font(AppTypography.caption).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func citation(_ source: KnowledgeSource) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 7) {
                if openingID == source.id { ProgressView().controlSize(.mini).frame(width: 14) }
                else { Image(systemName: symbol(source.kind)).frame(width: 14).accessibilityHidden(true) }
                Text(source.title).lineLimit(2).multilineTextAlignment(.leading)
                if let start = source.start, start.isFinite, start >= 0 {
                    Text(Exporter.timestamp(start)).monospacedDigit()
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(AppTypography.caption).accessibilityHidden(true)
            }.font(AppTypography.captionStrong).foregroundStyle(Ink.accent)
            if !source.excerpt.isEmpty {
                Text(source.excerpt).font(AppTypography.caption).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
    private func sources(for paragraph: KnowledgeParagraph) -> [KnowledgeSource] {
        var seen = Set<String>()
        return paragraph.sourceIDs.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return answer.sources.first { $0.id == id }
        }
    }
    private func symbol(_ kind: String) -> String {
        switch kind {
        case "task": return "checklist"
        case "note": return "note.text"
        case "calendar": return "calendar"
        case "code": return "curlybraces"
        case "card": return "rectangle.on.rectangle"
        case "transcript": return "quote.bubble"
        default: return "doc.text"
        }
    }
    static func copy(_ answer: KnowledgeAnswer) {
        let lines = answer.paragraphs.map { paragraph in
            let references = paragraph.sourceIDs.compactMap { id in answer.sources.first { $0.id == id }?.title }
            return paragraph.text + (references.isEmpty ? "" : L("\n\nИсточник: ") + references.joined(separator: "; "))
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString((["# " + answer.title] + lines + answer.warnings).joined(separator: "\n\n"), forType: .string)
    }
}
