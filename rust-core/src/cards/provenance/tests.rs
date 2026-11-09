use super::*;
use crate::cards::workspace::fingerprint;
use crate::storage::{atomic_json, meeting_directory, regular_json};
use std::{fs, path::PathBuf};

// Exact JSON shapes emitted by card-save/import/AI before creationOrigin was
// introduced. These fixtures deliberately do not invoke the current creators.
const MANUAL_ID: &str = "550e8400-e29b-41d4-a716-446655440000";
const IMPORT_ID: &str = "import-c0f8c6905504f8582ad53f8a3e15d31f40e5bc63c810caec15880ba643267e3e";
fn manual() -> Value {
    json!({"id":MANUAL_ID,"kind":"phrase","front":"My question","back":"My answer","context":"","segmentIDs":[],"editedAt":1710000000000i64})
}
fn imported() -> Value {
    json!({"id":IMPORT_ID,"kind":"phrase","front":"Original question","back":"Original answer","context":"Original context","segmentIDs":[]})
}
fn generated() -> Value {
    // Historical ai::card_id("legacy-ai", "follow up").
    json!({"id":"5fefaf27298cd9061480e67a","kind":"phrase","front":"follow up","back":"Уточнить результат","context":"We will follow up tomorrow.","segmentIDs":[7]})
}
fn fixture(root: &Path, id: &str, cards: Vec<Value>, provider: &str, model: &str) -> PathBuf {
    let directory = meeting_directory(root, id).unwrap();
    atomic_json(&directory.join("meta.json"), &json!({"id":id,"title":"Legacy fixture","createdAt":1710000000,"source":"source.wav","status":"ready"})).unwrap();
    atomic_json(&directory.join("summary.json"), &json!({"overview":"Original overview","items":[],"cards":cards,"provider":provider,"model":model,"generatedAt":1710000000,"futureSummary":{"keep":true}})).unwrap();
    directory
}
fn call(root: &Path, command: &str, mut args: Value) -> anyhow::Result<Value> {
    args["command"] = json!(command);
    crate::cards::dispatch(root, &args)
}
fn entries(root: &Path) -> Vec<Value> {
    let library = call(root, "cards-library", json!({})).unwrap();
    assert_eq!(library["errors"], json!([]));
    library["entries"].as_array().unwrap().clone()
}
fn arguments(entry: &Value) -> Value {
    json!({"meetingID":entry["meeting"]["id"],"cardID":entry["card"]["id"],"expectedFingerprint":entry["fingerprint"],"expectedReviewFingerprint":entry["reviewFingerprint"]})
}
fn import_metadata(directory: &Path) {
    let mut meta = regular_json(&directory.join("meta.json")).unwrap();
    meta["source"] = json!("cards.tsv");
    meta["libraryKind"] = json!("cards");
    atomic_json(&directory.join("meta.json"), &meta).unwrap();
}
fn normalized_import_source(directory: &Path) {
    fs::write(directory.join("cards.tsv"), "#separator:tab\n#html:false\n#columns:Front\tBack\tContext\tTags\nOriginal question\tOriginal answer\tOriginal context\tphrase\n").unwrap();
}

#[test]
fn mixed_legacy_meeting_projects_each_card_without_using_meeting_membership() {
    let temp = tempfile::tempdir().unwrap();
    let mut uncertain = manual();
    uncertain["id"] = json!("550e8400-e29b-41d4-a716-446655440001");
    uncertain["segmentIDs"] = json!([7]);
    let directory = fixture(temp.path(), "legacy-ai", vec![manual(), generated(), uncertain, imported()], "cloud", "old-model");
    let before = fs::read(directory.join("summary.json")).unwrap();
    let cards = entries(temp.path());
    assert_eq!(cards.len(), 4);
    assert_eq!(cards[0]["card"]["creationOrigin"], "manual");
    assert_eq!(cards[1]["card"]["creationOrigin"], "ai");
    assert!(cards[2]["card"].get("creationOrigin").is_none());
    assert!(cards[3]["card"].get("creationOrigin").is_none());
    assert_eq!(fs::read(directory.join("summary.json")).unwrap(), before);
}

