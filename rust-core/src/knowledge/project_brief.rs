//! Read-only project preparation from explicit workspace membership and published sources.
use super::{bounded, current, derived_state, domain, identifier, meeting_source_directory, note_fingerprint, safe_bytes, safe_json, source, Source};
use crate::ai_config::FeatureResolver;
use crate::domain::{config::AppFeatures, workspace::CapturedNote};
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};

const MAX_DECISIONS: usize = 2;
const MAX_TASKS: usize = 3;
const MAX_NOTES: usize = 2;
const MAX_MEETING_ATTEMPTS: usize = 12;
const MAX_SEGMENTS: usize = 100_000;
const TRANSCRIPT_BYTES: u64 = 64 * 1_048_576;
const SUMMARY_BYTES: u64 = 8 * 1_048_576;

#[derive(Debug)]
enum BriefError {
    ProjectName,
    Scope,
    Disabled,
    MissingProject,
    AmbiguousProject,
    Changed,
}

impl std::fmt::Display for BriefError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::ProjectName => "Укажите точное название проекта.",
            Self::Scope => "Некорректная область брифа проекта.",
            Self::Disabled => "Включите базу знаний в настройках → Возможности.",
            Self::MissingProject => "Проект не найден в выбранной области.",
            Self::AmbiguousProject => "Проект есть в нескольких папках. Выберите папку для брифа.",
            Self::Changed => "Материалы проекта изменились. Подготовьте бриф заново.",
        })
    }
}
impl std::error::Error for BriefError {}

struct Request<'a> {
    project: String,
    folder: Option<&'a str>,
}

impl<'a> Request<'a> {
    fn parse(input: &'a Value) -> Result<Self> {
        let project = input["project"].as_str().filter(|name| bounded(name, 512))
            .map(normalize).filter(|name| !name.is_empty()).ok_or(BriefError::ProjectName)?;
        let folder = match input.get("folderID") {
            None | Some(Value::Null) => None,
            Some(value) => Some(value.as_str().filter(|id| identifier(id)).ok_or(BriefError::Scope)?),
        };
        Ok(Self { project, folder })
    }
}

fn normalize(name: &str) -> String {
    name.trim().nfd().filter(|character| !is_combining_mark(*character)).flat_map(char::to_lowercase).collect()
}

#[derive(PartialEq)]
struct Meeting {
    id: String,
    title: String,
    project: String,
    created: f64,
    published: bool,
    stamp: String,
}

impl Meeting {
    fn read(root: &Path, id: &str, project: &str) -> Option<Self> {
        let directory = meeting_source_directory(root, id).ok()?;
        let stamp = crate::search::source_stamp(&directory);
        let meta = crate::storage::compatible_meta(safe_json(&directory.join("meta.json"), 1_048_576).ok()?, id).ok()?;
        if meta["libraryKind"] == "cards" { return None; }
        let title = meta["title"].as_str().filter(|title| !title.trim().is_empty())?.to_owned();
        let created = meta["createdAt"].as_f64().filter(|date| date.is_finite())?;
        let published = matches!(meta["status"].as_str(), Some("ready" | "transcribed"))
            && crate::platform_fs::open_read(&directory.join("transcript.json")).ok()
                .and_then(|file| file.metadata().ok()).is_some_and(|file| (1..=TRANSCRIPT_BYTES).contains(&file.len()));
        Some(Self { id: id.into(), title, project: project.trim().into(), created, published, stamp })
    }

    fn link(&self, kind: &str, key: &str, text: &str) -> Source {
        let fingerprint = format!("{:x}", Sha256::digest(self.stamp.as_bytes()));
        let mut link = source(kind, &format!("{}:{key}", self.id), &self.title, text, fingerprint);
        link.meeting_id = Some(self.id.clone());
        link
    }
}

#[derive(PartialEq)]
struct Selection {
    folder: Option<String>,
    meetings: Vec<Meeting>,
    tasks: Vec<(String, u64)>,
    notes: Vec<Source>,
    partial: bool,
}

fn note_link(note: &CapturedNote) -> Source {
    let title = if note.title.trim().is_empty() { note.text.lines().next().unwrap_or("Заметка") } else { &note.title };
    let mut link = source("note", &note.id, title, &note.text, note_fingerprint(note));
    link.note_id = Some(note.id.clone());
    link.meeting_id = note.meeting_id.clone();
    link
}

