import AfterCore
import AfterLocalization
import SwiftUI

struct VoiceCommandOverlay: View {
    @ObservedObject var controller: VoiceCommandController
    var body: some View {
        if controller.isPresented {
            VoiceCommandPanel(controller: controller)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct VoiceCommandPanel: View {
    @ObservedObject private var theme = ThemeController.shared
    @EnvironmentObject private var app: AppStore
    @ObservedObject var controller: VoiceCommandController
    @FocusState private var commandFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle").foregroundStyle(Ink.accent)
                Text(L("Джарвис")).font(AppTypography.control.weight(.semibold))
                Spacer()
                if controller.result == nil && controller.hasDraft && !controller.isWorking {
                    Button { controller.reset(); commandFocused = true } label: { Image(systemName: "plus").frame(width: 24, height: 24) }
                        .buttonStyle(.plain).help(L("Новое поручение")).accessibilityLabel(L("Новое поручение"))
                }
                Button { controller.dismiss() } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).help(L("Закрыть поручение")).accessibilityLabel(L("Закрыть поручение"))
                    .accessibilityIdentifier("jarvis.close")
                    .disabled(controller.phase == .applying)
            }
            Text(panelContext).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(2)
            if let brief = controller.projectBrief {
                ProjectBriefView(brief: brief, openingID: controller.knowledgeOpeningID, open: controller.openProjectBriefSource)
                HStack {
                    Spacer()
                    Button(L("Новый вопрос")) { controller.reset(); commandFocused = true }
                        .buttonStyle(.borderless)
                }
            } else if let matches = controller.jarvisMatches {
                lexicalResults(matches)
            } else if let matches = controller.jarvisSemantic {
                semanticResults(matches)
            } else if let read = controller.assistantRead {
                Text(read.state == .notFound ? L("Задачи не найдены.") :
                     read.state == .clarify ? L("Выберите подходящую задачу.") :
                     read.plan.intent == .inspect ? L("Последняя задача") : L("Найденные задачи"))
                    .font(AppTypography.heading)
                Text(L(read.selectionExplanation)).font(AppTypography.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(read.targets) { target in
                            Button { controller.openAssistantTarget(target) } label: {
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(target.title).font(AppTypography.body).lineLimit(2)
                                        if !target.detail.isEmpty {
                                            Text(target.detail).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                        if let due = target.due, !due.isEmpty {
                                            Text(due).font(AppTypography.caption).foregroundStyle(.secondary)
                                        }
                                        if let report = target.latestReport {
                                            Text(L("Последний отчёт агента")).font(AppTypography.caption.weight(.semibold))
                                            if let actor = report.actor, !actor.isEmpty {
                                                Text(actor).font(AppTypography.caption).foregroundStyle(.secondary)
                                            }
                                            if !report.text.isEmpty {
                                                Text(report.text + (report.textTruncated ? "…" : ""))
                                                    .font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(5)
                                            }
                                            if report.artifactsTruncated {
                                                Text(L("Другие артефакты — в истории задачи."))
                                                    .font(AppTypography.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        if let history = target.recentHistory, !history.isEmpty {
                                            Text(L("Последние события")).font(AppTypography.caption.weight(.semibold))
                                            ForEach(Array(history.enumerated()), id: \.offset) { _, event in
                                                Text(event).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(2)
                                            }
                                        }
                                    }
                                    Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.padding(.vertical, 9).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(controller.isWorking)
                                .accessibilityIdentifier("assistant-read-target-\(target.taskID)")
                            if let report = target.latestReport, let eventID = report.eventID {
                                ForEach(report.artifacts) { artifact in
                                    Button { controller.openAssistantTarget(target, eventID: eventID, artifactID: artifact.id) } label: {
                                        Label(artifact.title, systemImage: "doc.text")
                                    }.buttonStyle(.borderless).font(AppTypography.caption)
                                        .disabled(controller.isWorking)
                                        .accessibilityIdentifier("assistant-read-artifact-\(artifact.id)")
                                }
                            }
                        }
                    }
                }.frame(maxHeight: 220)
                ForEach(read.warnings, id: \.self) { warning in
                    Text(L(warning)).font(AppTypography.caption).foregroundStyle(.secondary)
                }
                if read.truncated {
                    Text(L("Показаны не все результаты. Уточните запрос."))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if controller.isWorking {
                        ProgressView().controlSize(.small)
                        Button(L("Остановить")) { controller.cancelWork() }.buttonStyle(.borderless)
                    }
                    Spacer()
                    if !read.targets.isEmpty {
                        Button(L("Уточнить")) { controller.continueAssistantRead(); commandFocused = true }
                            .buttonStyle(.borderless).disabled(controller.isWorking)
                            .accessibilityIdentifier("assistant-read-followup")
                    }
                    Button(L("Новый вопрос")) { controller.reset(); commandFocused = true }
                        .buttonStyle(.borderless).disabled(controller.isWorking)
                }
            } else if let notes = controller.assistantNotes {
                Text(notes.targets.isEmpty ? L("Заметки не найдены.") : L("Найденные заметки"))
                    .font(AppTypography.heading)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(notes.targets) { target in
                            Button { controller.openAssistantNote(target) } label: {
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(target.title).font(AppTypography.body).lineLimit(2)
                                        if !target.excerpt.isEmpty {
                                            Text(target.excerpt).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(3)
                                        }
                                    }
                                    Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.padding(.vertical, 9).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(controller.isWorking)
                                .accessibilityIdentifier("assistant-note-target-\(target.noteID)")
                        }
                    }
                }.frame(maxHeight: 220)
                if notes.truncated {
                    Text(L("Показаны не все результаты. Уточните запрос."))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if controller.isWorking { ProgressView().controlSize(.small) }
                    Spacer()
                    if !notes.targets.isEmpty {
                        Button(L("Уточнить")) { controller.continueAssistantNotes(); commandFocused = true }
                            .buttonStyle(.borderless).disabled(controller.isWorking)
                            .accessibilityIdentifier("assistant-note-followup")
                    }
                    Button(L("Новый вопрос")) { controller.reset(); commandFocused = true }
                        .buttonStyle(.borderless).disabled(controller.isWorking)
                }
            } else if let answer = controller.knowledgeAnswer {
                KnowledgeAnswerView(answer: answer, openingID: controller.knowledgeOpeningID,
                                    staleSourceIDs: controller.staleKnowledgeSourceIDs, open: controller.openKnowledgeSource)
                HStack {
                    Button { KnowledgeAnswerView.copy(answer) } label: { Image(systemName: "doc.on.doc").frame(width: 24, height: 24) }
                        .buttonStyle(.plain).help(L("Скопировать ответ")).accessibilityLabel(L("Скопировать ответ"))
                    Spacer()
                    if controller.staleKnowledgeSourceIDs.isEmpty {
                        Button(L("Уточнить")) { controller.continueQuestion(); commandFocused = true }
                            .buttonStyle(.borderless).accessibilityIdentifier("jarvis.answer.followup")
                    } else {
                        Button(L("Повторить вопрос")) { controller.retryKnowledgeQuestion() }
                            .buttonStyle(.borderless).disabled(app.busy || controller.knowledgeOpeningID != nil)
                            .accessibilityIdentifier("jarvis.answer.retry")
                    }
                    Button(L("Новый вопрос")) { controller.reset(); commandFocused = true }.buttonStyle(.borderless)
                }
            } else if let result = controller.result {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.green)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(result.title).font(AppTypography.heading)
                        Text(result.detail).font(AppTypography.body).lineLimit(6).textSelection(.enabled)
                    }
                }
                HStack {
                    Button(L("Открыть")) { controller.openResult() }.buttonStyle(AfterSoftButtonStyle(.primary)).tint(Ink.actionFill).disabled(controller.isWorking)
                    if result.canUndo { Button(L("Отменить изменение")) { controller.undo() }.buttonStyle(.borderless).disabled(controller.isWorking) }
                    if controller.isWorking { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(L("Продолжить")) { controller.continueCommand(); commandFocused = true }.buttonStyle(.borderless).disabled(controller.isWorking)
                    Button { controller.reset(); commandFocused = true } label: { Image(systemName: "plus").frame(width: 24, height: 24) }
                        .buttonStyle(.plain).disabled(controller.isWorking).help(L("Новое поручение")).accessibilityLabel(L("Новое поручение"))
                }
            } else if let plan = controller.plan, plan.reviewRequired == true, [.reviewing, .applying].contains(controller.phase) {
                Text(plan.title).font(AppTypography.heading)
                if ["appendTaskContext", "appendTaskContexts", "appendTask"].contains(plan.action ?? "") {
                    TextField(L("Что добавить к задачам"), text: $controller.reviewText, axis: .vertical)
                        .font(AppTypography.body).lineLimit(3...6)
                        .textFieldStyle(.plain).padding(10)
                        .background(Ink.soft, in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityLabel(L("Текст дополнения"))
                        .accessibilityIdentifier("voice-review-text").disabled(controller.isWorking)
                } else {
                    Text(plan.detail).font(AppTypography.control).foregroundStyle(.secondary)
                }
                HStack {
                    Text(reviewLabel(plan.action)).font(AppTypography.control.weight(.medium))
                    Spacer()
                    Text(LF("Выбрано: {0}", arguments: [String(describing: (controller.selectedTargetIDs.count))]))
                        .font(AppTypography.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(plan.candidates ?? []) { candidate in
                            Toggle(isOn: Binding(
                                get: { controller.selectedTargetIDs.contains(candidate.id) },
                                set: { controller.toggleReviewTarget(candidate, selected: $0) }
                            )) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                                        Text(candidate.title).font(AppTypography.body).lineLimit(2)
                                        if candidate.completed == true {
                                            Text(L("Выполнена")).font(AppTypography.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    if let reason = candidate.reason, !reason.isEmpty {
                                        Text(reason).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit((plan.action ?? "").contains("Cards") ? 8 : 3).textSelection(.enabled)
                                    } else if !candidate.detail.isEmpty {
                                        Text(candidate.detail).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit((plan.action ?? "").contains("Cards") ? 8 : 3)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox).padding(.vertical, 9)
                            .accessibilityIdentifier("voice-review-target-\(candidate.id)").disabled(controller.isWorking)
                            if candidate.id != plan.candidates?.last?.id { Divider() }
                        }
                    }
                }.frame(maxHeight: 240)
                HStack {
                    Button(L("Изменить поручение")) { controller.editCommand(); commandFocused = true }
                        .buttonStyle(.borderless).disabled(controller.isWorking)
                    Spacer()
                    Button { controller.confirmReview() } label: {
                        HStack(spacing: 7) {
                            if controller.phase == .applying { ProgressView().controlSize(.small) }
                            Text(controller.phase == .applying ? L("Сохраняю…") : L("Применить"))
                        }
                    }
                        .buttonStyle(AfterSoftButtonStyle(.primary)).tint(Ink.actionFill)
                        .disabled(!controller.canConfirmReview || app.busy)
                        .accessibilityIdentifier("voice-review-confirm")
                }
            } else if controller.phase == .choosing, let plan = controller.plan {
                Text(plan.title).font(AppTypography.heading)
                Text(plan.detail).font(AppTypography.control).foregroundStyle(.secondary)
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(plan.candidates ?? []) { candidate in
                            Button { controller.choose(candidate) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(candidate.title).font(AppTypography.body).lineLimit(2)
                                        if !candidate.detail.isEmpty { Text(candidate.detail).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit((plan.action ?? "").contains("Cards") ? 8 : 3) }
                                    }
                                    Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.padding(.vertical, 10).padding(.horizontal, 8).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(maxHeight: 200)
                Button(L("Изменить поручение")) { controller.editCommand(); commandFocused = true }.buttonStyle(.borderless)
            } else {
                HStack(spacing: 8) {
                    TextField(L("Найдите материал, задайте вопрос или откройте раздел"), text: $controller.text, axis: .vertical)
                        .font(AppTypography.body).lineLimit(1...4).textFieldStyle(.plain)
                        .focused($commandFocused).disabled(controller.isWorking)
                        .accessibilityLabel(L("Текст поручения")).accessibilityIdentifier("voice-command-text")
                        .onSubmit { if canSubmit { submit() } }
                        .afterSearchFieldSurface(isFocused: commandFocused)
                    Button {
                        if controller.phase == .capturing { controller.finishDictation() }
                        else { controller.startDictation() }
                    } label: {
                        Image(systemName: controller.phase == .capturing ? "stop.fill" : "mic.fill")
                            .frame(width: 28, height: 28)
                            .foregroundStyle(controller.phase == .capturing ? Ink.recordFill : Ink.accent)
                    }.buttonStyle(.borderless)
                        .disabled(controller.phase != .capturing && (controller.isWorking || app.busy || !app.isFeatureEnabled(.assistant)))
                        .help(dictationHelp)
                        .accessibilityLabel(controller.phase == .capturing ? L("Завершить диктовку") : L("Надиктовать поручение"))
                    Button(controller.projectBriefNeedsRefresh ? L("Обновить бриф") : L("Выполнить"), action: submit)
                        .buttonStyle(AfterSoftButtonStyle(.primary)).tint(Ink.actionFill)
                        .disabled(!canSubmit)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .accessibilityIdentifier(controller.projectBriefNeedsRefresh ? "jarvis.project-brief.retry" : "jarvis.submit")
                }
                if controller.isWorking {
                    HStack(spacing: 8) {
                        if controller.phase != .capturing { ProgressView().controlSize(.small) }
                        Text(phaseLabel).font(AppTypography.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if controller.phase != .applying { Button(L("Остановить")) { controller.cancelWork() }.buttonStyle(.borderless) }
                    }
                } else if app.isFeatureEnabled(.assistant) {
                    Text(app.settings.speechMode == "local" ? L("Диктовка на Mac") : L(app.settings.speechDestinationLabel))
                        .font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let message = controller.message {
                Text(message).font(AppTypography.caption).foregroundStyle(controller.phase == .reviewing ? Ink.warning : .secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice-command-message")
            }
        }
        .padding(18).frame(width: 430, alignment: .leading)
        .appSurface(.floatingPanel)
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.line, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.15), radius: 18, y: 5)
        .onAppear { commandFocused = true }
        .onExitCommand { controller.dismiss() }
        .accessibilityElement(children: .contain).accessibilityLabel(L("Джарвис"))
        .accessibilityIdentifier("jarvis.panel")
    }

    private var panelContext: String {
        if controller.jarvisMatches != nil || controller.jarvisSemantic != nil || controller.knowledgeAnswer != nil
            || controller.assistantRead != nil || controller.assistantNotes != nil { return controller.text }
        return controller.contextLabel
    }

    private var canSubmit: Bool {
        !controller.isWorking && !controller.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        commandFocused = false
        controller.perform()
        if controller.phase == .editing { commandFocused = true }
    }

    private var dictationHelp: String {
        if controller.phase == .capturing { return L("Завершить диктовку") }
        if !app.isFeatureEnabled(.assistant) { return L("Включите ответы и поручения Джарвиса в настройках.") }
        return L("Надиктовать поручение")
    }

    private func lexicalResults(_ matches: JarvisNavigation.Matches) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(matches.hits.isEmpty ? L("Ничего не найдено") : L("Выберите материал")).font(AppTypography.heading)
            if !matches.hits.isEmpty {
                JarvisResultScroll(maximumHeight: 230) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(matches.hits) { hit in
                            let title = hit.materialTitle ?? hit.meetingTitle
                            let provenance = hit.materialTitle.map { _ in
                                hit.meetingID.isEmpty ? L("Входящие") : hit.meetingTitle
                            }
                            Button { controller.openJarvisHit(hit) } label: {
                                searchRow(id: hit.id, title: title, excerpt: hit.kind == "title" ? "" : hit.snippet,
                                          kind: hit.noteKind ?? hit.kind, start: hit.start, provenance: provenance)
                            }.buttonStyle(.plain).disabled(controller.isWorking)
                                .accessibilityLabel(Text(title))
                                .accessibilityIdentifier("jarvis.hit." + hit.id)
                        }
                    }
                }
            }
            ForEach(matches.response.warnings, id: \.self) { Text(L($0)).font(AppTypography.caption).foregroundStyle(Ink.warning) }
            if matches.response.truncated {
                Text(L("Показаны не все результаты. Уточните запрос.")).font(AppTypography.caption).foregroundStyle(.secondary)
            }
            searchActions
        }.accessibilityElement(children: .contain).accessibilityIdentifier("jarvis.results")
    }

