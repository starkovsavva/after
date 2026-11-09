//! Versioned canonical tracker journal. Forward fields survive typed edits.
use super::{Journal, MAX_JOURNAL};
use anyhow::{ensure, Context, Result};
use rusqlite::{Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior};
use serde_json::Value;
use std::{fs, fs::OpenOptions, os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt}, path::Path, time::Duration};

const VERSION: i64 = 1;

fn check_version(connection: &Connection) -> Result<i64> {
    let version = connection.pragma_query_value(None, "user_version", |row| row.get::<_, i64>(0))?;
    ensure!((0..=VERSION).contains(&version), "Неподдерживаемая версия журнала синхронизации. Обновите After.");
    Ok(version)
}

pub(super) fn database(root: &Path) -> Result<Connection> {
    let directory = fs::canonicalize(crate::notes::directory(root)?)?;
    let path = directory.join("tracker-sync.sqlite");
    for suffix in ["", "-wal", "-shm", "-journal"] {
        if let Ok(info) = fs::symlink_metadata(directory.join(format!("tracker-sync.sqlite{suffix}"))) {
            ensure!(info.is_file() && !info.file_type().is_symlink() && info.nlink() == 1, "Некорректный журнал синхронизации");
        }
    }
    let file = OpenOptions::new().read(true).write(true).create(true).truncate(false)
        .mode(0o600).custom_flags(libc::O_NOFOLLOW).open(&path)?;
    file.set_permissions(fs::Permissions::from_mode(0o600))?;
    let mut connection = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE | OpenFlags::SQLITE_OPEN_NOFOLLOW)?;
    connection.busy_timeout(Duration::from_secs(5))?;
    let version = check_version(&connection)?;
    connection.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA synchronous=FULL;")?;
    if version == 0 {
        let transaction = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current = check_version(&transaction)?;
        if current == 0 {
            let objects: i64 = transaction.query_row("SELECT count(*) FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%'", [], |row|row.get(0))?;
            let table: bool = transaction.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='tracker_journal')", [], |row|row.get(0))?;
            ensure!(objects == 0 || table, "Не удалось распознать старый журнал синхронизации. Данные сохранены.");
            transaction.execute_batch("CREATE TABLE IF NOT EXISTS tracker_journal(id INTEGER PRIMARY KEY CHECK(id=1), payload TEXT NOT NULL);")?;
            // Validate the old payload before recording a successful upgrade.
            if let Some(payload) = payload(&transaction)? { decode(&payload)?; }
            transaction.pragma_update(None, "user_version", VERSION)?;
        }
        transaction.commit()?;
    }
    Ok(connection)
}

fn payload(connection: &Connection) -> Result<Option<String>> {
    Ok(connection.query_row("SELECT payload FROM tracker_journal WHERE id=1", [], |row|row.get(0)).optional()?)
}

fn decode(text: &str) -> Result<Journal> {
    ensure!(text.len() <= MAX_JOURNAL, "Журнал синхронизации слишком большой");
    serde_json::from_str(text).context("Повреждён журнал синхронизации. Данные сохранены.")
}

pub(super) fn load(connection: &Connection) -> Result<Journal> {
    payload(connection)?.map(|text|decode(&text)).transpose().map(Option::unwrap_or_default)
}

// Every object array in Journal has a stable key. Binding identity is composite;
// positional merging could attach unknown metadata to a different remote task.
fn identity(value: &Value) -> Option<Value> {
    if let Some(id) = value.get("id").and_then(Value::as_str) { return Some(Value::String(id.into())); }
    let object = value.as_object()?;
    ["connection", "scope", "remoteId", "localId"].iter()
        .map(|key|object.get(*key).cloned()).collect::<Option<Vec<_>>>().map(Value::Array)
}

fn compatible(raw: &Value, known: &Value, edited: &Value) -> Value {
    match (raw, known, edited) {
        (Value::Object(raw), Value::Object(known), Value::Object(edited)) => {
            let mut result = edited.clone();
            for (key, old) in raw {
                match (known.get(key), result.get_mut(key)) {
                    (None, None) => { result.insert(key.clone(), old.clone()); }
                    (Some(before), Some(after)) => { *after = compatible(old, before, after); }
                    _ => {}
                }
            }
            Value::Object(result)
        }
        (Value::Array(raw), Value::Array(known), Value::Array(edited)) => Value::Array(edited.iter().map(|item| {
            let index = identity(item).and_then(|id|known.iter().position(|old|identity(old).as_ref()==Some(&id)));
            match index.and_then(|index|Some((raw.get(index)?,known.get(index)?))) {
                Some((raw, known)) => compatible(raw, known, item),
                None => item.clone(),
            }
        }).collect()),
        _ => edited.clone(),
    }
}

