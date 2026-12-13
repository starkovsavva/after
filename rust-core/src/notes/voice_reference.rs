//! An explicit series reference points at a labeled transcript, never at
//! arbitrary media. Every use, including acceptance, checks current scope.
use super::{
    bumped, directory, load, lock, persist, read_transcript, valid_id, valid_voice_speaker,
};
use crate::domain::workspace::{MeetingContext, NotesWorkspace, VoiceReference};
use crate::domain::workspace_validation::{lowercase_sha256, INVALID_VOICE, SERIES_CONFLICT};
use crate::{platform_fs, storage};
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::File;
use std::path::{Path, PathBuf};
use unicode_normalization::UnicodeNormalization;

const MISSING: &str = "Сначала выберите образец голоса для серии.";
const SCOPE: &str = "Для сравнения нужны разные встречи одной серии в одной папке.";
const LABEL: &str = "Сохраните имя собеседника и заново выберите его голос.";
const SOURCE: &str = "Запись или расшифровка изменилась. Выберите голос заново.";
const NO_SPEECH: &str = "Нет подходящих реплик для сравнения голосов.";
const STALE: &str = "Сравнение устарело. Сравните голоса заново.";
const META_LIMIT: usize = 1_048_576;

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "kebab-case", deny_unknown_fields)]
enum Request {
    VoiceReferencePrepare {
        #[serde(rename = "meetingID")]
        meeting_id: String,
    },
    VoiceReferenceSave {
        #[serde(rename = "seriesID")]
        series_id: String,
        #[serde(rename = "seriesRevision")]
        series_revision: u64,
        #[serde(rename = "meetingID")]
        meeting_id: String,
        #[serde(rename = "contextRevision")]
        context_revision: u64,
        speaker: String,
        name: String,
        #[serde(rename = "transcriptSHA256")]
        transcript_sha256: String,
    },
    VoiceReferenceClear {
        #[serde(rename = "seriesID")]
        series_id: String,
        #[serde(rename = "seriesRevision")]
        series_revision: u64,
    },
    VoiceComparisonResolve {
        #[serde(rename = "meetingID")]
        meeting_id: String,
    },
    VoiceComparisonAccept {
        #[serde(rename = "meetingID")]
        meeting_id: String,
        speaker: String,
        comparison: Comparison,
    },
}

#[derive(Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Comparison {
    #[serde(rename = "seriesID")]
    series_id: String,
    #[serde(rename = "seriesRevision")]
    series_revision: u64,
    #[serde(rename = "folderID", default, skip_serializing_if = "Option::is_none")]
    folder_id: Option<String>,
    #[serde(rename = "referenceID")]
    reference_id: String,
    #[serde(rename = "referenceSpeaker")]
    reference_speaker: String,
    #[serde(rename = "referenceSHA256")]
    reference_sha256: String,
    #[serde(rename = "targetID")]
    target_id: String,
    #[serde(rename = "targetSHA256")]
    target_sha256: String,
    name: String,
}

struct Enrollment {
    meeting_id: String,
    context_revision: u64,
    speaker: String,
    name: String,
    transcript_sha256: String,
}

fn context<'a>(data: &'a NotesWorkspace, meeting_id: &str) -> Result<&'a MeetingContext> {
    data.contexts
        .iter()
        .find(|c| c.meeting_id == meeting_id)
        .context(SCOPE)
}

fn lock_meeting(root: &Path, id: &str) -> Result<(PathBuf, File)> {
    ensure!(root.is_absolute() && valid_id(id), INVALID_VOICE);
    // Do not create a replacement library while examining a missing source.
    let _library = platform_fs::pin_directory(&root.join("meetings")).context(SOURCE)?;
    let path = storage::meeting_directory(root, id).context(SOURCE)?;
    platform_fs::ordinary_single_file(&path.join(".posle-storage.lock")).context(SOURCE)?;
    let guard = storage::meeting_lock(&path).context(SOURCE)?;
    Ok((path, guard))
}

fn usable_segment(segment: &Value) -> Option<&str> {
    let speaker = segment["speaker"].as_str()?;
    let start = segment["start"].as_f64()?;
    let end = segment["end"].as_f64()?;
    (valid_voice_speaker(speaker)
        && start >= 0.0
        && end > start
        && !segment["text"].as_str()?.trim().is_empty()
        && ["overlap", "timingApproximate", "_approximateTiming"]
            .iter()
            .all(|key| segment.get(*key).is_none_or(|value| value == false)))
    .then_some(speaker)
}

struct Speech {
    meta: Value,
    sha256: String,
    speakers: HashSet<String>,
}

