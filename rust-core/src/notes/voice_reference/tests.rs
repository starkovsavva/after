use super::*;
use crate::workspace_repository as repo;
use std::fs;
use std::os::unix::fs::symlink;
use tempfile::tempdir;

const SERIES: &str = "ca424f85-5a0e-4ad0-91a6-f17ada7b8b32";
const NAME: &str = "Тестовый голос";

fn send(root: &Path, mut request: Value) -> Result<Value> {
    request["root"] = json!(root);
    crate::request(&request)
}

fn path(root: &Path, id: &str, file: &str) -> PathBuf {
    root.join("meetings").join(id).join(file)
}

fn raw(root: &Path, id: &str, file: &str) -> Value {
    storage::regular_json(&path(root, id, file)).unwrap()
}

fn hash(root: &Path, id: &str) -> String {
    format!(
        "{:x}",
        Sha256::digest(fs::read(path(root, id, "transcript.json")).unwrap())
    )
}

fn meeting(root: &Path, id: &str, series_revision: u64) {
    let names = if id == "source" {
        json!({"speaker_1":NAME})
    } else {
        json!({"speaker_1":"Existing"})
    };
    let meta = json!({"id":id,"title":"Lesson","createdAt":1,"status":"ready","source":"source.mp3","speakerNames":names,"future":{"flag":true}});
    let transcript = json!({"segments":[
        {"id":1,"speaker":"speaker_1","start":0,"end":3,"text":"First","overlap":false},
        {"id":2,"speaker":"speaker_2","start":3,"end":6,"text":"Second","overlap":false},
        {"id":3,"speaker":"speaker_3","start":6,"end":9,"text":"Third","overlap":true}
    ]});
    storage::atomic_json(&path(root, id, "meta.json"), &meta).unwrap();
    storage::atomic_json(&path(root, id, "transcript.json"), &transcript).unwrap();
    send(
        root,
        json!({"command":"speaker-plan-save","meetingID":id,"revision":0,
        "seriesID":SERIES,"seriesRevision":series_revision}),
    )
    .unwrap();
}

fn fixture(root: &Path) -> Value {
    let series = json!({"id":SERIES,"revision":0,"name":"English","project":"","person":"","speakerCount":2,"calendarKey":"ab".repeat(32)});
    send(root, json!({"command":"series-save","series":series})).unwrap();
    meeting(root, "source", 1);
    meeting(root, "target", 1);
    json!({"command":"voice-reference-save","meetingID":"source","contextRevision":1,"seriesID":SERIES,"seriesRevision":1,"speaker":"speaker_1","name":NAME,"transcriptSHA256":hash(root,"source")})
}

fn clear(root: &Path, revision: u64) -> Result<Value> {
    send(
        root,
        json!({"command":"voice-reference-clear","seriesID":SERIES,"seriesRevision":revision}),
    )
}

fn accept(root: &Path, comparison: &Value, speaker: &str) -> Result<Value> {
    send(
        root,
        json!({"command":"voice-comparison-accept","meetingID":"target","comparison":comparison,"speaker":speaker}),
    )
}

