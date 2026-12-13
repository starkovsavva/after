//! A series and an individual override share one workspace transaction.
//! Only speaker count is inherited. Project/person are editable snapshots.
use super::{bumped, directory, ensure_meeting, load, lock, persist, valid_id};
use crate::domain::workspace::{MeetingContext, MeetingSeries, NotesWorkspace};
use crate::domain::workspace_validation::{
    COUNT_ERROR, INVALID_CALENDAR_LINK, INVALID_PLAN, INVALID_VOICE, SERIES_CONFLICT,
};
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::Path;

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "kebab-case", deny_unknown_fields)]
enum Request {
    SpeakerPlanResolve {
        #[serde(rename = "meetingID")]
        meeting_id: String,
    },
    SpeakerPlanSave(PlanEdit),
    SeriesSave {
        series: MeetingSeries,
        #[serde(default, rename = "clearCalendarKey")]
        clear_calendar_key: bool,
    },
    SeriesDelete {
        id: String,
        revision: u64,
    },
}

// Reject misspelled optional fields: omission explicitly clears an override.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct PlanEdit {
    #[serde(rename = "meetingID")]
    meeting_id: String,
    revision: u64,
    #[serde(rename = "seriesID")]
    series_id: Option<String>,
    series_revision: Option<u64>,
    speaker_count: Option<u8>,
    save_series: Option<MeetingSeries>,
}

#[derive(Serialize)]
struct Plan {
    context: MeetingContext,
    #[serde(skip_serializing_if = "Option::is_none")]
    series: Option<MeetingSeries>,
}

fn resolve(data: &NotesWorkspace, meeting_id: &str) -> Plan {
    let context = data
        .contexts
        .iter()
        .find(|c| c.meeting_id == meeting_id)
        .cloned()
        .unwrap_or_else(|| MeetingContext {
            meeting_id: meeting_id.into(),
            ..Default::default()
        });
    let series = context
        .series_id
        .as_ref()
        .and_then(|id| data.meeting_series.iter().find(|s| &s.id == id).cloned());
    Plan { context, series }
}

fn save_series(
    data: &mut NotesWorkspace,
    mut series: MeetingSeries,
    clear_calendar_key: bool,
) -> Result<MeetingSeries> {
    ensure!(
        !clear_calendar_key || (series.revision != 0 && series.calendar_key.is_none()),
        INVALID_CALENDAR_LINK
    );
    series.id.make_ascii_lowercase();
    series.name = series.name.trim().into();
    series.project = series.project.trim().into();
    series.person = series.person.trim().into();
    if let Some(old) = data.meeting_series.iter_mut().find(|s| s.id == series.id) {
        ensure!(old.revision == series.revision, SERIES_CONFLICT);
        // A generic series edit can echo the pointer or omit it. Enrollment
        // and removal require their own commands and fresh authorization.
        ensure!(
            series.voice_reference.is_none() || series.voice_reference == old.voice_reference,
            INVALID_VOICE
        );
        series.voice_reference.clone_from(&old.voice_reference);
        // Editors predating calendar links omit the key on every save.
        if !clear_calendar_key && series.calendar_key.is_none() {
            series.calendar_key.clone_from(&old.calendar_key);
        }
        series.revision = bumped(series.revision)?;
        *old = series.clone();
    } else {
        ensure!(series.revision == 0, SERIES_CONFLICT);
        ensure!(series.voice_reference.is_none(), INVALID_VOICE);
        series.revision = 1;
        data.meeting_series.push(series.clone());
    }
    Ok(series)
}