#[test]
fn projection_preserves_raw_cas_examples_and_review_undo_on_both_sides_of_read() {
    let temp = tempfile::tempdir().unwrap();
    let mut card = manual();
    card["futureCard"] = json!({"keep":[1,2]});
    let directory = fixture(temp.path(), "review-legacy", vec![card.clone()], "cloud", "old-model");
    let path = directory.join("summary.json");
    let before = fs::read(&path).unwrap();
    let start = chrono::DateTime::parse_from_rfc3339("2026-10-01T12:00:00Z").unwrap().with_timezone(&chrono::Utc);
    let mut state: Option<Value> = None;
    for day in 0..7 {
        state = Some(crate::storage::schedule(state.as_ref(), 3, start + chrono::Duration::days(day)).unwrap().0);
    }
    let states = json!({MANUAL_ID:state.unwrap()});
    assert_eq!(states[MANUAL_ID]["count"], 7);
    atomic_json(&directory.join("review-state.json"), &states).unwrap();
    let persisted_states = regular_json(&directory.join("review-state.json")).unwrap();
    assert_eq!(states, persisted_states, "Persisting FSRS must not change its floating-point state");
    let examples = json!({MANUAL_ID:{"example":"Example","translation":"Пример","explanation":"","cardFingerprint":fingerprint(&card)}});
    atomic_json(&directory.join("examples.json"), &examples).unwrap();
    // A review made before the first projected read can still be undone.
    let grade = json!({"meetingID":"review-legacy","cardID":MANUAL_ID,"expectedFingerprint":fingerprint(&card),"expectedReviewFingerprint":fingerprint(&states[MANUAL_ID]),"rating":3});
    let reviewed = call(temp.path(), "cards-review", grade).unwrap();
    assert_eq!(reviewed["state"]["count"], 8);
    let projected = entries(temp.path()).remove(0);
    assert_eq!(projected["card"]["creationOrigin"], "manual");
    assert_eq!(projected["card"]["futureCard"], card["futureCard"]);
    assert_eq!(projected["fingerprint"], fingerprint(&card));
    assert_ne!(projected["fingerprint"], fingerprint(&projected["card"]));
    assert_eq!(projected["exampleIsStale"], false);
    call(temp.path(), "cards-review-undo", json!({"meetingID":"review-legacy","undoID":reviewed["undoID"]})).unwrap();
    assert_eq!(regular_json(&directory.join("review-state.json")).unwrap(), states);
    // Reading first also leaves the raw fingerprint usable for preview/grade.
    let mut grade = arguments(&entries(temp.path()).remove(0));
    call(temp.path(), "cards-review-preview", grade.clone()).unwrap();
    grade["rating"] = json!(4);
    let reviewed = call(temp.path(), "cards-review", grade).unwrap();
    assert_eq!(reviewed["state"]["count"], 8);
    entries(temp.path());
    call(temp.path(), "cards-review-undo", json!({"meetingID":"review-legacy","undoID":reviewed["undoID"]})).unwrap();
    assert_eq!(regular_json(&directory.join("review-state.json")).unwrap(), states);
    assert_eq!(regular_json(&directory.join("examples.json")).unwrap(), examples);
    assert_eq!(fs::read(path).unwrap(), before);
}

#[test]
fn authorized_edit_materializes_only_proven_absence_and_preserves_explicit_values() {
    for origin in [None, Some(json!("unknown")), Some(json!("future-origin")), Some(Value::Null), Some(json!("ai")), Some(json!("imported"))] {
        let temp = tempfile::tempdir().unwrap();
        let mut card = manual();
        card["futureCard"] = json!({"keep":true});
        card["suspended"] = json!(true);
        if let Some(origin) = &origin { card["creationOrigin"] = origin.clone(); }
        let directory = fixture(temp.path(), "edit-legacy", vec![card.clone()], "cloud", "old-model");
        let reviews = json!({MANUAL_ID:{"due":"2030-01-01T00:00:00Z","count":7,"lastRating":3}});
        atomic_json(&directory.join("review-state.json"), &reviews).unwrap();
        let old = entries(temp.path()).remove(0);
        let expected = origin.clone().unwrap_or(json!("manual"));
        assert_eq!(old["card"].get("creationOrigin"), Some(&expected));
        assert_eq!(regular_json(&directory.join("summary.json")).unwrap()["cards"][0], card);
        let mut edit = arguments(&old);
        edit["front"] = json!("Changed question");
        edit["back"] = json!("Changed answer");
        edit["creationOrigin"] = json!("manual");
        call(temp.path(), "card-save", edit.clone()).unwrap();
        assert!(call(temp.path(), "card-save", edit).is_err());
        let saved = regular_json(&directory.join("summary.json")).unwrap();
        assert_eq!(saved["cards"][0].get("creationOrigin"), Some(&expected));
        for key in ["id", "context", "segmentIDs", "futureCard", "suspended"] {
            assert_eq!(saved["cards"][0][key], card[key]);
        }
        assert_eq!(regular_json(&directory.join("review-state.json")).unwrap(), reviews);
        assert_eq!(saved["futureSummary"], json!({"keep":true}));
    }
}

