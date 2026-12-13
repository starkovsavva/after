use super::*;
use crate::{storage, workspace_repository as repo};
use tempfile::tempdir;

const ID: &str = "ca424f85-5a0e-4ad0-91a6-f17ada7b8b32";
const OTHER: &str = "9054c7a2-1264-4fa9-9db6-1f1363cea727";

fn draft() -> Value {
    json!({"id":ID,"name":"Урок английского","project":"Языки","person":"Alex","speakerCount":2,"revision":0})
}

fn meeting(root: &Path, id: &str) {
    let dir = storage::meeting_directory(root, id).unwrap();
    storage::atomic_json(
        &dir.join("meta.json"),
        &json!({"id":id,"title":"Lesson","speakerNames":{"guest":"Tutor"}}),
    )
    .unwrap();
}

fn send(root: &Path, mut payload: Value) -> Result<Value> {
    payload["root"] = json!(root);
    crate::request(&payload)
}

fn plan(root: &Path, id: &str) -> Value {
    send(
        root,
        json!({"command":"speaker-plan-resolve","meetingID":id}),
    )
    .unwrap()
}

fn link(meeting: &str, revision: u64) -> Value {
    json!({"command":"speaker-plan-save","meetingID":meeting,"revision":revision,"seriesID":ID,"seriesRevision":1})
}

fn create(root: &Path, meeting_id: &str) -> Value {
    let mut payload = link(meeting_id, 0);
    payload["saveSeries"] = draft();
    payload["seriesRevision"] = json!(0);
    send(root, payload).unwrap()
}

#[test]
fn read_only_resolve_and_select_an_existing_series_without_copying_meeting_content() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let empty = plan(root, "lesson");
    assert_eq!(empty["context"]["revision"], 0);
    assert_eq!(empty["context"]["meetingID"], "lesson");
    assert!(empty.get("series").is_none());
    assert!(!root.join("core.sqlite").exists());
    let saved = send(root, json!({"command":"series-save","series":draft()})).unwrap();
    assert_eq!(saved["revision"], 1);
    let list = send(root, json!({"command":"notes-list"})).unwrap();
    assert_eq!(list["contexts"], json!([]));
    assert_eq!(list["meetingSeries"], json!([saved]));
    assert!(send(root, link("lesson", 0)).is_err());

    meeting(root, "lesson");
    let meta = root.join("meetings/lesson/meta.json");
    let original = std::fs::read(&meta).unwrap();
    let linked = send(root, link("lesson", 0)).unwrap();
    assert_eq!(linked["context"]["person"], "Alex");
    assert_eq!(linked["context"]["project"], "Языки");
    assert_eq!(linked["context"]["seriesID"], ID);
    assert!(linked["context"].get("speakerCount").is_none());
    assert_eq!(std::fs::read(&meta).unwrap(), original);
    // Resolve is a committed workspace read, even when media are unavailable.
    std::fs::remove_file(meta).unwrap();
    assert_eq!(plan(root, "lesson"), linked);
    assert_eq!(linked.as_object().unwrap().len(), 2);
}

#[test]
fn guest_and_auto_overrides_survive_series_edit_and_atomic_unlink() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    for id in ["regular", "guest", "auto", "other"] {
        meeting(root, id);
    }
    let mut saved = create(root, "regular")["series"].clone();
    for (id, count) in [("guest", 3), ("auto", 0)] {
        let mut payload = link(id, 0);
        payload["speakerCount"] = json!(count);
        send(root, payload).unwrap();
    }
    let unrelated = send(
        root,
        json!({"command":"speaker-plan-save","meetingID":"other","revision":0,"speakerCount":1}),
    )
    .unwrap();
    let old = plan(root, "regular")["context"].clone();
    saved["speakerCount"] = json!(4);
    saved["person"] = json!("Jamie");
    saved["project"] = json!("Новый курс");
    send(root, json!({"command":"series-save","series":saved})).unwrap();
    assert_eq!(plan(root, "regular")["series"]["speakerCount"], 4);
    assert_eq!(plan(root, "regular")["context"], old);
    assert_eq!(plan(root, "guest")["context"]["speakerCount"], 3);
    assert_eq!(plan(root, "auto")["context"]["speakerCount"], 0);
    std::fs::remove_file(root.join("meetings/guest/meta.json")).unwrap();
    assert!(send(
        root,
        json!({"command":"series-delete","id":ID,"revision":1})
    )
    .is_err());
    let result = send(
        root,
        json!({"command":"series-delete","id":ID,"revision":2}),
    )
    .unwrap();
    assert_eq!(result, json!({"deleted":true,"unlinkedMeetings":3}));
    for (id, count) in [("regular", 4), ("guest", 3), ("auto", 0)] {
        let resolved = plan(root, id);
        assert!(resolved.get("series").is_none());
        let context = &resolved["context"];
        assert!(context.get("seriesID").is_none());
        assert_eq!(context["speakerCount"], count);
        assert_eq!(context["revision"], 2);
        assert_eq!(context["project"], "Языки");
        assert_eq!(context["person"], "Alex");
    }
    assert_eq!(plan(root, "other"), unrelated);
    assert_eq!(
        send(root, json!({"command":"notes-list"})).unwrap()["meetingSeries"],
        json!([])
    );
    assert!(send(root, json!({"command":"series-save","series":draft()})).is_err());
    assert!(send(root, link("regular", 2)).is_err());
}

