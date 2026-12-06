use super::*;
use crate::storage::atomic_json;
use std::fs;

fn request(root: &Path, command: &str, mut input: Value) -> Result<Value> {
    input["root"] = json!(root);
    input["command"] = json!(command);
    crate::request(&input)
}

fn setting(root: &Path, knowledge: bool, tasks: bool) {
    atomic_json(&root.join("settings.json"), &json!({"features": {"knowledgeBase": knowledge, "tasks": tasks}})).unwrap();
}

fn folder(root: &Path, id: &str, features: Value) {
    request(root, "folder-save", json!({"folder": {
        "id": id, "name": id, "revision": 0, "overrides": {"features": features}
    }})).unwrap();
}

fn context(root: &Path, meeting: &str, project: &str, folder: &str, revision: u64) {
    request(root, "context-save", json!({"context": {
        "meetingID": meeting, "project": project, "folderID": folder, "revision": revision
    }})).unwrap();
}

fn meeting(root: &Path, id: &str, project: &str, folder: &str, created: f64, status: &str) -> std::path::PathBuf {
    let dir = root.join("meetings").join(id);
    atomic_json(&dir.join("meta.json"), &json!({"id":id,"title":id,"source":"source.mp3","createdAt":created,"status":status})).unwrap();
    context(root, id, project, folder, 0);
    if matches!(status, "ready" | "transcribed") {
        atomic_json(&dir.join("transcript.json"), &json!({"segments": [
            {"id": 7, "start": 4.5, "end": 9.0, "text": "Пилот запускаем на следующей неделе."}
        ]})).unwrap();
    }
    dir
}

fn summary(dir: &Path, items: Value) {
    let bytes = fs::read(dir.join("transcript.json")).unwrap();
    let version = format!("{:x}", Sha256::digest(bytes));
    atomic_json(&dir.join("summary.json"), &json!({"sourceFingerprint": version, "items": items})).unwrap();
}

fn note(root: &Path, id: &str, kind: &str, meeting: Option<&str>, completed: bool) -> Value {
    request(root, "note-save", json!({"note": {
        "id": id, "kind": kind, "title": id, "text": "Пилот mentioned in body", "createdAt": 1.0, "updatedAt": 1.0,
        "meetingID": meeting, "completed": completed, "revision": 0
    }})).unwrap()
}

fn brief(root: &Path, name: &str, folder: &str) -> Result<Value> {
    request(root, "knowledge-project-brief", json!({"project": name, "folderID": folder}))
}

fn valid(root: &Path, name: &str, folder: &str, source: &Value) -> bool {
    request(root, "knowledge-project-brief-validate", json!({"project": name, "folderID": folder, "source": source}))
        .unwrap()["valid"] == true
}

