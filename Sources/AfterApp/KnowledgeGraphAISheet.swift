import AfterLocalization
import SwiftUI

struct KnowledgeGraphAISheet: View {
    @ObservedObject var organizer: KnowledgeGraphAIController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                AppPageHeader(title: L("Связи графа с ИИ"), modal: true)
                Label(organizer.reviewScopeName, systemImage: "folder")
                    .font(AppTypography.caption).foregroundStyle(Ink.secondaryText)
            }
            if let error = organizer.error {
                Label(error, systemImage: "exclamationmark.circle").font(AppTypography.control)
                    .foregroundStyle(Ink.warning).textSelection(.enabled)
                    .accessibilityIdentifier("knowledge.graph.ai.error")
            }
            if let receipt = organizer.receipt {
                Label(LF("Добавлено связей: {0} · Удалено: {1}", arguments: [String(receipt.added), String(receipt.removed)]),
                      systemImage: "checkmark.circle")
                    .font(AppTypography.heading)
                    .accessibilityIdentifier("knowledge.graph.ai.applied")
                Spacer()
            } else if let proposal = organizer.proposal {
                review(proposal)
            } else if organizer.activity == .generating {
                ProgressView(L("Ищу связи в заметках и встречах…"))
                    .accessibilityIdentifier("knowledge.graph.ai.generating")
                Spacer()
            } else {
                Spacer()
            }
            Divider()
            HStack {
                Button(L("Закрыть")) { organizer.dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(organizer.mutating)
                    .accessibilityIdentifier("knowledge.graph.ai.close")
                Spacer()
                if organizer.activity != .generating {
                    if organizer.receipt == nil {
                        Button(L("Уточнить в Джарвисе")) { organizer.refineInJarvis() }
                            .buttonStyle(.borderless)
                            .disabled(organizer.mutating)
                            .accessibilityIdentifier("knowledge.graph.ai.refine")
                    }
                    if organizer.needsRefresh {
                        Button(L("Обновить предложение")) { organizer.refreshProposal() }
                            .buttonStyle(AfterSoftButtonStyle(.primary))
                            .disabled(!organizer.canStart)
                            .accessibilityIdentifier("knowledge.graph.ai.refresh")
                    } else if let proposal = organizer.proposal, !proposal.changes.isEmpty {
                        Button(organizer.mutating ? L("Применяю изменения…") : L("Применить изменения")) { organizer.apply() }
                            .buttonStyle(AfterSoftButtonStyle(.primary))
                            .disabled(!organizer.canStart || !organizer.isCurrentScope)
                            .accessibilityIdentifier("knowledge.graph.ai.apply")
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 625, height: 515)
        .background(Ink.paper)
        .appControlDefaults()
        .interactiveDismissDisabled(organizer.mutating)
        .onDisappear { organizer.dismiss() }
    }

    private func review(_ proposal: KnowledgeGraphAIProposal) -> some View {
        let materials = Dictionary(uniqueKeysWithValues: proposal.materials.map { ($0.id, $0) })
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !proposal.instruction.isEmpty {
                    Text(proposal.instruction).font(AppTypography.control).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if proposal.total > proposal.materials.count {
                    Text(LF("Рассмотрено материалов: {0} из {1}", arguments: [String(proposal.materials.count), String(proposal.total)]))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
                if proposal.changes.isEmpty {
                    Text(L("Подходящих изменений связей нет.")).font(AppTypography.heading)
                } else {
                    Text(LF("Будет добавлено: {0} · Удалено: {1}", arguments: [String(proposal.changes.additions.count), String(proposal.changes.removals.count)]))
                        .font(AppTypography.caption).foregroundStyle(Ink.secondaryText)
                }
                if !proposal.changes.additions.isEmpty {
                    Text(L("Добавить связи")).font(AppTypography.heading)
                    ForEach(proposal.changes.additions) { change in
                        row(title: pairTitle(change.sourceID, change.targetID, materials: materials),
                            symbol: "plus.circle", detail: graphRelationLabel(change.relation) + " · " + change.reason)
                            .accessibilityIdentifier("knowledge.graph.ai.add." + change.id)
                    }
                }
                if !proposal.changes.removals.isEmpty {
                    Text(L("Убрать связи ИИ")).font(AppTypography.heading)
                    ForEach(proposal.changes.removals) { change in
                        row(title: pairTitle(change.sourceID, change.targetID, materials: materials),
                            symbol: "minus.circle", detail: nil)
                            .accessibilityIdentifier("knowledge.graph.ai.remove." + change.id)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityElement(children: .contain)
            .accessibilityIdentifier("knowledge.graph.ai.review")
    }

    private func pairTitle(_ source: String, _ target: String, materials: [String: KnowledgeGraphAIProposal.Material]) -> String {
        func title(_ id: String) -> String {
            guard let item = materials[id] else { return id }
            return item.title.isEmpty ? (item.kind == .meeting ? L("Встреча") : L("Новая заметка")) : item.title
        }
        return title(source) + " ↔ " + title(target)
    }

    private func row(title: String, symbol: String, detail: String?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(AppTypography.controlStrong).fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail).font(AppTypography.control).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(9).background(Ink.soft, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
    }
}

func graphRelationLabel(_ relation: String) -> String {
    relation == "logical" ? L("Логическая связь") : L("Общая тема")
}