fn select(root: &Path, request: &Request<'_>) -> Result<Selection> {
    let profiles = FeatureResolver::new(root)?;
    let workspace = profiles.workspace();
    if let Some(folder) = request.folder {
        ensure!(workspace.folders.iter().any(|item| item.id == folder), BriefError::Scope);
    }
    let mut grants: HashMap<Option<String>, AppFeatures> = HashMap::new();
    let mut permits = |folder: Option<&str>, tasks: bool| -> Result<bool> {
        if request.folder.is_some() && request.folder != folder { return Ok(false); }
        let features = match grants.entry(folder.map(str::to_owned)) {
            std::collections::hash_map::Entry::Occupied(entry) => entry.into_mut(),
            std::collections::hash_map::Entry::Vacant(entry) => entry.insert(profiles.features_for(&json!({"folderID": folder}))?),
        };
        Ok(features.knowledge_base && (!tasks || features.tasks))
    };
    let mut enabled = permits(request.folder, false)?;
    if !enabled && request.folder.is_none() {
        for folder in &workspace.folders { enabled |= permits(Some(&folder.id), false)?; }
    }
    ensure!(enabled, BriefError::Disabled);

    let mut meetings = Vec::new();
    let mut meeting_folders = HashMap::new();
    let mut resolved_folder = None;
    for context in &workspace.contexts {
        let folder = context.folder_id.as_deref();
        meeting_folders.insert(context.meeting_id.as_str(), folder);
        if normalize(&context.project) == request.project && permits(folder, false)? {
            if let Some(meeting) = Meeting::read(root, &context.meeting_id, &context.project) {
                ensure!(resolved_folder.is_none_or(|resolved| resolved == folder), BriefError::AmbiguousProject);
                resolved_folder = Some(folder);
                meetings.push(meeting);
            }
        }
    }
    let folder = resolved_folder.ok_or(BriefError::MissingProject)?;
    meetings.sort_by(|a, b| b.created.total_cmp(&a.created).then_with(|| a.id.cmp(&b.id)));
    let published: HashSet<_> = meetings.iter().filter(|meeting| meeting.published).map(|meeting| meeting.id.as_str()).collect();
    let assigned: HashMap<_, _> = workspace.task_workspaces.iter()
        .map(|task| (task.note_id.as_str(), task.project.trim())).collect();
    let mut tasks = Vec::new();
    let mut notes = Vec::new();
    for note in &workspace.notes {
        if note.trashed_at.is_some() || !matches!(note.kind.as_str(), "note" | "task") { continue; }
        let meeting = note.meeting_id.as_deref();
        let note_folder = note.folder_id.as_deref().or_else(|| meeting.and_then(|id| meeting_folders.get(id).copied().flatten()));
        let task = note.kind == "task";
        if note_folder != folder || !permits(note_folder, task)? { continue; }
        if task {
            if note.completed { continue; }
            let explicit = assigned.get(note.id.as_str()).copied().filter(|name| !name.is_empty());
            let origin = meeting.or_else(|| note.task_origin.as_ref().and_then(|origin| origin["meetingID"].as_str()));
            let linked = explicit.map_or_else(|| origin.is_some_and(|meeting| published.contains(meeting)),
                |name| normalize(name) == request.project);
            if linked { tasks.push(note); }
        } else if meeting.is_some_and(|meeting| published.contains(meeting)) {
            notes.push(note);
        }
    }
    let order = |a: &&CapturedNote, b: &&CapturedNote| b.updated_at.total_cmp(&a.updated_at).then_with(|| a.id.cmp(&b.id));
    tasks.sort_by(order);
    notes.sort_by(order);
    let partial = meetings.iter().any(|meeting| !meeting.published) || tasks.len() > MAX_TASKS || notes.len() > MAX_NOTES;
    Ok(Selection { folder: folder.map(str::to_owned), meetings,
        tasks: tasks.into_iter().take(MAX_TASKS).map(|task| (task.id.clone(), task.revision)).collect(),
        notes: notes.into_iter().take(MAX_NOTES).map(note_link).collect(), partial })
}

fn passage_starts(transcript: &Value) -> HashMap<u64, Option<f64>> {
    let Some(segments) = transcript["segments"].as_array().filter(|items| items.len() <= MAX_SEGMENTS) else { return HashMap::new(); };
    let mut starts = HashMap::new();
    for segment in segments {
        let Some(id) = segment["id"].as_u64().filter(|id| *id <= i64::MAX as u64) else { continue; };
        let start = segment["start"].as_f64().filter(|start| start.is_finite() && *start >= 0.0
            && segment["end"].as_f64().is_some_and(|end| end.is_finite() && end >= *start)
            && segment["text"].as_str().is_some_and(|text| !text.trim().is_empty()));
        starts.entry(id).and_modify(|previous| *previous = None).or_insert(start);
    }
    starts
}

