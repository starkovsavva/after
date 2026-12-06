use super::*;

fn request(root: &Path, command: &str, mut input: Value) -> Result<Value> {
    input["root"] = json!(root);
    input["command"] = json!(command);
    crate::request(&input)
}

fn write(path: &Path, value: &Value) {
    crate::storage::atomic_json(path, value).unwrap()
}

fn note(root: &Path, id: &str, folder: Option<&str>, text: &str) {
    request(root, "note-save", json!({"note": {
        "id": id, "kind": "note", "title": id, "text": text, "folderID": folder,
        "createdAt": 3.0, "updatedAt": 3.0, "revision": 0,
    }})).unwrap();
}

fn transcript(directory: &Path, text: &str) {
    write(&directory.join("transcript.json"), &json!({
        "segments": [{"id": 8, "start": 2.0, "end": 6.0, "text": text}]
    }));
}

fn fixture() -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    write(&root.path().join("settings.json"), &json!({"features": {"knowledgeBase": true}}));
    for (id, enabled) in [("project", true), ("other", false)] {
        request(root.path(), "folder-save", json!({"folder": {
            "id": id, "name": id, "revision": 0, "overrides": {"features": {"knowledgeBase": enabled}}
        }})).unwrap();
    }
    note(root.path(), "topic", Some("project"), "Solar panels on the warehouse roof.");
    note(root.path(), "second", Some("project"), "We allocated roof repairs and installation in the budget.");
    note(root.path(), "excluded", Some("other"), "Private budget material.");
    let directory = crate::storage::meeting_directory(root.path(), "meeting").unwrap();
    write(&directory.join("meta.json"), &json!({
        "id": "meeting", "title": "Warehouse review", "source": "source.mp3",
        "createdAt": 1.0, "status": "ready"
    }));
    transcript(&directory, "The warehouse roof needs inspection for the solar panels.");
    request(root.path(), "folder-assign-meeting", json!({
        "meetingID": "meeting", "folderID": "project", "revision": 0
    })).unwrap();
    root
}

fn context(root: &Path, instruction: &str) -> Value {
    request(root, "kb-graph-ai-context", json!({"folderID": "project", "instruction": instruction})).unwrap()
}

fn changes(snapshot: &Value, additions: Value, removals: Value) -> Value {
    json!({
        "folderID": snapshot["folderID"], "instruction": snapshot["instruction"], "snapshot": snapshot["snapshot"],
        "changes": { "additions": additions, "removals": removals }
    })
}

fn relation(source: &str, target: &str) -> Value {
    json!({"sourceID": source, "targetID": target, "relation": "logical", "reason": "Shared warehouse project"})
}

fn pair(source: &str, target: &str) -> Value {
    json!({"sourceID": source, "targetID": target})
}

fn graph(root: &Path) -> Value {
    request(root, "kb-graph", json!({"folderID": "project"})).unwrap()
}

#[test]
fn scoped_context_preview_and_transactional_undo() {
    let fixture = fixture();
    let root = fixture.path();
    let start = graph(root);
    let snapshot = context(root, "solar");
    let ids: BTreeSet<_> = snapshot["materials"].as_array().unwrap().iter()
        .map(|material| material["id"].as_str().unwrap()).collect();
    assert_eq!(ids, BTreeSet::from(["meeting:meeting", "note:second", "note:topic"]));
    assert!(snapshot["materials"].as_array().unwrap().iter().any(|material| {
        material["id"] == "meeting:meeting" && material["excerpt"].as_str().unwrap().contains("inspection")
    }));
    let mut patch = changes(&snapshot, json!([relation("note:topic", "meeting:meeting")]), json!([]));
    let review = request(root, "kb-graph-ai-preview", patch.clone()).unwrap();
    assert_eq!(review["changes"]["additions"][0]["sourceID"], "meeting:meeting");
    assert!(review["materials"].as_array().unwrap().iter().all(|material| material.get("excerpt").is_none()));
    assert_eq!(graph(root), start, "preview must not edit the graph");
    assert!(!edge_table(&open(&crate::infrastructure::workspace_files::directory(root).unwrap()).unwrap()).unwrap());

    let id = uuid();
    patch["operationID"] = json!(id);
    let applied = request(root, "kb-graph-ai-apply", patch.clone()).unwrap();
    assert_eq!(applied, json!({"operationID": id, "added": 1, "removed": 0}));
    assert_eq!(request(root, "kb-graph-ai-apply", patch.clone()).unwrap(), applied);
    patch["changes"]["additions"][0]["reason"] = json!("Another reason");
    assert!(request(root, "kb-graph-ai-apply", patch).is_err());
    assert_eq!(graph(root)["edges"], json!([relation("meeting:meeting", "note:topic")]));
    assert_eq!(graph(root)["lastAIOperationID"], id);
    assert!(request(root, "kb-graph-ai-undo", json!({"operationID": uuid(), "targetOperationID": id})).is_err());
    let undo = json!({"operationID": uuid(), "targetOperationID": id, "folderID": "project"});
    let receipt = request(root, "kb-graph-ai-undo", undo.clone()).unwrap();
    assert_eq!(receipt["removed"], 1);
    assert_eq!(request(root, "kb-graph-ai-undo", undo).unwrap(), receipt);
    assert_eq!(graph(root), start);
}

