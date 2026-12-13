//! Version 3 splits the canonical notes array into ordered records. The
//! fingerprint is still SHA-256 of the exact logical JSON, including unknown
//! fields. Version 2 was used by an incompatible development build.
use super::*;

const LEGACY: i64 = 1;
const SCHEMA: &str = "CREATE TABLE workspace_note_rows(
    position INTEGER PRIMARY KEY CHECK(position>=0),
    note_id TEXT NOT NULL UNIQUE, payload TEXT NOT NULL)";

pub(super) fn check_version(connection: &Connection) -> Result<i64> {
    let version: i64 = connection.pragma_query_value(None, "user_version", |r| r.get(0))?;
    ensure!(
        matches!(version, LEGACY | WORKSPACE_VERSION),
        "Неподдерживаемая версия базы заметок. Обновите приложение."
    );
    Ok(version)
}

pub(super) fn create(tx: &Transaction<'_>) -> Result<()> {
    tx.execute_batch(SCHEMA)?;
    tx.pragma_update(None, "user_version", WORKSPACE_VERSION)?;
    Ok(())
}

// All writers and first-use readers hold the workspace lock. Back up the
// committed v1 database (including WAL and KB tables) before the DDL transaction.
pub(super) fn migrate(db: &mut Connection, dir: &Path) -> Result<()> {
    let original = read_snapshot(db)?;
    let backup = if let Some(snapshot) = &original {
        let name = format!(
            "workspace-before-rows-{}-{}.sqlite",
            snapshot.revision, snapshot.fingerprint
        );
        let folder = fs::canonicalize(dir)?;
        let path = folder.join(&name);
        // A failed DDL transaction can be retried. Only reuse a complete,
        // verified backup of the exact same revision; never overwrite it.
        if !ordinary(&path)? {
            let temp = folder.join(format!(".rows-{}.sqlite", uuid::Uuid::new_v4()));
            knowledge::sqlite_backup(db, &temp)?;
            knowledge::check_backup(&temp, snapshot.revision, &snapshot.fingerprint)?;
            fs::rename(&temp, &path)?;
            sync_parent(&path);
        }
        knowledge::check_backup(&path, snapshot.revision, &snapshot.fingerprint)?;
        Some(name)
    } else {
        ensure!(
            !ordinary(&dir.join(MARKER))?
                && !db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM workspace_metadata WHERE key='legacyImported')",
                    [],
                    |r| r.get::<_, bool>(0)
                )?,
            "В базе отсутствует основное состояние заметок. Восстановите резервную копию."
        );
        None
    };
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    ensure!(
        check_version(&tx)? == LEGACY,
        "Версия базы изменилась во время переноса"
    );
    let current = read_snapshot(&tx)?;
    let stamp = |s: &WorkspaceSnapshot| (s.revision, s.fingerprint.clone());
    ensure!(
        current.as_ref().map(stamp) == original.as_ref().map(stamp),
        "Библиотека изменилась во время переноса. Повторите действие."
    );
    create(&tx)?;
    if let (Some(old), Some(name)) = (original, backup) {
        let header = store(&tx, None, &old.value)?;
        ensure!(tx.execute("UPDATE workspace_state SET payload=?1 WHERE singleton=1 AND revision=?2 AND fingerprint=?3",
            params![header,old.revision as i64,old.fingerprint])? == 1, "Библиотека изменилась");
        tx.execute(
            "INSERT INTO workspace_metadata(key,value) VALUES('preRowsBackup',?1)",
            [name],
        )?;
        let check = read_snapshot(&tx)?.context("После переноса отсутствуют заметки")?;
        ensure!(
            check.value == old.value
                && check.fingerprint == old.fingerprint
                && check.revision == old.revision,
            "Проверка миграции заметок не прошла. Старая база сохранена."
        );
    }
    tx.commit()?;
    Ok(())
}