#[test]
fn legacy_editors_preserve_the_plan_and_only_explicit_binding_refreshes_labels() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    for id in ["current", "history"] {
        meeting(root, id);
    }
    let mut saved = create(root, "current")["series"].clone();
    let historical = send(root, link("history", 0)).unwrap();
    let mut edit = link("current", 1);
    edit["speakerCount"] = json!(3);
    send(root, edit).unwrap();
    let edited = send(root,json!({"command":"context-save","context":{"meetingID":"current","person":"Manual","project":"","templateID":"purchases","revision":2,"seriesID":null,"speakerCount":0}})).unwrap();
    assert_eq!(edited["speakerCount"], 3);
    assert_eq!(edited["seriesID"], ID);
    send(
        root,
        json!({"command":"folder-save","folder":{"id":"study","name":"Study","revision":0}}),
    )
    .unwrap();
    send(root,json!({"command":"folder-assign-meeting","meetingID":"current","folderID":"study","revision":3})).unwrap();
    assert_eq!(plan(root, "current")["context"]["speakerCount"], 3);
    let inherited = send(root, link("current", 4)).unwrap();
    assert!(inherited["context"].get("speakerCount").is_none());
    assert_eq!(inherited["context"]["project"], "");
    saved["project"] = json!("Новый курс");
    saved["person"] = json!("Jamie");
    let mut change = link("current", 5);
    change["saveSeries"] = saved;
    let changed = send(root, change).unwrap();
    assert_eq!(changed["series"]["revision"], 2);
    assert_eq!(changed["context"]["person"], "Manual");
    assert_eq!(changed["context"]["project"], "Новый курс");
    assert_eq!(plan(root, "history")["context"], historical["context"]);

    let mut other = draft();
    other["id"] = json!(OTHER);
    other["name"] = json!("French");
    other["project"] = json!("Французский");
    let switched = send(root,json!({"command":"speaker-plan-save","meetingID":"current","revision":6,"seriesID":OTHER,"saveSeries":other,"speakerCount":100})).unwrap();
    assert_eq!(switched["context"]["project"], "Французский");
    assert_eq!(switched["context"]["person"], "Manual");
    assert_eq!(switched["context"]["speakerCount"], 100);
    let reset = send(
        root,
        json!({"command":"speaker-plan-save","meetingID":"current","revision":7}),
    )
    .unwrap();
    let context = &reset["context"];
    assert_eq!(context["templateID"], "purchases");
    assert_eq!(context["folderID"], "study");
    assert_eq!(context["project"], "Французский");
    assert!(context.get("speakerCount").is_none() && context.get("seriesID").is_none());
    assert_eq!(plan(root, "current"), reset);
}

#[test]
fn rejects_stale_contexts_series_and_invalid_inputs_without_partial_saves() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    meeting(root, "one");
    let mut series = create(root, "one")["series"].clone();
    let original = repo::snapshot(root).unwrap();
    series["speakerCount"] = json!(5);
    let mut stale_context = link("one", 0);
    stale_context["saveSeries"] = series.clone();
    assert!(send(root, stale_context)
        .unwrap_err()
        .to_string()
        .contains("Контекст"));
    for (field, invalid) in [
        ("seriesID", json!(OTHER)),
        ("seriesRevision", json!(2)),
        ("seriesRevision", Value::Null),
        ("revision", json!("1")),
        ("speakerCount", json!(true)),
        ("speakerCount", json!(-1)),
        ("speakerCount", json!(1.5)),
        ("speakerCount", json!(101)),
        ("seriesId", json!(ID)),
    ] {
        let mut bad = link("one", 1);
        bad[field] = invalid;
        assert!(send(root, bad).is_err(), "{field}");
    }
    for (field, invalid) in [
        ("id", json!(OTHER)),
        ("revision", json!(0)),
        ("speakerCount", json!(101)),
        ("name", json!("  ")),
        ("project", json!("ы".repeat(257))),
        ("person", json!("abc\0def")),
    ] {
        let mut bad = link("one", 1);
        bad["saveSeries"] = series.clone();
        bad["saveSeries"][field] = invalid;
        assert!(send(root, bad).is_err(), "{field}");
    }
    for id in ["bad-id", "00000000-0000-0000-0000-000000000000"] {
        let mut invalid = draft();
        invalid["id"] = json!(id);
        invalid["name"] = json!("Another");
        assert!(send(root, json!({"command":"series-save","series":invalid})).is_err());
    }
    let mut duplicate = draft();
    duplicate["id"] = json!(OTHER);
    duplicate["name"] = json!("   УРОК   Английского   ");
    assert_eq!(
        send(root, json!({"command":"series-save","series":duplicate}))
            .unwrap_err()
            .to_string(),
        "Серия с таким названием уже есть."
    );
    assert_eq!(repo::snapshot(root).unwrap().revision, original.revision);

    // Independent window edits the series without changing the meeting.
    send(root, json!({"command":"series-save","series":series})).unwrap();
    let before = repo::snapshot(root).unwrap();
    assert!(send(root, link("one", 1)).is_err());
    let mut stale = link("one", 1);
    stale["saveSeries"] = series.clone();
    assert!(send(root, stale).is_err());
    assert!(send(root, json!({"command":"series-save","series":series})).is_err());
    assert_eq!(
        repo::snapshot(root).unwrap().fingerprint,
        before.fingerprint
    );
}