#[test]
fn rejects_forged_ids_stale_meetings_and_unrequested_removal() {
    let fixture = fixture();
    let root = fixture.path();
    let snapshot = context(root, "");
    for rejected in [
        json!([relation("note:excluded", "note:topic")]),
        json!([relation("meeting:../other", "note:topic")]),
        json!([relation("note:topic", "note:topic")]),
        json!([relation("note:topic", "note:second"), relation("note:second", "note:topic")]),
    ] {
        assert!(request(root, "kb-graph-ai-preview", changes(&snapshot, rejected, json!([]))).is_err());
    }
    let stale_patch = changes(&snapshot, json!([relation("meeting:meeting", "note:topic")]), json!([]));
    let directory = crate::storage::meeting_directory(root, "meeting").unwrap();
    transcript(&directory, "The updated plan removes the solar panels from this meeting.");
    assert!(request(root, "kb-graph-ai-preview", stale_patch).is_err());

    let snapshot = context(root, "");
    let mut applied = changes(&snapshot, json!([relation("meeting:meeting", "note:topic")]), json!([]));
    applied["operationID"] = json!(uuid());
    request(root, "kb-graph-ai-apply", applied).unwrap();
    let auto = context(root, "");
    let mut unrequested = changes(&auto, json!([]), json!([pair("meeting:meeting", "note:topic")]));
    assert!(request(root, "kb-graph-ai-preview", unrequested.clone()).is_err());
    unrequested["operationID"] = json!(uuid());
    assert!(request(root, "kb-graph-ai-apply", unrequested).is_err());
    assert_eq!(graph(root)["edges"].as_array().unwrap().len(), 1);
}

#[test]
fn correction_leaves_tombstone_and_cannot_undo_over_later_edit() {
    let fixture = fixture();
    let root = fixture.path();
    let original = context(root, "");
    let endpoints = pair("meeting:meeting", "note:topic");
    let proposal = relation("meeting:meeting", "note:topic");
    let mut initial = changes(&original, json!([proposal]), json!([]));
    let id = uuid();
    initial["operationID"] = json!(id);
    request(root, "kb-graph-ai-apply", initial).unwrap();

    let correction = context(root, "remove the warehouse link");
    let mut remove = changes(&correction, json!([]), json!([endpoints]));
    let removed = uuid();
    remove["operationID"] = json!(removed);
    assert_eq!(request(root, "kb-graph-ai-apply", remove).unwrap()["removed"], 1);
    assert_eq!(graph(root)["edges"], json!([]));
    assert!(request(root, "kb-graph-ai-undo", json!({
        "operationID": uuid(), "targetOperationID": id, "folderID": "project"
    })).is_err());

    let automatic = context(root, "");
    assert_eq!(automatic["blocked"], json!([endpoints]));
    assert!(request(root, "kb-graph-ai-preview", changes(&automatic, json!([proposal]), json!([]))).is_err());
    let corrective = context(root, "reconnect the warehouse meeting");
    assert_eq!(corrective["blocked"], json!([]));
    assert!(request(root, "kb-graph-ai-preview", changes(&corrective, json!([proposal]), json!([]))).is_ok());

    let undone = request(root, "kb-graph-ai-undo", json!({
        "operationID": uuid(), "targetOperationID": removed, "folderID": "project"
    })).unwrap();
    assert_eq!(undone["added"], 1);
    assert_eq!(graph(root)["edges"], json!([proposal]));
    assert!(graph(root).get("lastAIOperationID").is_none());
}

#[test]
fn automatic_context_includes_new_material_when_existing_material_fills_the_batch() {
    let fixture = fixture();
    let root = fixture.path();
    for index in 0..MATERIAL_LIMIT {
        let id = format!("existing-{index:02}");
        note(root, &id, Some("project"), "Warehouse documents.");
    }
    let initial = context(root, "");
    let ids: Vec<_> = initial["materials"].as_array().unwrap().iter()
        .map(|material| material["id"].as_str().unwrap()).collect();
    assert_eq!(ids.len(), MATERIAL_LIMIT);
    let links: Vec<_> = ids.windows(2).map(|ids| relation(ids[0], ids[1])).collect();
    let mut patch = changes(&initial, json!(links), json!([]));
    patch["operationID"] = json!(uuid());
    assert_eq!(request(root, "kb-graph-ai-apply", patch).unwrap()["added"], MATERIAL_LIMIT - 1);

    note(root, "fresh", Some("project"), "New warehouse project covering the roof repairs.");
    let automatic = context(root, "");
    let materials = automatic["materials"].as_array().unwrap();
    assert_eq!(materials.len(), MATERIAL_LIMIT);
    assert!(materials.iter().any(|material| material["id"] == "note:fresh"));
}