impl Speech {
    // Caller holds this meeting's storage lock. Read each transcript only
    // once, hash the bytes before parsing, and discard all transcript text.
    fn read(path: &Path, id: &str) -> Result<Self> {
        for file in ["meta.json", "transcript.json"] {
            ensure!(
                platform_fs::ordinary_single_file(&path.join(file)).context(SOURCE)?,
                SOURCE
            );
        }
        let meta = storage::regular_json_limited(&path.join("meta.json"), META_LIMIT as u64)
            .context(SOURCE)?;
        storage::compatible_meta(meta.clone(), id).context(SOURCE)?;
        ensure!(
            !matches!(meta["status"].as_str(), Some("recording" | "processing")),
            SOURCE
        );
        let (transcript, sha256) = read_transcript(path).context(SOURCE)?;
        let speakers = transcript["segments"]
            .as_array()
            .context(NO_SPEECH)?
            .iter()
            .filter_map(usable_segment)
            .map(str::to_owned)
            .collect();
        Ok(Self {
            meta,
            sha256,
            speakers,
        })
    }

    fn label(&self, speaker: &str) -> Result<&str> {
        ensure!(self.speakers.contains(speaker), NO_SPEECH);
        let name = self.meta["speakerNames"][speaker].as_str().context(LABEL)?;
        ensure!(
            !name.is_empty()
                && name == name.trim()
                && name.len() <= 512
                && !name.chars().any(char::is_control),
            LABEL
        );
        Ok(name)
    }

    fn unlabeled(&self, speaker: &str) -> bool {
        self.speakers.contains(speaker)
            && self.meta["speakerNames"]
                .get(speaker)
                .is_none_or(|name| name == "")
    }
}

fn update_reference(
    root: &Path,
    series_id: &str,
    revision: u64,
    edit: Option<Enrollment>,
) -> Result<Value> {
    let dir = directory(root)?;
    let _workspace = lock(&dir)?;
    let mut data = load(&dir)?;
    let index = data
        .meeting_series
        .iter()
        .position(|s| s.id == series_id && s.revision == revision)
        .context(SERIES_CONFLICT)?;
    // Keep the source locked through the workspace commit. Clearing never
    // needs to reopen an unavailable, deleted or reassigned meeting.
    let _source_guard;
    let reference = if let Some(edit) = edit {
        ensure!(
            data.meeting_series[index].voice_reference.is_none(),
            SERIES_CONFLICT
        );
        ensure!(
            valid_voice_speaker(&edit.speaker) && lowercase_sha256(&edit.transcript_sha256),
            INVALID_VOICE
        );
        let source = context(&data, &edit.meeting_id)?;
        ensure!(
            source.revision == edit.context_revision,
            "Контекст уже изменён. Обновите данные."
        );
        ensure!(source.series_id.as_deref() == Some(series_id), SCOPE);
        let (path, guard) = lock_meeting(root, &edit.meeting_id)?;
        _source_guard = guard;
        let speech = Speech::read(&path, &edit.meeting_id)?;
        ensure!(speech.sha256 == edit.transcript_sha256, SOURCE);
        let name = speech.label(&edit.speaker)?;
        ensure!(name == edit.name, LABEL);
        Some(VoiceReference {
            meeting_id: edit.meeting_id,
            speaker: edit.speaker,
            folder_id: source.folder_id.clone(),
            transcript_sha256: speech.sha256,
            name_sha256: format!("{:x}", Sha256::digest(edit.name.as_bytes())),
        })
    } else {
        ensure!(
            data.meeting_series[index].voice_reference.is_some(),
            MISSING
        );
        None
    };
    let series = &mut data.meeting_series[index];
    series.voice_reference = reference;
    series.revision = bumped(series.revision)?;
    let result = serde_json::to_value(series)?;
    persist(&dir, &data)?;
    Ok(result)
}

/// Check the model's candidate and the full plan in one locked snapshot.
/// A real but already labeled candidate is a non-match, not an instruction
/// to fall through to a different, lower-scoring voice.
pub fn voice_comparison_for_speaker(
    root: &Path,
    meeting_id: &str,
    speaker: &str,
) -> Result<(Value, bool)> {
    with_comparison(root, meeting_id, |comparison, current, _| {
        ensure!(current.speakers.contains(speaker), STALE);
        Ok((
            serde_json::to_value(comparison)?,
            current.unlabeled(speaker),
        ))
    })
}

pub fn voice_comparison(root: &Path, meeting_id: &str) -> Result<Value> {
    with_comparison(root, meeting_id, |comparison, _, _| {
        Ok(serde_json::to_value(comparison)?)
    })
}

fn normalized_name(name: &str) -> String {
    name.trim().to_lowercase().nfc().collect()
}

