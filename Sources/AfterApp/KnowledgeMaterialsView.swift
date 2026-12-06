import AfterLocalization
import AfterPlatform
import Foundation
import AfterCore
import SwiftUI

extension AppStore {
    func knowledgeMaterialIsVisible(_ note: CapturedNote) -> Bool {
        let folder = note.folderID ?? note.meetingID.flatMap { folderID(for: $0) }
        return note.kind == "note" && note.trashedAt == nil &&
            (folderSelection == nil || folder == folderSelection) &&
            effectiveSettings(folderID: folder).features.knowledgeBase
    }

    func knowledgeMaterialIsVisible(_ meeting: Meeting) -> Bool {
        let folder = folderID(for: meeting.id)
        return meeting.libraryKind != "cards" && ["ready", "transcribed"].contains(meeting.status) &&
            (folderSelection == nil || folder == folderSelection) &&
            effectiveSettings(folderID: folder).features.knowledgeBase
    }

    func openKnowledgeNote(_ id: String) throws {
        guard notes.reload(), let note = notes.workspace.notes.first(where: { $0.id == id }),
              knowledgeMaterialIsVisible(note) else {
            throw AppError.message(L("Заметка больше недоступна."))
        }
        let (profile, _) = try folderProfile(for: note.folderID == nil ? note.meetingID : nil, folderID: note.folderID)
        guard profile.features?.knowledgeBase == true,
              folderSelection == nil || profile.folderID == folderSelection else {
            throw AppError.message(L("Заметка больше недоступна."))
        }
        openCapturedNote(note)
    }

    func openKnowledgeMeeting(_ id: String) throws {
        let metadata = meetingDirectory(id).appendingPathComponent("meta.json")
        guard notes.reload(), let meeting: Meeting = read(metadata), meeting.id == id,
              knowledgeMaterialIsVisible(meeting) else {
            throw AppError.message(L("Встреча больше недоступна."))
        }
        let (profile, _) = try folderProfile(for: id)
        guard profile.features?.knowledgeBase == true,
              folderSelection == nil || profile.folderID == folderSelection else {
            throw AppError.message(L("Встреча больше недоступна."))
        }
        openMeeting(id, tab: "transcript")
    }
}

