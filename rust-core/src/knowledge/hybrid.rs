//! Local semantic contributions to Jarvis' materials-only evidence pack.
//! A vector can propose a route. The current library supplies its evidence.
use super::*;
use crate::ai_config::FeatureResolver;

pub(crate) fn material_profile(root: &Path, scope: &Value) -> Result<FeatureResolver> {
    let profiles = FeatureResolver::new(root)?;
    let settings = profiles.settings_for(&json!({"folderID":scope["folderID"]}))?;
    let f = settings.features;
    ensure!(
        scope["materialsOnly"] == true
            && f.assistant
            && f.knowledge_base
            && f.semantic_search
            && settings.mode == "local",
        "Настройки поиска изменились"
    );
    Ok(profiles)
}

impl Candidate {
    pub(super) fn still_allowed(&self, root: &Path, input: &Value) -> bool {
        if let Some(manifest) = &self.semantic_manifest {
            if !crate::semantic::cached_manifest_is_current(root, manifest)
                || !material_profile(root, input).is_ok_and(|profiles| {
                    let route =
                        json!({"noteID":self.source.note_id,"meetingID":self.source.meeting_id});
                    profiles
                        .features_for(&route)
                        .is_ok_and(|f| f.semantic_search)
                })
            {
                return false;
            }
        }
        current(root, &self.source, input).unwrap_or(false)
    }
}

pub(super) fn embedding_body(note: &crate::notes::CapturedNote) -> String {
    format!(
        "{}\n{}\n{}",
        note.text,
        note.tags.join(" "),
        note.attachments
            .iter()
            .map(|a| a.extracted_text.as_str())
            .collect::<Vec<_>>()
            .join("\n")
    )
}

/// Filter before top-k so a large hidden folder cannot starve the selection.
/// Build the source again rather than trusting cached titles, roles or routes.
pub(crate) fn material_hit(
    root: &Path,
    profiles: &FeatureResolver,
    scope: &Value,
    raw: Value,
) -> Option<Value> {
    let hit: Source = serde_json::from_value(raw).ok()?;
    let kind = hit.kind.as_str();
    if !matches!(kind, "note" | "meeting" | "transcript" | "summary")
        || hit.excerpt.trim().is_empty()
        || scope["kinds"]
            .as_array()
            .is_some_and(|kinds| !kinds.iter().any(|k| k == kind))
    {
        return None;
    }
    let route = if kind == "note" {
        json!({"noteID":hit.note_id.as_deref()?})
    } else {
        json!({"meetingID":hit.meeting_id.as_deref()?})
    };
    if !profiles.in_scope(&route, scope) {
        return None;
    }
    let f = profiles.features_for(&route).ok()?;
    if !f.semantic_search || !answer_source_enabled(&f, kind, true) {
        return None;
    }
    let checked = if kind == "note" {
        let id = hit.note_id.as_deref()?;
        let note = profiles.workspace().notes.iter().find(|n| n.id == id)?;
        if note.kind != "note"
            || note.trashed_at.is_some()
            || note_fingerprint(note) != hit.source_fingerprint
            || !embedding_body(note).contains(&hit.excerpt)
        {
            return None;
        }
        let title = if note.title.is_empty() {
            short(note.text.lines().next().unwrap_or("Заметка"), 160)
        } else {
            note.title.clone()
        };
        let mut s = source(kind, id, &title, &hit.excerpt, hit.source_fingerprint);
        s.note_id = Some(id.into());
        s.meeting_id = note.meeting_id.clone();
        s
    } else {
        meeting_hit(root, &hit)?
    };
    (checked.id == hit.id).then(|| json!(checked))
}

fn meeting_hit(root: &Path, hit: &Source) -> Option<Source> {
    let id = hit.meeting_id.as_deref()?;
    let dir = meeting_source_directory(root, id).ok()?;
    let meta = safe_json(&dir.join("meta.json"), 1_048_576).ok()?;
    if meta["id"] != id
        || meta["libraryKind"] == "cards"
        || !matches!(meta["status"].as_str(), Some("ready" | "transcribed"))
        || format!(
            "{:x}",
            Sha256::digest(crate::search::source_stamp(&dir).as_bytes())
        ) != hit.source_fingerprint
    {
        return None;
    }
    let title = meta["title"].as_str()?;
    let mut segment = None;
    let mut item = None;
    let mut unknown = false;
    let mut start = None;
    let key = match hit.kind.as_str() {
        "meeting" if title.contains(&hit.excerpt) => format!("{id}:title"),
        "transcript" => {
            let sid = hit.segment_id?;
            let data = safe_json(&dir.join("transcript.json"), 64 * 1_048_576).ok()?;
            let mut rows = data["segments"]
                .as_array()?
                .iter()
                .filter(|row| row["id"] == sid);
            let row = rows.next()?;
            let time = row["start"].as_f64()?;
            if rows.next().is_some()
                || !row["text"].as_str()?.contains(&hit.excerpt)
                || time < 0.0
                || row["end"].as_f64()? < time
            {
                return None;
            }
            segment = Some(sid);
            start = Some(time);
            format!("{id}:segment-{sid}")
        }
        "summary" => {
            let state = derived_state(root, id).ok()?;
            unknown = state.dependency_unknown;
            let data = safe_json(&dir.join("summary.json"), 8 * 1_048_576).ok()?;
            if let Some(index) = hit.item_index {
                let row = &data["items"][index];
                if !state.items.contains(&index) || !row["text"].as_str()?.contains(&hit.excerpt) {
                    return None;
                }
                item = Some(index);
                segment = Some(row["segmentIDs"][0].as_u64()?);
                format!("{id}:item-{index}")
            } else if state.overview_current && data["overview"].as_str()?.contains(&hit.excerpt) {
                format!("{id}:overview")
            } else {
                return None;
            }
        }
        _ => return None,
    };
    let mut s = source(
        &hit.kind,
        &key,
        title,
        &hit.excerpt,
        hit.source_fingerprint.clone(),
    );
    s.meeting_id = Some(id.into());
    s.segment_id = segment;
    s.start = start;
    s.item_index = item;
    s.dependency_unknown = unknown;
    Some(s)
}