#[test]
fn follows_explicit_project_membership_and_keeps_scope() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    setting(root, true, true);
    folder(root, "west", json!({}));
    folder(root, "east", json!({}));
    let recent = meeting(root, "west-latest", "Пилот", "west", 20.0, "ready");
    let earlier = meeting(root, "west-old", " пилот ", "west", 12.0, "transcribed");
    let other = meeting(root, "other-project", "Другой", "west", 30.0, "ready");
    let elsewhere = meeting(root, "east-newest", "Пилот", "east", 40.0, "ready");
    summary(&recent, json!([
        {"kind":"detail","text":"Пилот ещё обсуждается.","segmentIDs":[7]},
        {"kind":"decision","text":"Запускаем пилот.","segmentIDs":[7]},
        {"kind":"decision","text":"Нет исходной реплики.","segmentIDs":[404]},
        {"kind":"action","text":"Неподтверждённое поручение", "segmentIDs":[7]},
        {"kind":"question","text":"Что уточнить?", "segmentIDs":[7]}
    ]));
    for (path, text) in [(&earlier, "Old decision"), (&other, "Other decision"), (&elsewhere, "Private decision")] {
        summary(path, json!([{"kind":"decision","text":text,"segmentIDs":[7]}]));
    }
    note(root, "direct-note", "note", Some("west-old"), false);
    note(root, "attached-task", "task", Some("west-old"), false);
    note(root, "completed-task", "task", Some("west-old"), true);
    note(root, "private-task", "task", Some("east-newest"), false);
    note(root, "mention-note", "note", Some("other-project"), false);
    note(root, "mention-task", "task", Some("other-project"), false);
    let assigned = request(root, "task-create", json!({"title":"Явная задача проекта", "project":"ПИЛОТ",
        "folderID":"west", "operationID":uuid::Uuid::new_v4().to_string()})).unwrap();

    let database = fs::read(root.join("core.sqlite")).unwrap();
    let result = brief(root, "  пИЛОТ  ", "west").unwrap();
    assert_eq!(result["project"], "Пилот");
    assert_eq!(result["lastMeeting"]["meetingID"], "west-latest");
    assert_eq!(result["lastMeeting"]["kind"], "meeting");
    let decisions = result["decisions"].as_array().unwrap();
    assert_eq!(decisions.len(), 1);
    assert_eq!(decisions[0]["excerpt"], "Запускаем пилот.");
    assert_eq!(decisions[0]["segmentID"], 7);
    assert_eq!(decisions[0]["start"], 4.5);
    assert_eq!(decisions[0]["itemIndex"], 1);
    assert_eq!(result["partial"], true);
    let tasks = result["openTasks"].as_array().unwrap().iter().map(|task| task["taskID"].as_str().unwrap()).collect::<HashSet<_>>();
    assert_eq!(tasks, HashSet::from(["manual:attached-task", assigned["id"].as_str().unwrap()]));
    let notes = result["notes"].as_array().unwrap();
    assert_eq!(notes.len(), 1);
    assert_eq!(notes[0]["noteID"], "direct-note");
    for source in std::iter::once(&result["lastMeeting"]).chain(decisions).chain(result["openTasks"].as_array().unwrap()).chain(notes) {
        assert!(valid(root, "пилот", "west", source), "must open {source}");
        assert!(!valid(root, "Пилот", "east", source), "must stay in scope {source}");
    }
    assert!(!valid(root, "Другой", "west", &decisions[0]));
    let mut forged = decisions[0].clone();
    forged["segmentID"] = json!(404);
    assert!(!valid(root, "Пилот", "west", &forged));
    assert!(!valid(root, "Пилот", "west", &json!({"id":decisions[0]["id"]})));
    assert_eq!(database, fs::read(root.join("core.sqlite")).unwrap());
    assert!(!root.join("cache").exists());
}

#[test]
fn revalidates_meeting_versions_membership_and_open_tasks() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    setting(root, true, true);
    folder(root, "west", json!({}));
    let path = meeting(root, "west", "Пилот", "west", 20.0, "ready");
    summary(&path, json!([{"kind":"decision","text":"Сохранённое решение","segmentIDs":[7]}]));
    let mut task = note(root, "open-task", "task", Some("west"), false);
    let first = brief(root, "Пилот", "west").unwrap();
    let task_source = &first["openTasks"][0];
    let decision = &first["decisions"][0];
    assert!(valid(root, "Пилот", "west", task_source));
    assert!(valid(root, "Пилот", "west", decision));

    task["completed"] = json!(true);
    request(root, "note-save", json!({"note":task})).unwrap();
    assert!(!valid(root, "Пилот", "west", task_source));
    assert_eq!(brief(root, "Пилот", "west").unwrap()["openTasks"], json!([]));

    atomic_json(&path.join("transcript.json"), &json!({"segments": [
        {"id":7,"start":4.5,"end":9.0,"text":"Формулировка изменилась."}
    ]})).unwrap();
    assert!(!valid(root, "Пилот", "west", decision));
    let stale = brief(root, "Пилот", "west").unwrap();
    assert_eq!(stale["lastMeeting"]["meetingID"], "west");
    assert_eq!(stale["decisions"], json!([]));
    assert_eq!(stale["partial"], true);

    context(root, "west", "Другой проект", "west", 1);
    assert!(!valid(root, "Пилот", "west", &stale["lastMeeting"]));
    assert_eq!(brief(root, "Пилот", "west").unwrap_err().to_string(), BriefError::MissingProject.to_string());
    assert!(brief(root, "Другой проект", "west").is_ok());
}