pub(super) fn save(connection: &Connection, journal: &Journal) -> Result<()> {
    let transaction = Transaction::new_unchecked(connection, TransactionBehavior::Immediate)?;
    check_version(&transaction)?;
    let edited = serde_json::to_value(journal)?;
    let value = match payload(&transaction)? {
        Some(text) => {
            let known = serde_json::to_value(decode(&text)?)?;
            let raw: Value = serde_json::from_str(&text)?;
            compatible(&raw, &known, &edited)
        }
        None => edited,
    };
    let text = serde_json::to_string(&value)?;
    ensure!(text.len() <= MAX_JOURNAL, "Журнал синхронизации слишком большой");
    transaction.execute("INSERT INTO tracker_journal(id,payload) VALUES(1,?1) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload", [text])?;
    transaction.commit()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn fixture(root: &Path, version: i64, value: &Value) -> std::path::PathBuf {
        let directory = crate::notes::directory(root).unwrap();
        let path = directory.join("tracker-sync.sqlite");
        let connection = Connection::open(&path).unwrap();
        connection.execute_batch("CREATE TABLE tracker_journal(id INTEGER PRIMARY KEY CHECK(id=1), payload TEXT NOT NULL);").unwrap();
        connection.execute("INSERT INTO tracker_journal VALUES(1,?1)", [value.to_string()]).unwrap();
        connection.pragma_update(None, "user_version", version).unwrap();
        path
    }

    #[test]
    fn future_or_negative_schema_is_rejected_before_read_or_configuration_write() {
        for version in [-1, VERSION + 1, 99] {
            let root = tempfile::tempdir().unwrap();
            let path = fixture(root.path(), version, &json!({"futureJournal":{"keep":true}}));
            let before = fs::read(&path).unwrap();
            for (command, input) in [("tracker-state", json!({})), ("tracker-configure", json!({"configuration":{"provider":"google","account":"Fixture","enabled":false}}))] {
                assert!(super::super::request(root.path(), command, &input).is_err());
                assert_eq!(fs::read(&path).unwrap(), before);
            }
        }
    }

    #[test]
    fn legacy_schema_migrates_without_rewriting_the_payload_and_reopens_idempotently() {
        let root = tempfile::tempdir().unwrap();
        let raw = json!({"configurations":[],"futureJournal":{"keep":true}});
        let path = fixture(root.path(), 0, &raw);
        for _ in 0..2 {
            let connection = database(root.path()).unwrap();
            assert_eq!(connection.pragma_query_value(None,"user_version",|row|row.get::<_,i64>(0)).unwrap(), VERSION);
            assert_eq!(payload(&connection).unwrap().unwrap(), raw.to_string());
        }
        assert!(path.is_file());
    }

    #[test]
    fn typed_configuration_edits_preserve_forward_fields_and_deleted_records_stay_deleted() {
        let root = tempfile::tempdir().unwrap();
        let fields = json!({"title":"T","text":"Body","status":"todo","due":"","owner":"","futureField":7});
        let binding = |id:&str|json!({"connection":"a","scope":"scope","remoteId":format!("remote-{id}"),"localId":id,
            "remote":{"id":format!("remote-{id}"),"scope":"scope","revision":"v1","fields":fields,"deleted":false,"url":"https://example.invalid/task","futureRemote":id},
            "local":fields,"futureBinding":id});
        let raw = json!({"configurations":[
            {"id":"a","account":"A","provider":"google","revision":1,"futureConfiguration":"keep-a"},
            {"id":"b","account":"B","provider":"google","revision":1,"futureConfiguration":"keep-b"}],
            "bindings":[binding("one"),binding("two")],"futureJournal":{"keep":true}});
        fixture(root.path(), 0, &raw);
        let connection = database(root.path()).unwrap();
        let mut journal = load(&connection).unwrap();
        journal.configurations.reverse();
        journal.configurations[0].paused = true;
        journal.bindings.reverse();
        journal.bindings[0].local.title = "Updated title".into();
        save(&connection, &journal).unwrap();
        let saved: Value = serde_json::from_str(&payload(&connection).unwrap().unwrap()).unwrap();
        assert_eq!(saved["futureJournal"], raw["futureJournal"]);
        assert_eq!(saved["configurations"][0]["id"],"b");
        assert_eq!(saved["configurations"][0]["futureConfiguration"],"keep-b");
        assert_eq!(saved["bindings"][0]["localId"],"two");
        assert_eq!(saved["bindings"][0]["futureBinding"],"two");
        assert_eq!(saved["bindings"][0]["remote"]["futureRemote"],"two");
        assert_eq!(saved["bindings"][0]["local"]["futureField"],7);
        assert_eq!(saved["bindings"][0]["local"]["title"],"Updated title");
        journal.configurations.retain(|configuration|configuration.id=="b");
        journal.bindings.retain(|binding|binding.local_id=="two");
        save(&connection,&journal).unwrap();
        let saved: Value = serde_json::from_str(&payload(&connection).unwrap().unwrap()).unwrap();
        assert_eq!(saved["configurations"].as_array().unwrap().len(),1);
        assert_eq!(saved["bindings"].as_array().unwrap().len(),1);
        assert_eq!(saved["bindings"][0]["futureBinding"],"two");
    }

    #[test]
    fn malformed_legacy_payload_is_preserved_without_marking_migration_complete() {
        let root = tempfile::tempdir().unwrap();
        let path = fixture(root.path(),0,&json!({"configurations":"broken"}));
        let before = fs::read(&path).unwrap();
        assert!(database(root.path()).is_err());
        assert_eq!(fs::read(&path).unwrap(), before);
    }
}