#[test]
fn import_proof_handles_original_and_previously_edited_legacy_payloads() {
    for edited in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let mut card = imported();
        if edited { card["front"] = json!("Edited after import"); card["editedAt"] = json!(1710000001000i64); }
        let directory = fixture(temp.path(), "legacy-import", vec![card.clone()], "import", "text-deck");
        import_metadata(&directory);
        // Original payload hash is independently sufficient. An edited card
        // needs its unchanged ID in the importer's immutable normalized source.
        if edited { normalized_import_source(&directory); }
        let before = fs::read(directory.join("summary.json")).unwrap();
        let entry = entries(temp.path()).remove(0);
        assert_eq!(entry["card"]["creationOrigin"], "imported");
        assert_eq!(entry["fingerprint"], fingerprint(&card));
        assert_eq!(fs::read(directory.join("summary.json")).unwrap(), before);
        let mut edit = arguments(&entry);
        edit["front"] = json!("Another edit"); edit["back"] = json!("Still imported");
        call(temp.path(), "card-save", edit).unwrap();
        assert_eq!(regular_json(&directory.join("summary.json")).unwrap()["cards"][0]["creationOrigin"], "imported");
    }
}

#[test]
fn incomplete_or_unsafe_import_evidence_never_relabels_a_card() {
    for scenario in ["wrong-meta", "wrong-provider", "missing-source", "symlink-source"] {
        #[cfg(not(unix))]
        if scenario == "symlink-source" { continue; }
        let temp = tempfile::tempdir().unwrap();
        let mut card = imported();
        if scenario == "missing-source" || scenario == "symlink-source" { card["front"] = json!("Edited import"); }
        let directory = fixture(temp.path(), "unproven-import", vec![card], "import", "text-deck");
        if scenario != "wrong-meta" { import_metadata(&directory); }
        if scenario == "wrong-provider" {
            let mut summary = regular_json(&directory.join("summary.json")).unwrap();
            summary["provider"] = json!("manual");
            atomic_json(&directory.join("summary.json"), &summary).unwrap();
        }
        #[cfg(unix)]
        if scenario == "symlink-source" {
            let external = temp.path().join("external.tsv");
            fs::write(&external, "Original question\tOriginal answer\tOriginal context\n").unwrap();
            std::os::unix::fs::symlink(&external, directory.join("cards.tsv")).unwrap();
        }
        assert!(entries(temp.path())[0]["card"].get("creationOrigin").is_none(), "{scenario}");
    }
}

#[test]
fn edit_flags_context_and_generated_provider_alone_never_prove_origin() {
    let temp = tempfile::tempdir().unwrap();
    let mut cases = Vec::new();
    for (index, key, value) in [
        (1, "id", json!("550e8400-e29b-11d4-a716-446655440000")),
        (2, "id", json!("550E8400-E29B-41D4-A716-446655440000")),
        (3, "editedAt", json!(0)),
        (4, "editedAt", json!(1710000000.5)),
        (5, "context", json!("An edit is not proof of manual creation")),
        (6, "segmentIDs", json!([7])),
    ] {
        let mut card = manual();
        if key != "id" { card["id"] = json!(format!("550e8400-e29b-41d4-a716-44665544000{index}")); }
        card[key] = value;
        cases.push(card);
    }
    let mut edited_ai = generated();
    edited_ai["editedAt"] = json!(1710000000000i64);
    edited_ai["front"] = json!("Changed generated question");
    cases.push(edited_ai);
    fixture(temp.path(), "legacy-ai", cases, "cloud", "old-model");
    for entry in entries(temp.path()) { assert!(entry["card"].get("creationOrigin").is_none()); }
}