#[test]
fn unknown_fields_survive_label_edits_guest_overrides_and_unlink() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    meeting(root, "one");
    let mut series = create(root, "one")["series"].clone();
    let mut raw = repo::snapshot(root).unwrap();
    raw.value["contexts"][0]["futureField"] = json!({"a":1});
    raw.value["meetingSeries"][0]["futureSeries"] = json!(["x", "y"]);
    repo::compare_and_save(root, raw.revision, &raw.value).unwrap();
    series["person"] = json!("Sam");
    let mut edit = link("one", 1);
    edit["saveSeries"] = series;
    edit["speakerCount"] = json!(0);
    let updated = send(root, edit).unwrap();
    assert_eq!(updated["context"]["person"], "Sam");
    let raw = repo::snapshot(root).unwrap().value;
    assert_eq!(raw["meetingSeries"][0]["futureSeries"], json!(["x", "y"]));
    assert_eq!(raw["contexts"][0]["futureField"], json!({"a":1}));
    send(
        root,
        json!({"command":"series-delete","id":ID,"revision":2}),
    )
    .unwrap();
    let raw = repo::snapshot(root).unwrap().value;
    assert_eq!(raw["contexts"][0]["futureField"], json!({"a":1}));
    assert_eq!(raw["contexts"][0]["speakerCount"], 0);
    assert!(raw["contexts"][0].get("seriesID").is_none());
    assert!(raw.get("meetingSeries").is_none());
}

#[test]
fn sqlite_failure_rolls_back_both_series_and_meeting_changes_and_outbox() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    meeting(root, "one");
    let before = repo::snapshot(root).unwrap();
    let events = repo::pending_events(root, "series-test", 100).unwrap();
    let db = rusqlite::Connection::open(root.join("core.sqlite")).unwrap();
    db.execute_batch(
        "CREATE TRIGGER fail_series BEFORE INSERT ON workspace_entities
        WHEN NEW.kind = 'meetingSeries' BEGIN SELECT RAISE(ABORT,'test rollback'); END;",
    )
    .unwrap();
    let mut save = link("one", 0);
    save["seriesRevision"] = json!(0);
    save["saveSeries"] = draft();
    assert!(send(root, save.clone())
        .unwrap_err()
        .to_string()
        .contains("test rollback"));
    let after = repo::snapshot(root).unwrap();
    assert_eq!(after.revision, before.revision);
    assert_eq!(after.fingerprint, before.fingerprint);
    assert_eq!(
        repo::pending_events(root, "series-test", 100)
            .unwrap()
            .len(),
        events.len()
    );
    assert_eq!(plan(root, "one")["context"]["revision"], 0);
    db.execute_batch("DROP TRIGGER fail_series").unwrap();
    let saved = send(root, save).unwrap();
    assert_eq!(plan(root, "one"), saved);
    assert_eq!(repo::snapshot(root).unwrap().revision, before.revision + 1);
}

#[test]
fn concurrent_series_editors_publish_only_the_winning_meeting() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let series = send(root, json!({"command":"series-save","series":draft()})).unwrap();
    let start = std::sync::Barrier::new(2);
    for id in ["one", "two"] {
        meeting(root, id);
    }
    let edit = |id: &str| {
        let mut input = link(id, 0);
        input["saveSeries"] = series.clone();
        input["saveSeries"]["project"] = json!(id);
        start.wait();
        send(root, input)
    };
    let (a, b) = std::thread::scope(|scope| {
        let a = scope.spawn(|| edit("one"));
        let b = edit("two");
        (a.join().unwrap(), b)
    });
    let (winner, loser) = match (a, b) {
        (Ok(a), Err(b)) | (Err(b), Ok(a)) => (a, b),
        _ => panic!("expected exactly one series edit to succeed"),
    };
    assert_eq!(loser.to_string(), SERIES_CONFLICT);
    let list = send(root, json!({"command":"notes-list"})).unwrap();
    assert_eq!(list["contexts"], json!([winner["context"]]));
    assert_eq!(list["meetingSeries"], json!([winner["series"]]));
    assert_eq!(winner["series"]["project"], winner["context"]["meetingID"]);
}

mod calendar;