#[test]
fn only_a_pointer_is_stored_and_ordinary_series_writers_cannot_enroll_or_replace_it() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let request = fixture(root);
    let saved = send(root, request.clone()).unwrap();
    let pointer = json!({"meetingID":"source","speaker":"speaker_1","transcriptSHA256":hash(root,"source"),
        "nameSHA256":format!("{:x}",Sha256::digest(NAME.as_bytes()))});
    assert_eq!(saved["voiceReference"], pointer);
    assert_eq!(saved["revision"], 2);
    assert_eq!(saved["calendarKey"], "ab".repeat(32));
    let snapshot = repo::snapshot(root).unwrap();
    assert_eq!(snapshot.value["meetingSeries"][0], saved);
    for text in [
        snapshot.value.to_string(),
        fs::read_to_string(root.join("notes/workspace.json")).unwrap(),
        serde_json::to_string(&repo::pending_events(root, "voice-test", 100).unwrap()).unwrap(),
    ] {
        assert!(
            !text.contains(NAME) && !text.contains("speaker_2") && !text.contains("source.mp3")
        );
    }
    assert!(send(root, request).is_err());
    assert!(clear(root, 1).is_err());
    let mut forged = saved.clone();
    forged["voiceReference"]["speaker"] = json!("speaker_2");
    assert!(send(root, json!({"command":"series-save","series":forged})).is_err());
    let mut generic = json!({"command":"speaker-plan-save","meetingID":"target","revision":1,
        "seriesID":SERIES,"seriesRevision":2,"saveSeries":forged});
    assert!(send(root, generic.clone()).is_err());
    forged["id"] = json!("5141a087-2003-40d5-a0a1-e44aef4c5033");
    forged["name"] = json!("French");
    forged["revision"] = json!(0);
    forged.as_object_mut().unwrap().remove("calendarKey");
    assert!(send(root, json!({"command":"series-save","series":forged})).is_err());
    assert_eq!(repo::snapshot(root).unwrap().revision, snapshot.revision);

    generic["saveSeries"]
        .as_object_mut()
        .unwrap()
        .remove("voiceReference");
    let mut legacy = send(root, generic).unwrap()["series"].clone();
    assert_eq!(legacy["voiceReference"], pointer);
    legacy.as_object_mut().unwrap().remove("voiceReference");
    legacy["speakerCount"] = json!(3);
    let edited = send(root, json!({"command":"series-save","series":legacy})).unwrap();
    assert_eq!(edited["voiceReference"], pointer);
    assert_eq!(edited["revision"], 4);
    send(
        root,
        json!({"command":"series-delete","id":SERIES,"revision":4}),
    )
    .unwrap();
    assert!(!repo::snapshot(root)
        .unwrap()
        .value
        .to_string()
        .contains("voiceReference"));
    assert!(voice_comparison(root, "target").is_err());
}

#[test]
fn resolve_and_accept_use_live_evidence_and_only_write_the_chosen_unlabeled_speaker() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    send(root, fixture(root)).unwrap();
    let comparison = send(
        root,
        json!({"command":"voice-comparison-resolve","meetingID":"target"}),
    )
    .unwrap();
    let digest = hash(root, "target");
    assert_eq!(
        comparison,
        json!({"seriesID":SERIES,"seriesRevision":2,"referenceID":"source",
        "referenceSpeaker":"speaker_1","referenceSHA256":hash(root,"source"),"targetID":"target","targetSHA256":digest,"name":NAME})
    );
    assert_eq!(voice_comparison(root, "target").unwrap(), comparison);
    assert!(voice_comparison(root, "source").is_err());
    assert_eq!(
        voice_comparison_for_speaker(root, "target", "speaker_2").unwrap(),
        (comparison.clone(), true)
    );
    assert_eq!(
        voice_comparison_for_speaker(root, "target", "speaker_1").unwrap(),
        (comparison.clone(), false)
    );
    assert!(accept(root, &comparison, "speaker_1").is_err());
    let mut expected = raw(root, "target", "meta.json");
    let source = raw(root, "source", "meta.json");
    for speaker in ["self", "unknown", "speaker_3", "speaker_4", "../speaker_2"] {
        assert!(voice_comparison_for_speaker(root, "target", speaker).is_err());
        assert!(accept(root, &comparison, speaker).is_err());
    }
    assert_eq!(raw(root, "target", "meta.json"), expected);
    let result = accept(root, &comparison, "speaker_2").unwrap();
    expected["speakerNames"]["speaker_2"] = json!(NAME);
    assert_eq!(result["speakerNames"], expected["speakerNames"]);
    assert_eq!(raw(root, "target", "meta.json"), expected);
    assert_eq!(raw(root, "source", "meta.json"), source);
    assert_eq!(hash(root, "target"), digest);
    assert!(accept(root, &comparison, "speaker_2").is_err());
    assert!(voice_comparison_for_speaker(root, "target", "speaker_2").is_err());
}