#[test]
fn original_ai_hash_and_exact_voice_operation_are_positive_evidence() {
    let temp = tempfile::tempdir().unwrap();
    let ai_directory = fixture(temp.path(), "legacy-ai", vec![generated()], "local", "old-model");
    let mut voice = json!({"id":format!("voice-{MANUAL_ID}-0"),"kind":"concept","front":"Question","back":"Answer","context":"","segmentIDs":[]});
    let directory = fixture(temp.path(), "voice-legacy", vec![voice.clone()], "voice", "voice-command");
    let mut meta = regular_json(&directory.join("meta.json")).unwrap();
    meta["libraryKind"] = json!("cards"); meta["source"] = json!("voice-cards.txt"); meta["voiceOperationID"] = json!(MANUAL_ID);
    atomic_json(&directory.join("meta.json"), &meta).unwrap();
    assert!(entries(temp.path()).iter().all(|entry|entry["card"]["creationOrigin"] == "ai"));
    voice["id"] = json!(format!("voice-{MANUAL_ID}-20"));
    let mut summary = regular_json(&directory.join("summary.json")).unwrap(); summary["cards"] = json!([voice]);
    atomic_json(&directory.join("summary.json"), &summary).unwrap();
    meta["voiceOperationID"] = json!("550e8400-e29b-41d4-a716-446655440001");
    atomic_json(&directory.join("meta.json"), &meta).unwrap();
    let mut ai_summary = regular_json(&ai_directory.join("summary.json")).unwrap(); ai_summary["provider"] = json!("import");
    atomic_json(&ai_directory.join("summary.json"), &ai_summary).unwrap();
    assert!(entries(temp.path()).iter().all(|entry|entry["card"].get("creationOrigin").is_none()));
}

#[test]
fn bulk_edit_materializes_ai_before_hash_changes_and_undo_restores_raw_legacy_data() {
    let temp = tempfile::tempdir().unwrap();
    let directory = fixture(temp.path(), "legacy-ai", vec![generated()], "cloud", "old-model");
    let before = regular_json(&directory.join("summary.json")).unwrap();
    let entry = entries(temp.path()).remove(0);
    let mut change = arguments(&entry); change["front"] = json!("Changed front"); change["back"] = json!("Changed back"); change["creationOrigin"] = json!("manual");
    call(temp.path(), "cards-batch-apply", json!({"operationID":"legacy-rewrite","action":"rewriteCards","changes":[change]})).unwrap();
    let saved = regular_json(&directory.join("summary.json")).unwrap();
    assert_eq!(saved["cards"][0]["creationOrigin"], "ai");
    assert_eq!(saved["cards"][0]["id"], before["cards"][0]["id"]);
    call(temp.path(), "cards-batch-undo", json!({"operationID":"legacy-rewrite"})).unwrap();
    assert_eq!(regular_json(&directory.join("summary.json")).unwrap(), before);
    assert_eq!(entries(temp.path())[0]["card"]["creationOrigin"], "ai");
}

#[test]
fn generic_summary_and_trash_restore_materialize_without_losing_compatible_fields() {
    let temp = tempfile::tempdir().unwrap();
    let mut card = manual(); card["futureCard"] = json!({"keep":true});
    let directory = fixture(temp.path(), "compatible-legacy", vec![card.clone()], "cloud", "old-model");
    let path = directory.join("summary.json");
    crate::cards::write_compatible_summary(&path, &json!({"overview":"Edited overview","cards":[{"id":MANUAL_ID,"front":"Edited question","creationOrigin":"ai"}]})).unwrap();
    let saved = regular_json(&path).unwrap();
    assert_eq!(saved["cards"][0]["creationOrigin"], "manual");
    assert_eq!(saved["cards"][0]["futureCard"], card["futureCard"]);
    assert_eq!(saved["cards"][0]["segmentIDs"], json!([]));
    let entry = entries(temp.path()).remove(0);
    call(temp.path(), "card-delete", arguments(&entry)).unwrap();
    let trash = call(temp.path(), "card-trash-list", json!({})).unwrap()["entries"][0].clone();
    call(temp.path(), "card-restore", json!({"meetingID":"compatible-legacy","trashID":trash["trashID"],"expectedFingerprint":trash["fingerprint"]})).unwrap();
    assert_eq!(entries(temp.path())[0]["card"], entry["card"]);
    // Old archives also remain unmodified on list, then materialize on restore.
    let mut archived = regular_json(&path).unwrap();
    archived["cards"] = json!([]);
    archived["archivedCards"] = json!([{"trashID":"legacy-trash","deletedAt":chrono::Utc::now().timestamp_millis(),"card":card}]);
    atomic_json(&path, &archived).unwrap();
    let trash = call(temp.path(), "card-trash-list", json!({})).unwrap()["entries"][0].clone();
    assert_eq!(regular_json(&path).unwrap(), archived);
    call(temp.path(), "card-restore", json!({"meetingID":"compatible-legacy","trashID":trash["trashID"],"expectedFingerprint":trash["fingerprint"]})).unwrap();
    assert_eq!(regular_json(&path).unwrap()["cards"][0]["creationOrigin"], "manual");
}