/// Presentation shared by the library and suggested links. Identifiers remain
/// source identities; dates and provenance help people distinguish equal titles.
enum KnowledgeMaterialPresentation {
    static func date(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        return Date(timeIntervalSince1970: value).formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened).locale(UILocale()))
    }
    static func metadata(_ note: CapturedNote, timestamp: Double? = nil) -> String {
        [L("Заметка"), date(timestamp ?? note.createdAt), note.folder].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    static func metadata(_ meeting: Meeting) -> String {
        var parts = [L("Встреча"), date(meeting.createdAt)]
        if meeting.duration.isFinite, meeting.duration > 0, meeting.duration < 1_000_000 {
            let seconds = Int(meeting.duration)
            parts.append(String(format: "%d:%02d", seconds / 60, seconds % 60))
        }
        let filename = URL(fileURLWithPath: meeting.source).lastPathComponent
        if !filename.isEmpty, !["audio.mp3", "recording.mp3"].contains(filename) { parts.append(filename) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    static func suggestionTitle(terms: [String], notesOnly: Bool = false) -> String {
        let keywords = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.prefix(3).joined(separator: " · ")
        guard let first = keywords.first else {
            return L(notesOnly ? "Связанные заметки" : "Связанные материалы")
        }
        return String(first).uppercased(with: UILocale()) + keywords.dropFirst()
    }
}

struct KnowledgeMaterialRow: View {
    let title: String
    let metadata: String
    let meeting: Bool
    var snippet = ""
    var body: some View {
        HStack(spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: meeting ? "waveform" : "note.text")
                    .foregroundStyle(.secondary).frame(width: 18).padding(.top, 2).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(AppTypography.controlStrong).lineLimit(2)
                    if !snippet.isEmpty { Text(snippet).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(1) }
                    Text(metadata).font(AppTypography.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(AppTypography.caption)
                .foregroundStyle(.secondary).accessibilityHidden(true)
        }.contentShape(Rectangle())
    }
}

struct KnowledgeMaterialsView: View {
    @EnvironmentObject private var app: AppStore
    @State private var limit = 40
    @State private var error: String?
    private enum Material: Identifiable {
        case note(CapturedNote), meeting(Meeting)
        var id: String { switch self { case .note(let n): "note:" + n.id; case .meeting(let m): "meeting:" + m.id } }
        var date: Double { switch self { case .note(let n): n.updatedAt; case .meeting(let m): m.createdAt } }
    }
    private var materials: [Material] {
        let notes = app.notes.workspace.notes.filter(app.knowledgeMaterialIsVisible).map(Material.note)
        let meetings = app.meetings.filter(app.knowledgeMaterialIsVisible).map(Material.meeting)
        return (notes + meetings).sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }
    private func createNote() {
        var note = CapturedNote()
        let folder = app.notes.folder(app.folderSelection)
        note.folderID = folder?.id; note.folder = folder?.name ?? ""
        guard let saved = app.notes.save(note) else { error = app.notes.error; return }
        app.openCapturedNote(saved)
    }
    private func open(_ material: Material) {
        error = nil
        do {
            switch material {
            case .note(let note): try app.openKnowledgeNote(note.id)
            case .meeting(let meeting): try app.openKnowledgeMeeting(meeting.id)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
    private func snippet(_ note: CapturedNote) -> String {
        var text = note.text[...]
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let firstLine = text.split(maxSplits: 1, whereSeparator: \.isNewline).first,
           title.isEmpty || firstLine.trimmingCharacters(in: .whitespacesAndNewlines) == title {
            text = text[firstLine.endIndex...]
        }
        return text.prefix(200).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var body: some View {
        let rows = materials
        VStack(alignment: .leading, spacing: 12) {
            if let error { Text(error).font(AppTypography.caption).foregroundStyle(Ink.warning) }
            if rows.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L("Начните с заметки или встречи"))
                        .font(AppTypography.heading).accessibilityIdentifier("knowledge.materials.empty")
                    Text(L("Сохранённые заметки и расшифрованные встречи появятся здесь."))
                        .font(AppTypography.control).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(L("Новая заметка")) { createNote() }.buttonStyle(AfterSoftButtonStyle(.primary))
                            .accessibilityIdentifier("knowledge.materials.new-note")
                        Button(L("Записать встречу")) { app.showingRecord = true }.buttonStyle(AfterSoftButtonStyle())
                            .disabled(app.isRecording || app.startingRecording || app.stoppingRecording)
                            .accessibilityIdentifier("knowledge.materials.record")
                    }
                }.padding(.vertical, 16).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(L("Недавние материалы"))
                    .font(AppTypography.caption).foregroundStyle(.secondary)
                VStack(spacing: 0) {
                    ForEach(Array(rows.prefix(limit))) { material in
                        Button { open(material) } label: {
                            Group {
                                switch material {
                                case .note(let note):
                                    KnowledgeMaterialRow(title: note.displayTitle,
                                        metadata: KnowledgeMaterialPresentation.metadata(note, timestamp: note.updatedAt),
                                        meeting: false, snippet: snippet(note))
                                case .meeting(let meeting):
                                    KnowledgeMaterialRow(title: meeting.title, metadata: KnowledgeMaterialPresentation.metadata(meeting), meeting: true)
                                }
                            }.padding(.vertical, 8)
                        }.buttonStyle(.plain).accessibilityIdentifier("knowledge.material." + material.id)
                        Divider()
                    }
                }
                if rows.count > limit {
                    Button(L("Показать ещё")) { limit += 40 }.buttonStyle(.borderless)
                }
            }
        }.onChange(of: app.folderSelection) { _, _ in limit = 40; error = nil }
    }
}