fn save_plan(data: &mut NotesWorkspace, edit: PlanEdit) -> Result<Plan> {
    let Plan {
        mut context,
        series: previous,
    } = resolve(data, &edit.meeting_id);
    ensure!(
        context.revision == edit.revision,
        "Контекст уже изменён. Обновите данные."
    );
    let id = edit.series_id.map(|id| id.to_ascii_lowercase());
    let refresh_labels = id != context.series_id || edit.save_series.is_some();
    let series = match (&id, edit.save_series) {
        (None, None) => {
            ensure!(edit.series_revision.is_none(), INVALID_PLAN);
            None
        }
        (Some(id), None) => Some(
            data.meeting_series
                .iter()
                .find(|s| &s.id == id && Some(s.revision) == edit.series_revision)
                .context(SERIES_CONFLICT)?
                .clone(),
        ),
        (Some(id), Some(draft)) => {
            ensure!(draft.id.eq_ignore_ascii_case(id), INVALID_PLAN);
            ensure!(
                edit.series_revision == Some(draft.revision)
                    || (draft.revision == 0 && edit.series_revision.is_none()),
                SERIES_CONFLICT
            );
            Some(save_series(data, draft, false)?)
        }
        (None, Some(_)) => anyhow::bail!(INVALID_PLAN),
    };
    if let Some(next) = series.as_ref().filter(|_| refresh_labels) {
        if context.project.trim().is_empty()
            || previous
                .as_ref()
                .is_some_and(|s| s.project == context.project)
        {
            context.project.clone_from(&next.project);
        }
        if context.person.trim().is_empty()
            || previous
                .as_ref()
                .is_some_and(|s| s.person == context.person)
        {
            context.person.clone_from(&next.person);
        }
    }
    context.series_id = id;
    context.speaker_count = edit.speaker_count;
    context.revision = bumped(context.revision)?;
    if let Some(old) = data
        .contexts
        .iter_mut()
        .find(|c| c.meeting_id == edit.meeting_id)
    {
        *old = context.clone();
    } else {
        data.contexts.push(context.clone());
    }
    Ok(Plan { context, series })
}

fn delete_series(data: &mut NotesWorkspace, id: &str, revision: u64) -> Result<usize> {
    let index = data
        .meeting_series
        .iter()
        .position(|s| s.id.eq_ignore_ascii_case(id) && s.revision == revision)
        .context(SERIES_CONFLICT)?;
    let series = data.meeting_series.remove(index);
    let mut unlinked = 0;
    for context in &mut data.contexts {
        if context.series_id.as_ref() == Some(&series.id) {
            context.series_id = None;
            // Keep explicit auto (0) and one-off guests. Freeze inherited
            // counts even on meetings whose files are temporarily unavailable.
            context.speaker_count.get_or_insert(series.speaker_count);
            context.revision = bumped(context.revision)?;
            unlinked += 1;
        }
    }
    Ok(unlinked)
}

pub(super) fn dispatch(root: &Path, value: &Value) -> Result<Value> {
    for count in [
        &value["speakerCount"],
        &value["series"]["speakerCount"],
        &value["saveSeries"]["speakerCount"],
    ] {
        ensure!(
            count.is_null() || count.as_u64().is_some_and(|n| n <= 100),
            COUNT_ERROR
        );
    }
    let mut args = value.clone();
    args.as_object_mut().context(INVALID_PLAN)?.remove("root");
    let request: Request =
        serde_json::from_value(args).map_err(|_| anyhow::anyhow!(INVALID_PLAN))?;
    if let Request::SpeakerPlanResolve { meeting_id } = request {
        ensure!(valid_id(&meeting_id), "Некорректный ID встречи");
        let data = crate::folders::workspace_snapshot(root)?;
        return Ok(serde_json::to_value(resolve(&data, &meeting_id))?);
    }

    let dir = directory(root)?;
    let _guard = lock(&dir)?;
    let mut data = load(&dir)?;
    let response = match request {
        Request::SpeakerPlanSave(edit) => {
            ensure!(valid_id(&edit.meeting_id), "Некорректный ID встречи");
            ensure_meeting(root, Some(&edit.meeting_id))?;
            serde_json::to_value(save_plan(&mut data, edit)?)?
        }
        Request::SeriesSave {
            series,
            clear_calendar_key,
        } => serde_json::to_value(save_series(&mut data, series, clear_calendar_key)?)?,
        Request::SeriesDelete { id, revision } => {
            let count = delete_series(&mut data, &id, revision)?;
            json!({"deleted": true, "unlinkedMeetings": count})
        }
        Request::SpeakerPlanResolve { .. } => unreachable!(),
    };
    persist(&dir, &data)?;
    Ok(response)
}

#[cfg(all(test, unix))]
mod tests;