fn with_comparison<T>(
    root: &Path,
    meeting_id: &str,
    action: impl FnOnce(Comparison, Speech, &Path) -> Result<T>,
) -> Result<T> {
    ensure!(valid_id(meeting_id), INVALID_VOICE);
    let dir = directory(root)?;
    let _workspace = lock(&dir)?;
    let data = load(&dir)?;
    let target = context(&data, meeting_id)?;
    let series_id = target.series_id.as_deref().context(MISSING)?;
    let series = data
        .meeting_series
        .iter()
        .find(|s| s.id == series_id)
        .context(MISSING)?;
    let reference = series.voice_reference.as_ref().context(MISSING)?;
    let reference_id = reference.meeting_id.as_str();
    let source = context(&data, reference_id)?;
    ensure!(
        !reference_id.eq_ignore_ascii_case(meeting_id)
            && source.series_id == target.series_id
            && source.folder_id == reference.folder_id
            && target.folder_id == reference.folder_id,
        SCOPE
    );

    // All participating writers lock workspace first. Order the two meeting
    // locks by ID and hold them until the optional metadata write is complete.
    let ((source_path, _source_guard), (target_path, _target_guard)) = if reference_id < meeting_id
    {
        (
            lock_meeting(root, reference_id)?,
            lock_meeting(root, meeting_id)?,
        )
    } else {
        let target = lock_meeting(root, meeting_id)?;
        (lock_meeting(root, reference_id)?, target)
    };
    let origin = Speech::read(&source_path, reference_id)?;
    ensure!(origin.sha256 == reference.transcript_sha256, SOURCE);
    let name = origin.label(&reference.speaker)?.to_owned();
    ensure!(
        format!("{:x}", Sha256::digest(name.as_bytes())) == reference.name_sha256,
        LABEL
    );
    let current = Speech::read(&target_path, meeting_id)?;
    let normalized = normalized_name(&name);
    if let Some(names) = current.meta["speakerNames"].as_object() {
        ensure!(
            !names
                .values()
                .filter_map(Value::as_str)
                .any(|existing| normalized_name(existing) == normalized),
            STALE
        );
    }
    ensure!(
        current.speakers.iter().any(|key| current.unlabeled(key)),
        NO_SPEECH
    );
    let comparison = Comparison {
        series_id: series.id.clone(),
        series_revision: series.revision,
        folder_id: reference.folder_id.clone(),
        reference_id: reference.meeting_id.clone(),
        reference_speaker: reference.speaker.clone(),
        reference_sha256: origin.sha256,
        target_id: meeting_id.into(),
        target_sha256: current.sha256.clone(),
        name,
    };
    action(comparison, current, &target_path)
}

fn accept_comparison(
    root: &Path,
    meeting_id: &str,
    speaker: &str,
    expected: Comparison,
) -> Result<Value> {
    ensure!(
        valid_voice_speaker(speaker) && expected.target_id == meeting_id,
        STALE
    );
    with_comparison(root, meeting_id, |comparison, mut current, target_path| {
        ensure!(expected == comparison && current.unlabeled(speaker), STALE);
        current.meta["speakerNames"][speaker] = json!(comparison.name);
        // atomic_json adds a trailing newline. A successful write must still
        // fit the metadata reader's limit on the next launch.
        ensure!(
            serde_json::to_vec_pretty(&current.meta)?.len() < META_LIMIT,
            "Не удалось сохранить имя собеседника."
        );
        let result = storage::compatible_meta(current.meta.clone(), meeting_id).context(SOURCE)?;
        storage::atomic_json(&target_path.join("meta.json"), &current.meta).context(SOURCE)?;
        Ok(result)
    })
}

pub(super) fn dispatch(root: &Path, value: &Value) -> Result<Value> {
    let mut args = value.clone();
    args.as_object_mut().context(INVALID_VOICE)?.remove("root");
    let request: Request =
        serde_json::from_value(args).map_err(|_| anyhow::anyhow!(INVALID_VOICE))?;
    match request {
        Request::VoiceReferencePrepare { meeting_id } => {
            let (path, _guard) = lock_meeting(root, &meeting_id)?;
            let source = Speech::read(&path, &meeting_id)?;
            Ok(json!({"transcriptSHA256": source.sha256}))
        }
        Request::VoiceReferenceSave {
            series_id,
            series_revision,
            meeting_id,
            context_revision,
            speaker,
            name,
            transcript_sha256,
        } => update_reference(
            root,
            &series_id,
            series_revision,
            Some(Enrollment {
                meeting_id,
                context_revision,
                speaker,
                name,
                transcript_sha256,
            }),
        ),
        Request::VoiceReferenceClear {
            series_id,
            series_revision,
        } => update_reference(root, &series_id, series_revision, None),
        Request::VoiceComparisonResolve { meeting_id } => voice_comparison(root, &meeting_id),
        Request::VoiceComparisonAccept {
            meeting_id,
            speaker,
            comparison,
        } => accept_comparison(root, &meeting_id, &speaker, comparison),
    }
}

#[cfg(all(test, unix))]
mod tests;