fn published_meeting(root: &Path, meeting: &Meeting) -> Result<Option<(Source, Vec<Source>, bool)>> {
    let directory = meeting_source_directory(root, &meeting.id)?;
    let Ok(bytes) = safe_bytes(&directory.join("transcript.json"), TRANSCRIPT_BYTES) else { return Ok(None); };
    let transcript_version = format!("{:x}", Sha256::digest(&bytes));
    let Ok(transcript) = serde_json::from_slice::<Value>(&bytes) else { return Ok(None); };
    drop(bytes);
    let starts = passage_starts(&transcript);
    drop(transcript);
    if !starts.values().any(Option::is_some) { return Ok(None); }
    let mut decisions = Vec::new();
    let mut partial = false;
    let summary_path = directory.join("summary.json");
    if fs_entry_exists(&summary_path)? {
        let summary = safe_json(&summary_path, SUMMARY_BYTES);
        if let Ok(summary) = summary {
            let state = derived_state(root, &meeting.id).ok().filter(|state| !state.dependency_unknown
                && summary["sourceFingerprint"].as_str() == Some(&transcript_version) && summary["sourceStale"] != true);
            partial |= state.is_none();
            for (index, item) in summary["items"].as_array().into_iter().flatten().take(10_000).enumerate() {
                if item["kind"] != "decision" { continue; }
                let first = item["segmentIDs"].as_array().filter(|items| items.iter().all(|id| {
                    id.as_u64().is_some_and(|id| starts.get(&id).is_some_and(Option::is_some))
                })).and_then(|items| items.first()).and_then(Value::as_u64)
                    .and_then(|id| starts.get(&id).copied().flatten().map(|start| (id, start)));
                let Some(((segment, start), text)) = first.zip(item["text"].as_str().filter(|text| !text.trim().is_empty())) else {
                    partial = true; continue;
                };
                if !state.as_ref().is_some_and(|state| state.items.contains(&index)) { partial = true; continue; }
                if decisions.len() == MAX_DECISIONS { partial = true; break; }
                let mut link = meeting.link("summary", &format!("item-{index}"), text);
                link.item_index = Some(index);
                link.segment_id = Some(segment);
                link.start = Some(start);
                decisions.push(link);
            }
        } else { partial = true; }
    }
    ensure!(crate::search::source_stamp(&directory) == meeting.stamp, BriefError::Changed);
    Ok(Some((meeting.link("meeting", "title", ""), decisions, partial)))
}

fn fs_entry_exists(path: &Path) -> Result<bool> {
    match std::fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Brief {
    project: String,
    #[serde(rename = "folderID")]
    folder_id: Option<String>,
    last_meeting: Option<Source>,
    decisions: Vec<Source>,
    open_tasks: Vec<Source>,
    notes: Vec<Source>,
    partial: bool,
}

fn build(root: &Path, request: &Request<'_>, wanted: Option<&Source>) -> Result<Brief> {
    let selection = select(root, request)?;
    let mut partial = selection.partial;
    let mut last_meeting = None;
    let mut decisions = Vec::new();
    for meeting in selection.meetings.iter().filter(|meeting| meeting.published).take(MAX_MEETING_ATTEMPTS) {
        if let Some((source, items, limited)) = published_meeting(root, meeting)? {
            last_meeting = Some(source);
            decisions = items;
            partial |= limited;
            break;
        }
        partial = true;
    }
    let mut open_tasks = Vec::new();
    for (id, revision) in &selection.tasks {
        let id = format!("manual:{id}");
        let context = domain(root, "task-context", json!({"taskID":id})).map_err(|_| BriefError::Changed)?;
        let task = &context["task"];
        ensure!(task["id"] == id && task["revision"] == *revision && task["virtual"] == false
            && task["completed"] == false, BriefError::Changed);
        let version = context["contextVersion"].as_str().ok_or(BriefError::Changed)?;
        let mut link = source("task", &id, task["title"].as_str().unwrap_or("Задача"), task["text"].as_str().unwrap_or(""), version.into());
        link.task_id = Some(id);
        open_tasks.push(link);
    }
    let task_scope = json!({"folderID": selection.folder});
    ensure!(open_tasks.iter().all(|task| current(root, task, &task_scope).unwrap_or(false)), BriefError::Changed);
    if let Some(wanted) = wanted {
        ensure!(last_meeting.iter().chain(&decisions).chain(&open_tasks).chain(&selection.notes).any(|source| source == wanted), BriefError::Changed);
        let scope = json!({"folderID": selection.folder, "materialsOnly": wanted.kind != "task"});
        ensure!(current(root, wanted, &scope).unwrap_or(false), BriefError::Changed);
    }
    ensure!(select(root, request).is_ok_and(|latest| latest == selection), BriefError::Changed);
    Ok(Brief { project: selection.meetings[0].project.clone(), folder_id: selection.folder,
        last_meeting, decisions, open_tasks, notes: selection.notes, partial })
}

#[cfg(test)]
mod tests;

pub(crate) fn project_brief(root: &Path, input: &Value) -> Result<Value> {
    Ok(serde_json::to_value(build(root, &Request::parse(input)?, None)?)?)
}

pub(crate) fn validate_project_source(root: &Path, input: &Value) -> Result<Value> {
    let request = Request::parse(input)?;
    let valid = Source::deserialize(&input["source"]).is_ok_and(|wanted| build(root, &request, Some(&wanted)).is_ok());
    Ok(json!({"valid": valid}))
}