#[test]
fn new_generic_payload_cannot_impersonate_an_old_manual_writer() {
    let temp = tempfile::tempdir().unwrap();
    let directory = fixture(temp.path(), "new-generic", vec![], "cloud", "old-model");
    let mut card = manual();
    card["creationOrigin"] = json!("manual");
    crate::cards::write_compatible_summary(&directory.join("summary.json"), &json!({"cards":[card]})).unwrap();
    assert_eq!(regular_json(&directory.join("summary.json")).unwrap()["cards"][0]["creationOrigin"], "unknown");
    assert_eq!(entries(temp.path())[0]["card"]["creationOrigin"], "unknown");
}

#[test]
fn legacy_absent_or_null_cards_read_without_normalizing_and_initialize_only_on_save() {
    for null in [false,true] {
        let temp=tempfile::tempdir().unwrap();
        let directory=fixture(temp.path(),"empty-legacy",vec![],"cloud","old-model");
        let path=directory.join("summary.json");
        let mut original=regular_json(&path).unwrap();
        if null { original["cards"]=Value::Null; } else { original.as_object_mut().unwrap().remove("cards"); }
        atomic_json(&path,&original).unwrap();
        let reviews=json!({"old-review":{"due":"2030-01-01T00:00:00Z","count":7,"lastRating":3}});
        atomic_json(&directory.join("review-state.json"),&reviews).unwrap();
        let before=fs::read(&path).unwrap();
        let reviews_before=fs::read(directory.join("review-state.json")).unwrap();
        crate::cards::validate_card_identities(&original).unwrap();
        assert!(entries(temp.path()).is_empty());
        assert_eq!(fs::read(&path).unwrap(),before);
        // A generic no-op preserves the legacy representation; reading is not
        // a migration and absence/null is not replaced with an array silently.
        crate::cards::write_compatible_summary(&path,&json!({})).unwrap();
        assert_eq!(fs::read(&path).unwrap(),before);
        assert!(call(temp.path(),"card-save",json!({"meetingID":"empty-legacy","cardID":"missing","expectedFingerprint":"stale","front":"Question","back":"Answer"})).is_err());
        assert_eq!(fs::read(&path).unwrap(),before);
        let saved=call(temp.path(),"card-save",json!({"meetingID":"empty-legacy","front":"Question","back":"Answer"})).unwrap();
        assert_eq!(saved["card"]["creationOrigin"],"manual");
        let after=regular_json(&path).unwrap();
        assert_eq!(after["cards"].as_array().unwrap().len(),1);
        for key in ["overview","items","provider","model","generatedAt","futureSummary"] { assert_eq!(after[key],original[key]); }
        assert_eq!(fs::read(directory.join("review-state.json")).unwrap(),reviews_before);
    }
}

#[test]
fn explicit_nonarray_card_list_is_an_error_and_cannot_be_replaced_by_a_writer() {
    for invalid in [json!({}),json!("broken"),json!(1),json!(false)] {
        let temp=tempfile::tempdir().unwrap();
        let directory=fixture(temp.path(),"invalid-list",vec![],"cloud","old-model");
        let path=directory.join("summary.json");
        let mut original=regular_json(&path).unwrap(); original["cards"]=invalid;
        atomic_json(&path,&original).unwrap();
        let before=fs::read(&path).unwrap();
        let library=call(temp.path(),"cards-library",json!({})).unwrap();
        assert_eq!(library["entries"],json!([]));
        assert_eq!(library["errors"].as_array().unwrap().len(),1);
        assert!(crate::cards::validate_card_identities(&original).is_err());
        assert!(call(temp.path(),"card-save",json!({"meetingID":"invalid-list","front":"Question","back":"Answer"})).is_err());
        assert!(crate::cards::write_compatible_summary(&path,&json!({"cards":[]})).is_err());
        assert_eq!(fs::read(&path).unwrap(),before);
        assert!(!directory.join("review-state.json").exists());
    }
}