#[test]
fn stale_or_substituted_preview_never_overwrites_a_manual_name() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let saved = send(root, fixture(root)).unwrap();
    let preview = voice_comparison(root, "target").unwrap();
    let target_path = path(root, "target", "meta.json");
    let original = fs::read(&target_path).unwrap();
    // Identical transcripts and series are not a sufficient target identity.
    meeting(root, "copy", 2);
    let copy = voice_comparison(root, "copy").unwrap();
    assert_eq!(copy["targetSHA256"], preview["targetSHA256"]);
    assert!(accept(root, &copy, "speaker_2").is_err());
    for (key, value) in [
        ("name", json!("Other")),
        ("seriesRevision", json!(1)),
        ("folderID", json!("other")),
        ("referenceID", json!("other")),
        ("referenceSpeaker", json!("speaker_2")),
        ("targetSHA256", json!("0".repeat(64))),
    ] {
        let mut forged = preview.clone();
        forged[key] = value;
        assert!(accept(root, &forged, "speaker_2").is_err());
    }
    for id in ["source", "target"] {
        let file = path(root, id, "transcript.json");
        let old = fs::read(&file).unwrap();
        let mut changed = old.clone();
        changed.push(b' ');
        fs::write(&file, changed).unwrap();
        assert!(accept(root, &preview, "speaker_2").is_err());
        fs::write(&file, old).unwrap();
    }
    storage::update_meta(
        root,
        "source",
        &json!({"speakerNames":{"speaker_1":"Changed"}}),
    )
    .unwrap();
    assert!(voice_comparison(root, "target").is_err());
    assert!(accept(root, &preview, "speaker_2").is_err());
    storage::update_meta(root, "source", &json!({"speakerNames":{"speaker_1":NAME}})).unwrap();
    send(root, json!({"command":"series-save","series":saved})).unwrap();
    assert!(accept(root, &preview, "speaker_2").is_err());
    assert_eq!(fs::read(&target_path).unwrap(), original);
    let current = voice_comparison(root, "target").unwrap();
    storage::update_meta(
        root,
        "target",
        &json!({"speakerNames":{"speaker_2":"Manual"}}),
    )
    .unwrap();
    assert!(accept(root, &current, "speaker_2").is_err());
    assert_eq!(
        raw(root, "target", "meta.json")["speakerNames"]["speaker_2"],
        "Manual"
    );
}

#[test]
fn enrollment_requires_exact_bytes_usable_turn_and_explicit_current_label() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let request = fixture(root);
    let before = repo::snapshot(root).unwrap();
    let prepare = json!({"command":"voice-reference-prepare","meetingID":"source"});
    assert_eq!(
        send(root, prepare.clone()).unwrap(),
        json!({"transcriptSHA256":hash(root,"source")})
    );
    for (key, value) in [
        ("name", json!("Other")),
        ("speaker", json!("unknown")),
        ("speaker", json!("self")),
        ("speaker", json!("speaker_2")),
        ("speaker", json!("speaker_3")),
        ("meetingID", json!("../source")),
        ("seriesRevision", json!(0)),
        ("transcriptSHA256", json!("0".repeat(64))),
        ("audio", json!("unused")),
    ] {
        let mut invalid = request.clone();
        invalid[key] = value;
        assert!(send(root, invalid).is_err(), "{key}");
    }
    let transcript = raw(root, "source", "transcript.json");
    for (key, value) in [
        ("timingApproximate", json!(true)),
        ("_approximateTiming", json!(true)),
        ("overlap", json!(true)),
        ("text", json!("  ")),
        ("end", json!(0)),
        ("start", json!(-1)),
    ] {
        let mut changed = transcript.clone();
        changed["segments"][0][key] = value;
        storage::atomic_json(&path(root, "source", "transcript.json"), &changed).unwrap();
        let mut invalid = request.clone();
        invalid["transcriptSHA256"] =
            send(root, prepare.clone()).unwrap()["transcriptSHA256"].clone();
        assert!(send(root, invalid).is_err(), "{key}");
    }
    assert_eq!(
        repo::snapshot(root).unwrap().fingerprint,
        before.fingerprint
    );
    assert!(voice_comparison(root, "target").is_err());
}

