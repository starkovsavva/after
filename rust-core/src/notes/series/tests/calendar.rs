use super::*;

fn keyed(id: &str) -> Value {
    let mut series = draft();
    series["id"] = json!(id);
    series["name"] = json!(if id == ID { "English" } else { "French" });
    series["calendarKey"] = json!("01ab".repeat(16));
    series
}

fn save(root: &Path, series: &Value) -> Result<Value> {
    send(root, json!({"command":"series-save","series":series}))
}

fn clear(root: &Path, series: &Value) -> Result<Value> {
    send(
        root,
        json!({"command":"series-save","series":series,"clearCalendarKey":true}),
    )
}

#[test]
fn legacy_series_and_plan_editors_preserve_the_link_until_explicitly_changed() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    meeting(root, "lesson");
    let keyed = keyed(ID);
    let mut series = save(root, &keyed).unwrap();
    let key = series
        .as_object_mut()
        .unwrap()
        .remove("calendarKey")
        .unwrap();
    series["speakerCount"] = json!(4);
    let mut edited = save(root, &series).unwrap();
    assert_eq!(edited["calendarKey"], key);
    edited.as_object_mut().unwrap().remove("calendarKey");
    edited["person"] = json!("Tutor");
    let mut payload = link("lesson", 0);
    payload["seriesRevision"] = edited["revision"].clone();
    payload["saveSeries"] = edited;
    let result = send(root, payload).unwrap();
    assert_eq!(result["series"]["calendarKey"], key);
    assert_eq!(result["series"]["speakerCount"], 4);
    assert_eq!(result["context"]["person"], "Tutor");
    assert_eq!(plan(root, "lesson"), result);

    let mut updated = result["series"].clone();
    updated["calendarKey"] = Value::Null;
    let mut current = save(root, &updated).unwrap();
    assert_eq!(current["calendarKey"], key);
    current["calendarKey"] = json!("f123".repeat(16));
    let mut edit = link("lesson", 1);
    edit["seriesRevision"] = current["revision"].clone();
    edit["saveSeries"] = current.clone();
    let saved = send(root, edit).unwrap();
    assert_eq!(saved["series"]["calendarKey"], current["calendarKey"]);
    assert_eq!(
        send(root, json!({"command":"notes-list"})).unwrap()["meetingSeries"],
        json!([saved["series"]])
    );
}

#[test]
fn duplicate_or_stale_link_cannot_publish_a_series_or_meeting_and_keys_are_reusable() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    meeting(root, "lesson");
    let mut owner = save(root, &keyed(ID)).unwrap();
    let before = repo::snapshot(root).unwrap();
    let candidate = keyed(OTHER);
    let mut attach = json!({"command":"speaker-plan-save","meetingID":"lesson","revision":0,
        "seriesID":OTHER,"seriesRevision":0,"saveSeries":candidate});
    for conflict in [save(root, &candidate), send(root, attach.clone())] {
        assert_eq!(
            conflict.unwrap_err().to_string(),
            "Это событие календаря уже связано с другой серией."
        );
    }
    assert!(clear(root, &owner).is_err());
    assert!(clear(root, &draft()).is_err());
    let mut stale = owner.clone();
    stale["revision"] = json!(2);
    stale.as_object_mut().unwrap().remove("calendarKey");
    assert!(clear(root, &stale).is_err());
    assert_eq!(repo::snapshot(root).unwrap().revision, before.revision);
    assert_eq!(plan(root, "lesson")["context"]["revision"], 0);

    let old = owner.clone();
    owner.as_object_mut().unwrap().remove("calendarKey");
    let mut detached = clear(root, &owner).unwrap();
    assert!(detached.get("calendarKey").is_none());
    assert!(save(root, &old).is_err());
    let bound = send(root, attach.clone()).unwrap();
    assert_eq!(bound["series"]["calendarKey"], old["calendarKey"]);
    let snapshot = repo::snapshot(root).unwrap();
    detached["calendarKey"] = old["calendarKey"].clone();
    assert!(save(root, &detached).is_err());
    attach["revision"] = json!(1);
    attach["seriesID"] = json!(ID);
    attach["seriesRevision"] = detached["revision"].clone();
    attach["saveSeries"] = detached.clone();
    assert!(send(root, attach).is_err());
    assert_eq!(
        repo::snapshot(root).unwrap().fingerprint,
        snapshot.fingerprint
    );
    assert_eq!(plan(root, "lesson"), bound);

    send(
        root,
        json!({"command":"series-delete","id":OTHER,"revision":1}),
    )
    .unwrap();
    assert_eq!(
        save(root, &detached).unwrap()["calendarKey"],
        old["calendarKey"]
    );
    assert!(plan(root, "lesson").get("series").is_none());
}

#[test]
fn only_lowercase_digest_reaches_workspace_export_and_no_calendar_details_reach_the_outbox() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let private = "synthetic-calendar@example.invalid";
    let original = repo::snapshot(root).unwrap();
    for invalid in [
        json!(""),
        json!("a".repeat(63)),
        json!("a".repeat(65)),
        json!("A".repeat(64)),
        json!("g".repeat(64)),
        json!(private),
        json!(false),
        json!({"event":private}),
    ] {
        let mut series = keyed(ID);
        series["calendarKey"] = invalid;
        let error = save(root, &series).unwrap_err().to_string();
        assert!(!error.contains(private));
    }
    assert_eq!(repo::snapshot(root).unwrap().revision, original.revision);
    let mut input = keyed(ID);
    input["calendarID"] = json!(private);
    input["eventIdentifier"] = json!(private);
    input["attendees"] = json!([private]);
    let saved = save(root, &input).unwrap();
    let mut expected = keyed(ID);
    expected["revision"] = json!(1);
    assert_eq!(saved, expected);
    let raw = repo::snapshot(root).unwrap().value;
    assert_eq!(raw["meetingSeries"], json!([expected]));
    let export = std::fs::read_to_string(root.join("notes/workspace.json")).unwrap();
    let outbox =
        serde_json::to_string(&repo::pending_events(root, "calendar-test", 100).unwrap()).unwrap();
    for text in [raw.to_string(), export, outbox] {
        assert!(!text.contains(private));
    }
}