    private func semanticResults(_ matches: JarvisSemanticMatches) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(matches.sources.isEmpty ? L("Ничего не найдено") : L("Выберите материал")).font(AppTypography.heading)
            if !matches.sources.isEmpty {
                JarvisResultScroll(maximumHeight: 230) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(matches.sources) { source in
                            Button { controller.openJarvisSemanticSource(source) } label: {
                                searchRow(id: source.id, title: source.title, excerpt: source.excerpt, kind: source.kind, start: source.start)
                            }.buttonStyle(.plain).disabled(controller.isWorking)
                                .accessibilityIdentifier("jarvis.semantic.hit." + source.id)
                        }
                    }
                }
            }
            switch matches.status {
            case .disabled: semanticNotice("Поиск по смыслу выключен. Показаны результаты по словам.")
            case .needsRefresh: semanticNotice("Поиск по смыслу ещё готовится. Показаны результаты по словам.")
            case .unavailable: semanticNotice("Модель поиска недоступна. Показаны результаты по словам.")
            case .checking, .ready: EmptyView()
            }
            ForEach(matches.warnings, id: \.self) { Text(L($0)).font(AppTypography.caption).foregroundStyle(Ink.warning) }
            searchActions
        }.accessibilityElement(children: .contain).accessibilityIdentifier("jarvis.results")
    }

    private func semanticNotice(_ key: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(L(key)).frame(maxWidth: .infinity, alignment: .leading)
            Button(L("Настроить…")) {
                controller.dismiss()
                app.openSettings("semantic")
            }.buttonStyle(.borderless)
        }.font(AppTypography.caption).foregroundStyle(.secondary)
    }

    private var searchActions: some View {
        HStack {
            Spacer()
            Button(L("Уточнить")) { controller.editCommand(); commandFocused = true }
                .buttonStyle(.borderless).disabled(controller.isWorking)
        }
    }

    private func searchRow(id: String, title: String, excerpt: String, kind: String, start: Double?, provenance: String? = nil) -> some View {
        let icon = ["task": "checklist", "note": "note.text", "code": "curlybraces", "card": "rectangle.on.rectangle",
                    "meeting": "rectangle.stack", "transcript": "quote.bubble"][kind] ?? "doc.text"
        let timestamp = start.flatMap { $0.isFinite && $0 >= 0 ? Exporter.timestamp($0) : nil }
        let metadata = [provenance, timestamp].compactMap { $0 }.joined(separator: " · ")
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).foregroundStyle(Ink.accent).frame(width: 19)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(AppTypography.body).lineLimit(2)
                if !excerpt.isEmpty {
                    Text(excerpt).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if !metadata.isEmpty {
                    Text(metadata).font(AppTypography.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if controller.jarvisOpeningID == id { ProgressView().controlSize(.mini) }
            else { Image(systemName: "chevron.right").font(AppTypography.caption).foregroundStyle(.secondary) }
        }.padding(.vertical, 7).contentShape(Rectangle())
            .accessibilityValue(Text([excerpt, metadata].filter { !$0.isEmpty }.joined(separator: " · ")))
    }

    private func reviewLabel(_ action: String?) -> String {
        let value = action ?? ""
        if value.contains("Cards") { return L("Карточки") }
        if value.hasSuffix("Meeting") { return L("Встреча") }
        if value.hasSuffix("Note") { return L("Заметка") }
        return L("Задачи")
    }
    private var phaseLabel: String {
        switch controller.phase {
        case .authorizing: L("Включаю микрофон…")
        case .capturing: L("Слушаю…")
        case .transcribing: L("Распознаю…")
        case .planning: L("Разбираю…")
        case .applying: L("Сохраняю…")
        default: ""
        }
    }
}