#[test]
fn folder_scope_and_reassignment_are_rechecked_and_a_lost_source_is_clearable() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let mut enroll = fixture(root);
    send(
        root,
        json!({"command":"folder-save","folder":{"id":"lessons","name":"Lessons","revision":0}}),
    )
    .unwrap();
    let assign = |id: &str, folder: Value, revision: u64| {
        send(
            root,
            json!({"command":"folder-assign-meeting",
        "meetingID":id,"folderID":folder,"revision":revision}),
        )
        .unwrap()
    };
    assign("source", json!("lessons"), 1);
    assert!(send(root, enroll.clone()).is_err());
    enroll["contextRevision"] = json!(2);
    let saved = send(root, enroll).unwrap();
    assert_eq!(saved["voiceReference"]["folderID"], "lessons");
    assert!(voice_comparison(root, "target").is_err());
    assign("target", json!("lessons"), 1);
    let proposal = voice_comparison(root, "target").unwrap();
    assert_eq!(proposal["folderID"], "lessons");
    assign("source", Value::Null, 2);
    assign("target", Value::Null, 2);
    assert!(voice_comparison(root, "target").is_err());
    assert!(accept(root, &proposal, "speaker_2").is_err());
    assign("source", json!("lessons"), 3);
    assign("target", json!("lessons"), 3);
    send(
        root,
        json!({"command":"speaker-plan-save","meetingID":"source","revision":4}),
    )
    .unwrap();
    assert!(voice_comparison(root, "target").is_err());
    assert!(accept(root, &proposal, "speaker_2").is_err());
    fs::rename(root.join("meetings/source"), root.join("archived")).unwrap();
    assert!(clear(root, 1).is_err());
    let cleared = clear(root, 2).unwrap();
    assert_eq!(cleared["revision"], 3);
    assert_eq!(cleared["calendarKey"], saved["calendarKey"]);
    assert!(cleared.get("voiceReference").is_none());
    assert!(voice_comparison(root, "target").is_err());
    assert!(repo::snapshot(root).unwrap().value["meetingSeries"][0]
        .get("voiceReference")
        .is_none());
}

#[test]
fn a_matching_name_elsewhere_blocks_both_preview_and_acceptance() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    send(root, fixture(root)).unwrap();
    let preview = voice_comparison(root, "target").unwrap();
    storage::update_meta(
        root,
        "target",
        &json!({"speakerNames":{"speaker_1":format!("  {} ",NAME.to_uppercase())}}),
    )
    .unwrap();
    let old = raw(root, "target", "meta.json");
    assert_eq!(
        voice_comparison(root, "target").unwrap_err().to_string(),
        STALE
    );
    assert!(voice_comparison_for_speaker(root, "target", "speaker_2").is_err());
    assert!(accept(root, &preview, "speaker_2").is_err());
    assert_eq!(raw(root, "target", "meta.json"), old);
}