#[test]
fn automatic_context_uses_the_first_published_meeting_when_recent_notes_fill_the_batch() {
    let fixture = fixture();
    let root = fixture.path();
    for index in 0..MATERIAL_LIMIT {
        note(root, &format!("recent-{index:02}"), Some("project"), "Recent warehouse documents.");
    }
    let valid = crate::storage::meeting_directory(root, "meeting").unwrap();
    write(&valid.join("summary.json"), &json!({"sourceFingerprint": "older", "overview": "Outdated summary"}));
    for (id, created) in [("unpublished", 2.0), ("older", 0.5)] {
        let directory = crate::storage::meeting_directory(root, id).unwrap();
        write(&directory.join("meta.json"), &json!({
            "id": id, "title": id, "source": "source.mp3", "createdAt": created, "status": "ready"
        }));
        if id == "older" { transcript(&directory, "Other published warehouse transcript"); }
        request(root, "folder-assign-meeting", json!({"meetingID": id, "folderID": "project", "revision": 0})).unwrap();
    }

    let automatic = context(root, "");
    let materials = automatic["materials"].as_array().unwrap();
    assert_eq!(materials.len(), MATERIAL_LIMIT);
    let meetings: Vec<_> = materials.iter().filter(|material| material["kind"] == "meeting").collect();
    assert_eq!(meetings.len(), 1);
    assert_eq!(meetings[0]["id"], "meeting:meeting");
    assert!(meetings[0]["excerpt"].as_str().unwrap().contains("inspection"));
}

#[test]
fn saved_manual_links_override_ai_edges_and_block_their_return() {
    let fixture = fixture();
    let root = fixture.path();
    let snapshot = context(root, "");
    let proposal = relation("note:second", "note:topic");
    let mut patch = changes(&snapshot, json!([proposal]), json!([]));
    let id = uuid();
    patch["operationID"] = json!(id);
    request(root, "kb-graph-ai-apply", patch).unwrap();

    for action in ["add", "remove"] {
        let directory = crate::infrastructure::workspace_files::directory(root).unwrap();
        let connection = open(&directory).unwrap();
        let workspace = read_snapshot(&connection).unwrap().unwrap();
        let (_, kb_revision, _) = state(&connection).unwrap();
        drop(connection);
        request(root, "kb-link-change", json!({
            "operationID": uuid(), "action": action, "fromID": "topic", "toID": "second",
            "expectedWorkspaceRevision": workspace.revision, "expectedKBRevision": kb_revision,
            "expectedFromRevision": 1, "expectedToRevision": 1,
        })).unwrap();
        assert!(request(root, "kb-graph-ai-undo", json!({
            "operationID": uuid(), "targetOperationID": id, "folderID": "project"
        })).is_err());
        assert!(graph(root).get("lastAIOperationID").is_none());
        if action == "add" {
            assert_eq!(graph(root)["edges"], json!([pair("note:second", "note:topic")]));
        } else {
            assert_eq!(graph(root)["edges"], json!([]));
        }
    }
    let correction = context(root, "reconnect warehouse notes");
    assert_eq!(correction["blocked"], json!([pair("note:second", "note:topic")]));
    assert!(request(root, "kb-graph-ai-preview", changes(&correction, json!([proposal]), json!([]))).is_err());
}

#[test]
fn stale_manual_meeting_reference_still_prevents_an_undo_hint() {
    let fixture = fixture();
    let root = fixture.path();
    let candidate = context(root, "");
    let proposal = relation("meeting:meeting", "note:topic");
    let mut patch = changes(&candidate, json!([proposal]), json!([]));
    let operation = uuid();
    patch["operationID"] = json!(operation);
    request(root, "kb-graph-ai-apply", patch).unwrap();
    assert_eq!(graph(root)["lastAIOperationID"], operation);

    let (sources, _) = crate::knowledge_meetings::snapshot(root, "meeting", Some("project")).unwrap();
    let source = sources.iter().find(|source| source.kind == "transcript").unwrap();
    let snapshot = request(root, "kb-snapshot", json!({"noteID": "topic"})).unwrap();
    request(root, "kb-meeting-link-change", json!({
        "operationID": uuid(), "action": "add", "noteID": "topic", "noteRevision": 1,
        "expectedWorkspaceRevision": snapshot["workspaceRevision"], "expectedKBRevision": snapshot["kbRevision"],
        "source": source
    })).unwrap();
    assert_eq!(graph(root)["edges"], json!([pair("meeting:meeting", "note:topic")]));

    let directory = crate::storage::meeting_directory(root, "meeting").unwrap();
    transcript(&directory, "The selected transcript fragment changed.");
    let changed = graph(root);
    assert_eq!(changed["edges"], json!([proposal]));
    assert!(changed.get("lastAIOperationID").is_none());
    assert!(request(root, "kb-graph-ai-undo", json!({
        "operationID": uuid(), "targetOperationID": operation, "folderID": "project"
    })).is_err());
    assert_eq!(graph(root), changed);
}