fn items(value: &Value) -> &[Value] {
    value["notes"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default()
}

// Reordering moves rows only when the order actually changed. Delete displaced
// keys first so a swap cannot collide with the UNIQUE constraint.
pub(super) fn store(
    tx: &Transaction<'_>,
    previous: Option<&Value>,
    value: &Value,
) -> Result<String> {
    let old = previous.map(items).unwrap_or_default();
    let new = items(value);
    let mut delete =
        tx.prepare("DELETE FROM workspace_note_rows WHERE position=?1 AND note_id=?2")?;
    for (pos, item) in old.iter().enumerate() {
        if new.get(pos).is_none_or(|next| next["id"] != item["id"]) {
            ensure!(
                delete.execute(params![pos as i64, item["id"].as_str()])? == 1,
                "Изменился порядок заметок"
            );
        }
    }
    let mut write = tx.prepare("INSERT INTO workspace_note_rows(position,note_id,payload) VALUES(?1,?2,?3)
        ON CONFLICT(position) DO UPDATE SET payload=excluded.payload WHERE note_id=excluded.note_id")?;
    for (pos, note) in new.iter().enumerate() {
        if old.get(pos) != Some(note) {
            ensure!(
                write.execute(params![
                    pos as i64,
                    note["id"].as_str(),
                    serde_json::to_string(note)?
                ])? == 1,
                "Не удалось записать заметку"
            );
        }
    }
    let mut header = serde_json::Map::new();
    for (key, val) in value
        .as_object()
        .context("Некорректный снимок библиотеки")?
    {
        header.insert(
            key.clone(),
            if key == "notes" {
                json!([])
            } else {
                val.clone()
            },
        );
    }
    Ok(serde_json::to_string(&header)?)
}

// Called inside the same read transaction as the workspace_state read.
pub(super) fn hydrate(db: &Connection, header: &mut Value, mut size: u64) -> Result<()> {
    ensure!(
        header
            .get("notes")
            .is_none_or(|v| v.as_array().is_some_and(Vec::is_empty)),
        "Повреждён заголовок библиотеки заметок"
    );
    let mut query =
        db.prepare("SELECT position,note_id,payload FROM workspace_note_rows ORDER BY position")?;
    let mut rows = query.query([])?;
    let mut index = 0i64;
    while let Some(row) = rows.next()? {
        let raw = row.get_ref(2)?.as_str()?;
        size += raw.len() as u64 + u64::from(index != 0);
        ensure!(
            row.get::<_, i64>(0)? == index && size <= MAX_WORKSPACE,
            "Повреждён порядок или размер заметок"
        );
        let note: Value = serde_json::from_str(raw)?;
        ensure!(
            note["id"].as_str() == Some(row.get_ref(1)?.as_str()?),
            "Неверный идентификатор заметки"
        );
        header
            .get_mut("notes")
            .and_then(Value::as_array_mut)
            .context("Отсутствует список заметок")?
            .push(note);
        index += 1;
    }
    Ok(())
}

/// Export only the SQLite workspace to a *new* directory. Never down-migrate
/// the source or overwrite another library. Keep KB tables, receipts and WAL
/// changes via the SQLite backup API, then verify the legacy reconstruction.
pub fn export_workspace_v1(root: &Path, destination: &Path) -> Result<Value> {
    ensure!(
        root.is_absolute() && destination.is_absolute() && !destination.try_exists()?,
        "Для копии укажите новую папку по абсолютному пути"
    );
    let directory = root.join("notes");
    ensure!(
        fs::symlink_metadata(&directory)?.is_dir(),
        "Нет папки заметок"
    );
    let _lock = crate::infrastructure::workspace_files::lock(&directory)?;
    ensure!(
        !ordinary(&directory.join("correction-pending.json"))?,
        "Завершите восстановление правки перед экспортом"
    );
    let live = committed_connection(root)?.context("Нет базы приложения")?;
    ensure!(
        check_version(&live)? == WORKSPACE_VERSION,
        "Ожидалась база с построчным хранением"
    );
    let expected = read_snapshot(&live)?.context("В базе нет заметок")?;
    crate::platform_fs::create_private_directory(destination)?;
    let folder = fs::canonicalize(destination)?;
    let staging = folder.join("workspace.partial.sqlite");
    knowledge::sqlite_backup(&live, &staging)?;
    {
        let mut copy = crate::platform_fs::sqlite_connection(
            &staging,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        copy.execute_batch(
            "PRAGMA trusted_schema=OFF; PRAGMA synchronous=FULL; PRAGMA journal_mode=DELETE;",
        )?;
        let tx = copy.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let copied = read_snapshot(&tx)?.context("Нет данных в копии базы")?;
        ensure!(
            copied.revision == expected.revision && copied.fingerprint == expected.fingerprint,
            "Снимок изменился во время экспорта. Повторите операцию."
        );
        tx.execute(
            "UPDATE workspace_state SET payload=?1 WHERE singleton=1",
            [serde_json::to_string(&copied.value)?],
        )?;
        tx.execute(
            "DELETE FROM workspace_metadata WHERE key='preRowsBackup'",
            [],
        )?;
        tx.execute_batch("DROP TABLE workspace_note_rows")?;
        tx.pragma_update(None, "user_version", LEGACY)?;
        tx.commit()?;
    }
    knowledge::check_backup(&staging, expected.revision, &expected.fingerprint)?;
    // A hard link provides exclusive destination creation, even with competing exporters.
    let output = folder.join(DATABASE);
    fs::hard_link(&staging, &output)?;
    fs::remove_file(staging)?;
    sync_parent(&output);
    Ok(
        json!({"workspaceRevision":expected.revision,"notes":items(&expected.value).len(),"schemaVersion":LEGACY}),
    )
}

use crate::domain::workspace::{CapturedNote, NotesWorkspace};
use std::ops::Range;

/// Keep the legacy aggregate digest without parsing and serializing every
/// unrelated note. Only row bodies are streamed into the compact export.
/// The split is built from top-level keys (nested objects may also have "notes").
fn encoded_workspace(
    tx: &Transaction<'_>,
    header: &Value,
    target: &str,
) -> Result<(Vec<u8>, Option<Range<usize>>)> {
    let mut bytes = vec![b'{'];
    let mut selected = None;
    for (i, (key, value)) in header
        .as_object()
        .context("Не найден заголовок заметок")?
        .iter()
        .enumerate()
    {
        if i != 0 {
            bytes.push(b',');
        }
        serde_json::to_writer(&mut bytes, key)?;
        bytes.push(b':');
        if key != "notes" {
            serde_json::to_writer(&mut bytes, value)?;
            continue;
        }
        ensure!(
            value.as_array().is_some_and(Vec::is_empty),
            "Некорректный заголовок заметок"
        );
        bytes.push(b'[');
        let mut select = tx.prepare(
            "SELECT position,note_id,payload FROM workspace_note_rows ORDER BY position",
        )?;
        let mut rows = select.query([])?;
        let mut ordinal = 0;
        while let Some(row) = rows.next()? {
            let raw = row.get_ref(2)?.as_str()?;
            ensure!(
                row.get::<_, i64>(0)? == ordinal
                    && (bytes.len() + raw.len()) as u64 <= MAX_WORKSPACE,
                "Повреждён порядок или размер заметок"
            );
            if ordinal != 0 {
                bytes.push(b',');
            }
            // The aggregate hash covers row payloads, not the SQL lookup keys.
            // Verify the latter even for rows that are not being edited.
            #[derive(serde::Deserialize)]
            struct Identity<'a> {
                id: &'a str,
            }
            let note_id = row.get_ref(1)?.as_str()?;
            ensure!(
                serde_json::from_str::<Identity>(raw)?.id == note_id,
                "Неверный идентификатор заметки"
            );
            if note_id == target {
                selected = Some(bytes.len()..bytes.len() + raw.len());
            }
            bytes.extend_from_slice(raw.as_bytes());
            ordinal += 1;
        }
        bytes.push(b']');
    }
    bytes.push(b'}');
    ensure!(
        bytes.len() as u64 <= MAX_WORKSPACE,
        "Библиотека заметок слишком большая"
    );
    Ok((bytes, selected))
}

/// Entry from note-save only. Caller owns the notes lock through publication.
/// Changes involving more than one entity use the aggregate transaction.
pub(crate) fn edit_note_locked(
    dir: &Path,
    id: &str,
    edit: impl FnOnce(&mut NotesWorkspace, &CapturedNote) -> Result<Option<CapturedNote>>,
) -> Result<Option<CapturedNote>> {
    crate::infrastructure::corrections::recover_notes_transaction(dir)?;
    if !ordinary(&dir.join(MARKER))? {
        return Ok(None);
    }
    let mut db = open(dir)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let (revision, fingerprint, header): (i64, String, String) = tx.query_row(
        "SELECT revision,fingerprint,payload FROM workspace_state WHERE singleton=1",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    ensure!(
        revision > 0 && revision < i64::MAX && header.len() as u64 <= MAX_WORKSPACE,
        "Некорректная ревизия или размер библиотеки"
    );
    let header: Value = serde_json::from_str(&header)?;
    if header.get("folders").is_none() {
        return Ok(None);
    }
    let mut data = validate(&header)?;
    let (mut bytes, selected) = encoded_workspace(&tx, &header, id)?;
    ensure!(
        format!("{:x}", Sha256::digest(&bytes)) == fingerprint,
        "Не совпадает контрольная сумма заметок. База сохранена."
    );
    let range = selected.context("Заметка уже удалена. Ваш текст остаётся в редакторе.")?;
    let raw: Value = serde_json::from_slice(&bytes[range.clone()])?;
    let old: CapturedNote = serde_json::from_value(raw.clone())?;
    ensure!(old.id == id, "Неверный идентификатор заметки");
    let Some(saved) = edit(&mut data, &old)? else {
        return Ok(None);
    };
    ensure!(
        saved.id == id
            && saved.revision
                == old
                    .revision
                    .checked_add(1)
                    .context("Слишком большая ревизия заметки")?,
        "Изменилась ревизия заметки"
    );
    data.notes.push(saved.clone());
    crate::domain::workspace_validation::validate_workspace(&data)?;
    let value = preserve_unknown(
        &raw,
        &serde_json::to_value(&old)?,
        &serde_json::to_value(&saved)?,
    );
    let payload = serde_json::to_string(&value)?;
    ensure!(
        (bytes.len() - range.len() + payload.len()) as u64 <= MAX_WORKSPACE,
        "Библиотека заметок слишком большая"
    );
    bytes.splice(range, payload.bytes());
    let next_hash = format!("{:x}", Sha256::digest(&bytes));
    let row_hash = format!("{:x}", Sha256::digest(payload.as_bytes()));
    let timestamp = now();
    let next = revision + 1;
    ensure!(
        tx.execute(
            "UPDATE workspace_note_rows SET payload=?1 WHERE note_id=?2",
            params![payload, id]
        )? == 1,
        "Заметка уже удалена"
    );
    ensure!(
        tx.execute(
            "UPDATE workspace_state SET revision=?1,fingerprint=?2,updated_at=?3
        WHERE singleton=1 AND revision=?4 AND fingerprint=?5",
            params![next, next_hash, timestamp, revision, fingerprint]
        )? == 1,
        "Библиотека изменилась. Повторите действие с актуальными данными."
    );
    ensure!(tx.execute("UPDATE workspace_entities SET workspace_revision=?1,entity_revision=?2,fingerprint=?3,updated_at=?4
        WHERE kind='note' AND entity_id=?5 AND deleted=0 AND fingerprint=?6",
        params![next,saved.revision.min(i64::MAX as u64) as i64,row_hash,saved.updated_at,id,hash(&raw)?])? == 1,
        "Не совпадает сохранённая версия заметки");
    let event = json!({"schemaVersion":1,"workspaceRevision":next,
        "changes":[{"kind":"note","id":id,"change":"upsert","fingerprint":row_hash}],"operationIDs":[]});
    tx.execute(
        "INSERT INTO workspace_outbox(event_id,revision,kind,created_at,payload)
        VALUES(?1,?2,'workspace.changed',?3,?4)",
        params![
            uuid::Uuid::new_v4().to_string(),
            next,
            timestamp,
            event.to_string()
        ],
    )?;
    tx.commit()?;
    // Best effort like compatibility_export. Readers use SQLite exclusively.
    let path = dir.join("workspace.json");
    if ordinary(&path).is_ok() {
        #[cfg(unix)]
        let _ = crate::storage::atomic_document(&path, |w| Ok(w.write_all(&bytes)?));
        #[cfg(windows)]
        if let Ok(document) = serde_json::from_slice::<Value>(&bytes) {
            let _ = crate::storage::atomic_json(&path, &document);
        }
    }
    Ok(Some(saved))
}