#[test]
fn links_and_missing_sources_fail_closed_before_reading_or_applying() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    send(root, fixture(root)).unwrap();
    let preview = voice_comparison(root, "target").unwrap();
    for relative in [
        "meetings/source/meta.json",
        "meetings/source/transcript.json",
        "meetings/target/meta.json",
        "meetings/target/.posle-storage.lock",
        "meetings/source",
        "meetings",
    ] {
        let file = root.join(relative);
        let moved = root.join("outside");
        fs::rename(&file, &moved).unwrap();
        // A missing advisory lock is created on first use. A symlink in
        // its place is rejected just like a linked source directory.
        if !relative.ends_with(".lock") {
            assert!(voice_comparison(root, "target").is_err(), "{relative}");
        }
        symlink(&moved, &file).unwrap();
        assert!(voice_comparison(root, "target").is_err());
        assert!(accept(root, &preview, "speaker_2").is_err());
        fs::remove_file(&file).unwrap();
        fs::rename(&moved, &file).unwrap();
    }
    assert_eq!(voice_comparison(root, "target").unwrap(), preview);
    fs::rename(root.join("meetings/source"), root.join("deleted")).unwrap();
    assert!(voice_comparison(root, "target").is_err());
    assert!(clear(root, 2).unwrap().get("voiceReference").is_none());
}

#[test]
fn concurrent_acceptance_updates_the_target_once() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    send(root, fixture(root)).unwrap();
    let preview = voice_comparison(root, "target").unwrap();
    let barrier = std::sync::Barrier::new(2);
    let apply = || {
        barrier.wait();
        accept(root, &preview, "speaker_2")
    };
    let (a, b) = std::thread::scope(|scope| {
        let first = scope.spawn(&apply);
        let second = apply();
        (first.join().unwrap(), second)
    });
    assert_ne!(a.is_ok(), b.is_ok());
    assert_eq!(
        raw(root, "target", "meta.json")["speakerNames"],
        json!({"speaker_1":"Existing","speaker_2":NAME})
    );
}

#[test]
fn enrollment_is_bound_to_the_seen_plan_and_replacement_requires_explicit_clear() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    let mut enroll = fixture(root);
    let mut missing = enroll.clone();
    missing.as_object_mut().unwrap().remove("contextRevision");
    assert!(send(root, missing).is_err());
    send(
        root,
        json!({"command":"speaker-plan-save","meetingID":"source","revision":1,
        "seriesID":SERIES,"seriesRevision":1,"speakerCount":3}),
    )
    .unwrap();
    assert!(send(root, enroll.clone()).is_err());
    enroll["contextRevision"] = json!(2);
    let saved = send(root, enroll.clone()).unwrap();
    assert_eq!(saved["revision"], 2);
    let mut replacement = enroll;
    replacement["seriesRevision"] = json!(2);
    replacement["meetingID"] = json!("target");
    replacement["contextRevision"] = json!(1);
    replacement["name"] = json!("Existing");
    replacement["transcriptSHA256"] = json!(hash(root, "target"));
    assert!(send(root, replacement.clone()).is_err());
    assert_eq!(
        voice_comparison(root, "target").unwrap()["referenceID"],
        "source"
    );
    clear(root, 2).unwrap();
    replacement["seriesRevision"] = json!(3);
    let updated = send(root, replacement).unwrap();
    assert_eq!(updated["voiceReference"]["meetingID"], "target");
    assert_eq!(
        voice_comparison(root, "source").unwrap()["name"],
        "Existing"
    );
}

#[test]
fn acceptance_never_publishes_metadata_that_the_reader_would_reject() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    send(root, fixture(root)).unwrap();
    let mut meta = raw(root, "target", "meta.json");
    meta["padding"] = json!("");
    let free = META_LIMIT - serde_json::to_vec_pretty(&meta).unwrap().len() - 1;
    meta["padding"] = json!("a".repeat(free));
    let file = path(root, "target", "meta.json");
    storage::atomic_json(&file, &meta).unwrap();
    let before = fs::read(&file).unwrap();
    assert_eq!(before.len(), META_LIMIT);
    let preview = voice_comparison(root, "target").unwrap();
    assert!(accept(root, &preview, "speaker_2").is_err());
    assert!(fs::read(&file).unwrap() == before);
    assert!(storage::meeting_metadata(root, "target").is_ok());
}
