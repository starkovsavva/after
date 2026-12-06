import AfterCore
import AfterLocalization
import SwiftUI

struct ProjectBriefView: View {
    @ObservedObject private var theme = ThemeController.shared
    let brief: JarvisProjectBrief
    let openingID: String?
    let open: (KnowledgeSource) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("Перед созвоном"))
                    .font(AppTypography.heading)
                    .accessibilityAddTraits(.isHeader)
                Text(brief.project)
                    .font(AppTypography.control)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(brief.project)
            }
            if brief.lastMeeting == nil && brief.decisions.isEmpty && brief.openTasks.isEmpty && brief.notes.isEmpty {
                Text(L("В этом проекте пока нет материалов для брифа."))
                    .font(AppTypography.body)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("jarvis.project-brief.empty")
            } else {
                JarvisResultScroll(maximumHeight: 300) {
                    VStack(alignment: .leading, spacing: 12) {
                        if brief.decisions.isEmpty, let meeting = brief.lastMeeting {
                            section(L("Последняя встреча"), sources: [meeting], kind: "meeting", icon: "waveform")
                        }
                        section(L("Последние решения"), sources: brief.decisions, kind: "decision", icon: "checkmark.circle",
                                leadWithExcerpt: true)
                        section(L("Открытые задачи"), sources: brief.openTasks, kind: "task", icon: "checklist")
                        section(L("Заметки к встречам"), sources: brief.notes, kind: "note", icon: "note.text")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 3)
                }
            }
            if brief.partial {
                Text(L("Бриф охватывает часть материалов проекта."))
                    .font(AppTypography.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("jarvis.project-brief.partial")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("jarvis.project-brief")
    }

    @ViewBuilder private func section(_ title: String, sources: [KnowledgeSource], kind: String, icon: String,
                                     leadWithExcerpt: Bool = false) -> some View {
        if !sources.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(AppTypography.controlStrong)
                    .accessibilityAddTraits(.isHeader)
                ForEach(sources) { source in
                    Button { open(source) } label: {
                        sourceLabel(source, icon: icon, leadWithExcerpt: leadWithExcerpt)
                    }
                    .buttonStyle(.plain)
                    .disabled(openingID != nil)
                    .help(source.excerpt.isEmpty ? source.title : source.excerpt)
                    .accessibilityIdentifier("jarvis.project-brief.\(kind).\(source.id)")
                }
            }
        }
    }

    private func sourceLabel(_ source: KnowledgeSource, icon: String, leadWithExcerpt: Bool) -> some View {
        let showExcerptFirst = leadWithExcerpt && !source.excerpt.isEmpty
        let title = showExcerptFirst ? source.excerpt : source.title
        let detail = showExcerptFirst ? source.title : source.excerpt
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if openingID == source.id {
                    ProgressView().controlSize(.mini).frame(width: 14)
                } else {
                    Image(systemName: icon).frame(width: 14).accessibilityHidden(true)
                }
                Text(title).lineLimit(3).multilineTextAlignment(.leading)
                if let start = source.start, start.isFinite, start >= 0 {
                    Text(Exporter.timestamp(start)).monospacedDigit()
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").accessibilityHidden(true)
            }
            .font(AppTypography.captionStrong)
            .foregroundStyle(Ink.accent)
            if !detail.isEmpty && detail != title {
                Text(detail)
                    .font(AppTypography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.leading, 21)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