#[test]
fn legacy_empty_card_list_can_restore_archived_identity_in_an_authorized_write() {
    for batch in [false,true] {
        let temp=tempfile::tempdir().unwrap();
        let directory=fixture(temp.path(),"restore-empty",vec![],"cloud","old-model");
        let path=directory.join("summary.json");
        let mut original=regular_json(&path).unwrap(); original["cards"]=Value::Null;
        let archived=json!({"trashID":"old-trash","deletedAt":chrono::Utc::now().timestamp_millis(),"card":manual()});
        original["archivedCards"]=json!([archived]);
        atomic_json(&path,&original).unwrap();
        let args=json!({"meetingID":"restore-empty","cardID":MANUAL_ID,"trashID":"old-trash","expectedFingerprint":fingerprint(&archived)});
        if batch { call(temp.path(),"cards-batch-apply",json!({"operationID":"restore-empty","action":"restoreCards","changes":[args]})).unwrap(); }
        else { call(temp.path(),"card-restore",args).unwrap(); }
        let after=regular_json(&path).unwrap();
        assert_eq!(after["cards"][0]["id"],MANUAL_ID);
        assert_eq!(after["cards"][0]["creationOrigin"],"manual");
        assert_eq!(after["archivedCards"],json!([]));
        assert_eq!(after["futureSummary"],original["futureSummary"]);
    }
}

#[test]
fn ambiguous_or_invalid_identities_are_visible_errors_and_cannot_mutate_any_card() {
    for bad_id in [String::new(), " ".into(), "bad\0id".into(), "x".repeat(257), "duplicate".into()] {
        let temp = tempfile::tempdir().unwrap();
        let mut good = manual(); good["id"] = json!("good");
        let mut first = manual(); first["id"] = json!(bad_id); first["front"] = json!("First distinct question");
        let mut cards = vec![good.clone(), first];
        if bad_id == "duplicate" {
            let mut second = manual(); second["id"] = json!(bad_id); second["front"] = json!("Second distinct question");
            cards.push(second);
        }
        let directory = fixture(temp.path(), "invalid-identities", cards, "manual", "manual");
        let reviews = json!({"good":{"due":"2030-01-01T00:00:00Z","count":7,"lastRating":3},bad_id.clone():{"due":"2030-01-01T00:00:00Z","count":2,"lastRating":4}});
        atomic_json(&directory.join("review-state.json"), &reviews).unwrap();
        let before = fs::read(directory.join("summary.json")).unwrap();
        let review_before = fs::read(directory.join("review-state.json")).unwrap();
        let library = call(temp.path(), "cards-library", json!({})).unwrap();
        assert_eq!(library["entries"].as_array().unwrap().len(), 1, "{bad_id:?}");
        assert_eq!(library["entries"][0]["card"]["id"], "good");
        assert!(!library["errors"].as_array().unwrap().is_empty());
        let mut input = arguments(&library["entries"][0]);
        input["front"] = json!("Change"); input["back"] = json!("Changed"); input["suspended"] = json!(true); input["rating"] = json!(3);
        for command in ["card-save", "card-delete", "card-suspend", "cards-review-preview", "cards-review"] {
            assert!(call(temp.path(), command, input.clone()).is_err(), "{command}: {bad_id:?}");
        }
        assert!(call(temp.path(), "card-save", json!({"meetingID":"invalid-identities","front":"New","back":"New answer"})).is_err());
        assert!(call(temp.path(), "cards-batch-apply", json!({"operationID":"invalid-identities","action":"rewriteCards","changes":[input]})).is_err());
        assert!(crate::cards::write_compatible_summary(&directory.join("summary.json"), &json!({"overview":"Attempted rewrite"})).is_err());
        assert_eq!(fs::read(directory.join("summary.json")).unwrap(), before);
        assert_eq!(fs::read(directory.join("review-state.json")).unwrap(), review_before);
        assert!(!directory.join("review-pending.json").exists());
    }
}