#[test]
fn allows_an_empty_known_project_and_checks_current_feature_grants() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    setting(root, true, true);
    folder(root, "west", json!({}));
    meeting(root, "pending", "Пилот", "west", 20.0, "processing");
    let empty = brief(root, "Пилот", "west").unwrap();
    assert_eq!(empty, json!({"project":"Пилот","folderID":"west","lastMeeting":null,"decisions":[],"openTasks":[],"notes":[],"partial":true}));
    assert_eq!(brief(root, "Пило", "west").unwrap_err().to_string(), BriefError::MissingProject.to_string());
    assert_eq!(brief(root, "Пилот", "missing").unwrap_err().to_string(), BriefError::Scope.to_string());
    assert_eq!(brief(root, " ", "west").unwrap_err().to_string(), BriefError::ProjectName.to_string());

    let ready = meeting(root, "ready", "Пилот", "west", 30.0, "ready");
    summary(&ready, json!([{"kind":"decision","text":"Решение доступно","segmentIDs":[7]}]));
    note(root, "open-task", "task", Some("ready"), false);
    let start = brief(root, "Пилот", "west").unwrap();
    assert_eq!(start["openTasks"].as_array().unwrap().len(), 1);
    setting(root, true, false);
    assert_eq!(brief(root, "Пилот", "west").unwrap()["openTasks"], json!([]));
    assert!(!valid(root, "Пилот", "west", &start["openTasks"][0]));
    setting(root, false, false);
    assert_eq!(brief(root, "Пилот", "west").unwrap_err().to_string(), BriefError::Disabled.to_string());
    assert!(!valid(root, "Пилот", "west", &start["decisions"][0]));
}

#[test]
fn unifies_the_projects_picker_accent_variants_without_matching_adjacent_names() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    setting(root, true, true);
    folder(root, "west", json!({}));
    meeting(root, "variant-one", "Étude", "west", 20.0, "ready");
    meeting(root, "variant-two", "ETUDE", "west", 30.0, "transcribed");
    meeting(root, "adjacent", "Étude 2", "west", 40.0, "ready");
    note(root, "first-variant-task", "task", Some("variant-one"), false);
    note(root, "adjacent-project-task", "task", Some("adjacent"), false);
    let result = brief(root, " e\u{301}tude ", "west").unwrap();
    assert_eq!(result["lastMeeting"]["meetingID"], "variant-two");
    assert_eq!(result["openTasks"].as_array().unwrap().len(), 1);
    assert_eq!(result["openTasks"][0]["taskID"], "manual:first-variant-task");
    assert!(!valid(root, "Étude 2", "west", &result["openTasks"][0]));
}

#[test]
fn unscoped_briefs_resolve_one_folder_and_reject_duplicate_project_names() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    setting(root, true, true);
    folder(root, "west", json!({}));
    folder(root, "east", json!({}));
    meeting(root, "west-project", "Пилот", "west", 20.0, "ready");
    let task = note(root, "west-open-task", "task", Some("west-project"), false);
    request(root, "task-create", json!({"title":"Чужая задача одноимённого проекта", "project":"ПИЛОТ",
        "folderID":"east", "operationID":uuid::Uuid::new_v4().to_string()})).unwrap();
    let unscoped = || request(root, "knowledge-project-brief", json!({"project":"Пилот", "folderID":null}));
    assert_eq!(unscoped().unwrap(), brief(root, "пИЛОТ", "west").unwrap());
    let primary = unscoped().unwrap();
    assert_eq!(primary["folderID"], "west");
    assert_eq!(primary["openTasks"].as_array().unwrap().len(), 1);
    assert_eq!(primary["openTasks"][0]["taskID"], format!("manual:{}", task["id"].as_str().unwrap()));

    meeting(root, "east-project", "пилот", "east", 30.0, "ready");
    assert_eq!(unscoped().unwrap_err().to_string(), BriefError::AmbiguousProject.to_string());
    assert_eq!(brief(root, "Пилот", "west").unwrap(), primary);
    assert!(!request(root, "knowledge-project-brief-validate", json!({
        "project":"Пилот", "folderID":null, "source":primary["lastMeeting"]
    })).unwrap()["valid"].as_bool().unwrap());
    assert!(valid(root, "Пилот", "west", &primary["lastMeeting"]));

    request(root, "folder-save", json!({"folder": {
        "id": "east", "name": "east", "revision": 1, "overrides": {"features": {"knowledgeBase": false}}
    }})).unwrap();
    assert_eq!(unscoped().unwrap(), primary);

    request(root, "context-save", json!({"context": {
        "meetingID": "east-project", "project": "Пилот", "folderID": null, "revision": 1
    }})).unwrap();
    assert_eq!(unscoped().unwrap_err().to_string(), BriefError::AmbiguousProject.to_string());

    context(root, "west-project", "Закрытый пилот", "west", 1);
    let inbox = unscoped().unwrap();
    assert_eq!(inbox.get("folderID"), Some(&Value::Null));
    assert_eq!(inbox["lastMeeting"]["meetingID"], "east-project");
    assert_eq!(inbox["openTasks"], json!([]));
}
