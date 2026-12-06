//! Grounded, reviewable edits to generated graph edges. Model excerpts are
//! returned only to the caller and never stored in the workspace or history.
use super::*;
use serde::Deserialize;
use std::io::Read;

const MATERIAL_LIMIT: usize = 24;
const MEETING_LIMIT: usize = 18;
const CONTEXT_PAIR_LIMIT: usize = 60;
const CHANGE_LIMIT: usize = 40;
const REASON_LIMIT: usize = 240;
const STALE: &str = "Материалы графа изменились. Подготовьте связи заново.";
const APPLY: &str = "graph-ai";
const UNDO: &str = "graph-ai-undo";
const TABLE: &str = "CREATE TABLE IF NOT EXISTS kb_graph_ai_edges(
    source_id TEXT NOT NULL, target_id TEXT NOT NULL, relation TEXT NOT NULL CHECK(relation IN ('topic','logical')),
    reason TEXT NOT NULL, deleted INTEGER NOT NULL CHECK(deleted IN (0,1)), revision INTEGER NOT NULL CHECK(revision>0),
    PRIMARY KEY(source_id,target_id), CHECK(source_id<target_id)
); CREATE INDEX IF NOT EXISTS kb_graph_ai_edges_target ON kb_graph_ai_edges(target_id);";

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
enum Relation { Topic, Logical }

impl Relation {
    fn text(self) -> &'static str {
        match self { Self::Topic => "topic", Self::Logical => "logical" }
    }

    fn parse(value: &str) -> Result<Self> {
        match value {
            "topic" => Ok(Self::Topic),
            "logical" => Ok(Self::Logical),
            _ => bail!("Повреждены связи графа"),
        }
    }
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub(super) struct Edge {
    pub(super) pair: Pair,
    relation: Relation,
    reason: String,
    pub(super) deleted: bool,
    revision: i64,
}

impl Edge {
    pub(super) fn projection(&self) -> Value {
        json!({"sourceID": self.pair.0, "targetID": self.pair.1, "relation": self.relation, "reason": self.reason})
    }
}

fn pair_json(pair: &Pair) -> Value {
    json!({"sourceID": pair.0, "targetID": pair.1})
}

fn edge_table(connection: &Connection) -> Result<bool> {
    Ok(connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='kb_graph_ai_edges')",
        [], |row| row.get(0),
    )?)
}

pub(super) fn edges(connection: &Connection) -> Result<Vec<Edge>> {
    if !edge_table(connection)? { return Ok(vec![]); }
    let mut query = connection.prepare(
        "SELECT source_id,target_id,relation,reason,deleted,revision FROM kb_graph_ai_edges ORDER BY source_id,target_id",
    )?;
    let rows = query.query_map([], |row| Ok((
        (row.get::<_, String>(0)?, row.get::<_, String>(1)?),
        row.get::<_, String>(2)?, row.get::<_, String>(3)?, row.get::<_, bool>(4)?, row.get::<_, i64>(5)?,
    )))?;
    rows.map(|row| {
        let (pair, relation, reason, deleted, revision) = row?;
        ensure!(material_id(&pair.0).is_some() && material_id(&pair.1).is_some()
            && pair.0 < pair.1 && reason.len() <= REASON_LIMIT && !reason.trim().is_empty()
            && !reason.contains('\0') && revision > 0, "Повреждены связи графа");
        Ok(Edge { pair, relation: Relation::parse(&relation)?, reason, deleted, revision })
    }).collect()
}

pub(in super::super) fn fingerprint_rows(connection: &Connection) -> Result<Option<Value>> {
    let rows = edges(connection)?;
    if rows.is_empty() { return Ok(None); }
    Ok(Some(serde_json::to_value(rows)?))
}

pub(super) fn manual_suppressions(connection: &Connection) -> Result<BTreeSet<Pair>> {
    let mut query = connection.prepare(
        "SELECT from_id,to_id FROM kb_links WHERE deleted=1
         UNION SELECT first_id,second_id FROM kb_feedback WHERE blocked=1",
    )?;
    let pairs = query.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))?;
    let pairs = pairs.map(|row| {
        let (first, second) = row?;
        let (first, second) = ordered_pair(&first, &second);
        Ok((format!("note:{first}"), format!("note:{second}")))
    }).collect();
    pairs
}

pub(in super::super) fn prune_removed(transaction: &Transaction<'_>, removed: &BTreeSet<String>) -> Result<bool> {
    if !edge_table(transaction)? { return Ok(false); }
    let mut changed = false;
    for id in removed {
        let key = format!("note:{id}");
        changed |= transaction.execute("DELETE FROM kb_graph_ai_edges WHERE source_id=?1 OR target_id=?1", [&key])? > 0;
    }
    Ok(changed)
}

pub(in super::super) fn references_removed(value: &Value, removed: &BTreeSet<String>) -> bool {
    value["rows"].as_array().into_iter().flatten().any(|row| {
        row["pair"].as_array().into_iter().flatten().filter_map(Value::as_str)
            .filter_map(|id| id.strip_prefix("note:")).any(|id| removed.contains(id))
    })
}

pub(super) fn latest_operation(connection: &Connection, folder: Option<&str>, current: &[Edge],
                               eligible: impl Fn(&Pair) -> bool) -> Result<Option<String>> {
    let latest: Option<(String, String)> = connection.query_row(
        "SELECT op.operation_id,op.after_value FROM kb_operations op JOIN kb_events event USING(operation_id)
         WHERE op.kind=?1 AND op.undone=0 AND json_extract(op.after_value,'$.folderID') IS ?2
         ORDER BY event.revision DESC LIMIT 1",
        params![APPLY, folder], |row| Ok((row.get(0)?, row.get(1)?)),
    ).optional()?;
    let Some((id, after)) = latest else { return Ok(None); };
    let after: History = serde_json::from_str(&after)?;
    let unchanged = !after.rows.is_empty() && after.rows.iter().all(|applied| {
        applied.as_ref().is_some_and(|applied| {
            eligible(&applied.pair) && current.binary_search_by(|edge| edge.pair.cmp(&applied.pair))
                .is_ok_and(|index| current[index] == *applied)
        })
    });
    Ok(unchanged.then_some(id))
}

fn material_id(value: &str) -> Option<(&str, &str)> {
    let (kind, id) = value.split_once(':')?;
    (matches!(kind, "note" | "meeting") && identifier(id)).then_some((kind, id))
}

fn normalize_pair(source: String, target: String) -> Result<Pair> {
    ensure!(material_id(&source).is_some() && material_id(&target).is_some() && source != target,
        "Некорректные материалы связи графа");
    Ok(if source < target { (source, target) } else { (target, source) })
}

fn clipped(value: &str, max_bytes: usize) -> &str {
    let mut end = value.len().min(max_bytes);
    while !value.is_char_boundary(end) { end -= 1; }
    &value[..end]
}

fn instruction(input: &Value) -> Result<&str> {
    let value = match input.get("instruction") {
        None => "",
        Some(value) => value.as_str().context("Некорректное уточнение для графа")?,
    };
    ensure!(value.len() <= 1000 && !value.contains('\0'), "Уточнение для графа слишком длинное");
    Ok(value.trim())
}

#[derive(Serialize)]
struct Material {
    id: String,
    kind: Kind,
    title: String,
    excerpt: String,
}

impl Material {
    fn for_review(&self) -> Value {
        json!({"id": self.id, "kind": self.kind, "title": self.title})
    }
}

#[derive(Serialize)]
struct MeetingProof {
    title: String,
    transcript: String,
    summary: Option<String>,
}

struct MeetingEvidence {
    score: usize,
    excerpt: String,
    proof: MeetingProof,
}

struct Capture {
    snapshot: String,
    workspace_revision: u64,
    kb_revision: Option<u64>,
    grants: Grants,
    materials: Vec<Material>,
    meetings: BTreeMap<String, MeetingProof>,
    originals: BTreeSet<Pair>,
    existing: BTreeMap<Pair, Edge>,
    blocked: BTreeSet<Pair>,
    total: usize,
}

fn score(terms: &BTreeSet<String>, title: &str, text: &str) -> usize {
    if terms.is_empty() { return 0; }
    let keys = crate::search::related_terms(title, text);
    terms.iter().filter(|term| keys.contains_key(*term)).count()
}

fn meeting_evidence(root: &Path, folder: Option<&str>, node: &Node<'_>, terms: &BTreeSet<String>)
    -> Result<Option<MeetingEvidence>> {
    let Ok((sources, _)) = crate::knowledge_meetings::snapshot(root, node.material_id, folder) else { return Ok(None); };
    let Some(transcript) = sources.iter().find(|source| source.kind == "transcript") else { return Ok(None); };
    let ((score, _, _), best) = sources.iter().enumerate().map(|(index, source)| {
        ((score(terms, "", &source.text), source.kind == "summary", std::cmp::Reverse(index)), source)
    }).max_by_key(|(rank, _)| *rank).context(STALE)?;
    let directory = crate::storage::meeting_directory(root, node.material_id)?;
    let summary = summary_digest(&directory)?;
    if best.kind == "summary" {
        ensure!(summary.as_deref() == Some(&best.content_fingerprint), "{STALE}");
    }
    Ok(Some(MeetingEvidence {
        score,
        excerpt: clipped(&best.text, 420).to_owned(),
        proof: MeetingProof { title: clipped(&transcript.title, 180).to_owned(),
            transcript: transcript.content_fingerprint.clone(), summary },
    }))
}

fn capture(root: &Path, folder: Option<&str>, instruction: &str) -> Result<Capture> {
    let links = canonical_links(root)?;
    let workspace_revision = links.workspace.revision;
    let workspace: NotesWorkspace = serde_json::from_value(links.workspace.value)?;
    let meetings = crate::storage::list_meetings(root)?;
    let (nodes, grants) = catalog(root, folder, &workspace, &meetings)?;
    let (mut originals, potential, refs) = original_pairs(&workspace, &nodes, &links.notes, &links.meetings)?;
    let total = nodes.len();
    let terms = crate::search::related_terms("", instruction).into_keys().collect();
    let notes: HashMap<_, _> = workspace.notes.iter().map(|note| (note.id.as_str(), note)).collect();
    let connected: HashSet<_> = links.generated.iter().filter(|edge| !edge.deleted)
        .flat_map(|edge| [edge.pair.0.as_str(), edge.pair.1.as_str()]).collect();
    let mut ranked_notes = Vec::new();
    let mut ranked_meetings = Vec::new();
    for node in &nodes {
        let title_score = score(&terms, &node.title, "");
        let body_score = if matches!(node.kind, Kind::Note) {
            score(&terms, "", clipped(&notes[node.material_id].text, 12_000))
        } else { 0 };
        let entry = (title_score * 3 + body_score, connected.contains(node.id.as_str()), node.updated, node);
        match node.kind {
            Kind::Note => ranked_notes.push(entry),
            Kind::Meeting => ranked_meetings.push(entry),
        }
    }
    let rank = |a: &(usize, bool, f64, &Node<'_>), b: &(usize, bool, f64, &Node<'_>)| {
        b.0.cmp(&a.0).then_with(|| {
            if instruction.is_empty() {
                b.2.total_cmp(&a.2).then_with(|| b.1.cmp(&a.1))
            } else {
                b.1.cmp(&a.1).then_with(|| b.2.total_cmp(&a.2))
            }
        }).then_with(|| a.3.id.cmp(&b.3.id))
    };
    ranked_notes.sort_by(rank);
    ranked_meetings.sort_by(rank);
    let mut meeting_candidates = ranked_meetings.into_iter().take(MEETING_LIMIT);
    let mut ranked_meetings = Vec::new();
    let mut evidence = BTreeMap::new();
    for mut entry in meeting_candidates.by_ref() {
        let node = entry.3;
        let Some(item) = meeting_evidence(root, folder, node, &terms)? else { continue; };
        entry.0 += item.score;
        evidence.insert(node.id.as_str(), item);
        ranked_meetings.push(entry);
        // An automatic build already knows the order without transcript text.
        // Find its first available meeting now and read the rest on selection.
        if instruction.is_empty() { break; }
    }
    ranked_meetings.extend(meeting_candidates);
    ranked_meetings.sort_by(rank);

    // Keep at least one note and one meeting when both are eligible. The
    // remaining slots are ranked together against the current instruction.
    let first_note = ranked_notes.first().copied();
    let first_meeting = ranked_meetings.first().copied();
    let mut remainder: Vec<_> = ranked_notes.into_iter().skip(1).chain(ranked_meetings.into_iter().skip(1)).collect();
    remainder.sort_by(rank);
    let mut blocked = links.suppressions;
    let mut known = originals.clone();
    known.extend(potential.iter().cloned());
    for edge in &links.generated {
        known.insert(edge.pair.clone());
        if edge.deleted && instruction.is_empty() { blocked.insert(edge.pair.clone()); }
    }
    known.extend(blocked.iter().cloned());
    let mut selected: Vec<&str> = Vec::new();
    let mut pair_count = 0;
    let mut proofs = BTreeMap::new();
    let mut materials = Vec::new();
    for (_, _, _, node) in first_note.into_iter().chain(first_meeting).chain(remainder) {
        if materials.len() == MATERIAL_LIMIT { break; }
        let additional = selected.iter().filter(|other| {
            let (a, b) = ordered_pair(&node.id, other);
            known.contains(&(a.to_owned(), b.to_owned()))
        }).count();
        if pair_count + additional > CONTEXT_PAIR_LIMIT { continue; }
        let (title, excerpt) = match node.kind {
            Kind::Note => {
                let note = notes[node.material_id];
                let text = if instruction.is_empty() { note.text.as_str() } else {
                    note.text.lines().max_by_key(|line| score(&terms, "", clipped(line, 420))).unwrap_or(&note.text)
                };
                (clipped(&node.title, 180).to_owned(), clipped(text.trim(), 420).to_owned())
            }
            Kind::Meeting => {
                let MeetingEvidence { excerpt, proof, .. } = match evidence.remove(node.id.as_str()) {
                    Some(item) => item,
                    None => match meeting_evidence(root, folder, node, &terms)? {
                        Some(item) => item,
                        None => continue,
                    },
                };
                let title = proof.title.clone();
                proofs.insert(node.material_id.to_owned(), proof);
                (title, excerpt)
            }
        };
        if title.is_empty() && excerpt.is_empty() { continue; }
        pair_count += additional;
        selected.push(&node.id);
        materials.push(Material { id: node.id.clone(), kind: node.kind, title, excerpt });
    }
    let shown: HashSet<_> = selected.into_iter().collect();
    let visible = |pair: &Pair| shown.contains(pair.0.as_str()) && shown.contains(pair.1.as_str());
    confirm_meeting_pairs(root, folder, &shown, refs, &mut originals)?;
    originals.retain(visible);
    // Keep saved references under manual control even when their fragments are stale.
    for pair in potential {
        if !originals.contains(&pair) { blocked.insert(pair); }
    }
    blocked.retain(visible);
    let existing: BTreeMap<_, _> = links.generated.into_iter().filter(|edge| visible(&edge.pair))
        .map(|edge| (edge.pair.clone(), edge)).collect();
    let snapshot = hash(&json!({
        "folderID": folder, "instruction": instruction, "workspaceRevision": workspace_revision, "kbRevision": links.revision,
        "grants": grants.iter().collect::<Vec<_>>(), "materials": materials, "meetingProofs": proofs,
        "originals": originals, "existing": existing.values().collect::<Vec<_>>(), "blocked": blocked,
    }))?;
    Ok(Capture { snapshot, workspace_revision, kb_revision: links.revision, grants,
        materials, meetings: proofs, originals, existing, blocked, total })
}

fn file_digest(path: &Path, limit: u64) -> Result<String> {
    let file = crate::platform_fs::open_read(path)?;
    let metadata = file.metadata()?;
    ensure!(metadata.is_file() && metadata.len() <= limit, "{STALE}");
    let mut file = file.take(limit + 1);
    let mut digest = Sha256::new();
    let mut bytes = [0; 16 * 1024];
    let mut total = 0;
    loop {
        let size = file.read(&mut bytes)?;
        if size == 0 { break; }
        digest.update(&bytes[..size]);
        total += size as u64;
    }
    ensure!(total <= limit, "{STALE}");
    Ok(format!("{:x}", digest.finalize()))
}

fn summary_digest(directory: &Path) -> Result<Option<String>> {
    let path = directory.join("summary.json");
    match fs::symlink_metadata(&path) {
        Ok(_) => Ok(Some(file_digest(&path, 8 * 1_048_576)?)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

// Follow the correction coordinator's notes-before-meetings lock order.
// Retain the meeting locks across the transaction committing the approved edits.
fn verified_meetings(root: &Path, capture: &Capture) -> Result<Vec<File>> {
    let mut locks = Vec::with_capacity(capture.meetings.len());
    for (id, proof) in &capture.meetings {
        let directory = crate::storage::meeting_directory(root, id)?;
        locks.push(crate::storage::meeting_lock(&directory)?);
        let metadata = crate::storage::regular_json_limited(&directory.join("meta.json"), 1_048_576)?;
        ensure!(metadata["id"] == id.as_str() && metadata["libraryKind"] != "cards"
            && matches!(metadata["status"].as_str(), Some("ready" | "transcribed"))
            && clipped(metadata["title"].as_str().unwrap_or("Встреча"), 180) == proof.title
            && file_digest(&directory.join("transcript.json"), 64 * 1_048_576)? == proof.transcript, "{STALE}");
        ensure!(summary_digest(&directory)? == proof.summary, "{STALE}");
    }
    Ok(locks)
}

fn check_capture(root: &Path, connection: &Connection, capture: &Capture) -> Result<WorkspaceSnapshot> {
    check_current(root, connection, capture.workspace_revision, capture.kb_revision, &capture.grants).context(STALE)
}

fn expose_context(root: &Path, input: &Value) -> Result<Value> {
    let folder = folder_scope(input)?;
    let instruction = instruction(input)?;
    let capture = capture(root, folder, instruction)?;
    verify_current_capture(root, &capture)?;
    let mut existing: Vec<_> = capture.originals.iter().map(|pair| {
        json!({"sourceID": pair.0, "targetID": pair.1, "relation": "manual", "reason": ""})
    }).collect();
    existing.extend(capture.existing.values().filter(|edge| !edge.deleted && !capture.originals.contains(&edge.pair)
        && !capture.blocked.contains(&edge.pair)).map(Edge::projection));
    Ok(json!({"snapshot": capture.snapshot, "folderID": folder, "instruction": instruction,
        "materials": capture.materials, "existing": existing, "total": capture.total,
        "blocked": capture.blocked.iter().map(pair_json).collect::<Vec<_>>()}))
}

fn verify_current_capture(root: &Path, capture: &Capture) -> Result<()> {
    let directory = crate::infrastructure::workspace_files::directory(root)?;
    let _lock = crate::infrastructure::workspace_files::lock(&directory)?;
    let connection = open(&directory)?;
    check_capture(root, &connection, capture)?;
    let _meetings = verified_meetings(root, capture).context(STALE)?;
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Endpoints {
    #[serde(rename = "sourceID")]
    source: String,
    #[serde(rename = "targetID")]
    target: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Addition {
    #[serde(rename = "sourceID")]
    source: String,
    #[serde(rename = "targetID")]
    target: String,
    relation: Relation,
    reason: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Changes {
    additions: Vec<Addition>,
    removals: Vec<Endpoints>,
}

#[derive(Default)]
struct ValidChanges {
    additions: BTreeMap<Pair, (Relation, String)>,
    removals: BTreeSet<Pair>,
}

impl ValidChanges {
    fn projection(&self) -> Value {
        let additions: Vec<_> = self.additions.iter().map(|(pair, (relation, reason))| {
            json!({"sourceID": pair.0, "targetID": pair.1, "relation": relation, "reason": reason})
        }).collect();
        json!({"additions": additions, "removals": self.removals.iter().map(pair_json).collect::<Vec<_>>()})
    }
}

fn validate(capture: &Capture, input: &Value, correction: bool) -> Result<ValidChanges> {
    ensure!(input["snapshot"].as_str() == Some(&capture.snapshot), "{STALE}");
    let changes = Changes::deserialize(&input["changes"]).context("Некорректные изменения графа")?;
    ensure!(changes.additions.len() <= CHANGE_LIMIT && changes.removals.len() <= CHANGE_LIMIT,
        "Слишком много изменений графа");
    ensure!(correction || changes.removals.is_empty(), "Автоматическое построение сохраняет существующие связи");
    let selected: HashSet<_> = capture.materials.iter().map(|item| item.id.as_str()).collect();
    let eligible = |pair: &Pair| {
        selected.contains(pair.0.as_str()) && selected.contains(pair.1.as_str())
            && !capture.originals.contains(pair) && !capture.blocked.contains(pair)
    };
    let mut valid = ValidChanges::default();
    for addition in changes.additions {
        let pair = normalize_pair(addition.source, addition.target)?;
        let reason = addition.reason.trim();
        ensure!(!reason.is_empty() && reason.len() <= REASON_LIMIT && !reason.contains('\0'), "Некорректное объяснение связи графа");
        ensure!(eligible(&pair) && capture.existing.get(&pair).is_none_or(|edge| edge.deleted),
            "Эту связь графа нельзя добавить");
        ensure!(valid.additions.insert(pair, (addition.relation, reason.to_owned())).is_none(), "Повторная связь графа");
    }
    for removal in changes.removals {
        let pair = normalize_pair(removal.source, removal.target)?;
        ensure!(eligible(&pair) && !valid.additions.contains_key(&pair)
            && capture.existing.get(&pair).is_some_and(|edge| !edge.deleted), "Эту связь графа нельзя удалить");
        ensure!(valid.removals.insert(pair), "Повторная связь графа");
    }
    Ok(valid)
}

fn preview(root: &Path, input: &Value) -> Result<Value> {
    let folder = folder_scope(input)?;
    let instruction = instruction(input)?;
    let capture = capture(root, folder, instruction)?;
    let changes = validate(&capture, input, !instruction.is_empty())?;
    verify_current_capture(root, &capture)?;
    Ok(json!({"snapshot": capture.snapshot, "folderID": folder, "instruction": instruction, "total": capture.total,
        "materials": capture.materials.iter().map(Material::for_review).collect::<Vec<_>>(), "changes": changes.projection()}))
}

#[derive(Serialize, Deserialize)]
struct History {
    #[serde(rename = "folderID")]
    folder_id: Option<String>,
    rows: Vec<Option<Edge>>,
}

fn history(folder: Option<&str>, rows: Vec<Option<Edge>>) -> Result<Value> {
    Ok(serde_json::to_value(History { folder_id: folder.map(str::to_owned), rows })?)
}

fn store_edge(transaction: &Transaction<'_>, edge: &Edge) -> Result<()> {
    transaction.execute(
        "INSERT INTO kb_graph_ai_edges VALUES(?1,?2,?3,?4,?5,?6)
         ON CONFLICT(source_id,target_id) DO UPDATE SET relation=excluded.relation,reason=excluded.reason,
             deleted=excluded.deleted,revision=excluded.revision",
        params![edge.pair.0, edge.pair.1, edge.relation.text(), edge.reason, edge.deleted, edge.revision],
    )?;
    Ok(())
}

fn receipt(result: &Value) -> Result<Value> {
    ensure!(result["redacted"] != true, "Материалы графа больше недоступны");
    Ok(json!({"operationID": result["operationID"], "added": result["added"], "removed": result["removed"]}))
}

fn previously_applied(root: &Path, input: &Value, id: &str) -> Result<Option<Value>> {
    let directory = crate::infrastructure::workspace_files::directory(root)?;
    let _lock = crate::infrastructure::workspace_files::lock(&directory)?;
    let connection = open(&directory)?;
    if !has_extension(&connection)? { return Ok(None); }
    replay(&connection, id, &request_hash(input)?)?.as_ref().map(receipt).transpose()
}

fn record_edit(transaction: &Transaction<'_>, workspace: &WorkspaceSnapshot, revision: u64,
               input: &Value, kind: &str, before: &Value, after: &Value, added: usize, removed: usize) -> Result<Value> {
    let id = operation_id(input)?;
    let (workspace_revision, _, _) = advance(transaction, workspace, revision, id, kind)?;
    let result = json!({"operationID": id, "workspaceRevision": workspace_revision, "added": added, "removed": removed});
    record(transaction, input, kind, before, after, &result)?;
    receipt(&result)
}

fn apply(root: &Path, input: &Value) -> Result<Value> {
    let folder = folder_scope(input)?;
    let instruction = instruction(input)?;
    let id = operation_id(input)?;
    if let Some(result) = previously_applied(root, input, id)? { return Ok(result); }
    let proposal = capture(root, folder, instruction).and_then(|capture| {
        let changes = validate(&capture, input, !instruction.is_empty())?;
        Ok((capture, changes))
    });
    let (capture, changes) = match proposal {
        Ok(proposal) => proposal,
        Err(error) => return previously_applied(root, input, id)?.ok_or(error),
    };
    ensure!(!changes.additions.is_empty() || !changes.removals.is_empty(), "Нет изменений графа");

    let directory = crate::infrastructure::workspace_files::directory(root)?;
    let _lock = crate::infrastructure::workspace_files::lock(&directory)?;
    crate::infrastructure::corrections::recover_notes_transaction(&directory)?;
    let mut connection = open(&directory)?;
    if has_extension(&connection)? {
        if let Some(result) = replay(&connection, id, &request_hash(input)?)? { return receipt(&result); }
    }
    let workspace = check_capture(root, &connection, &capture)?;
    let _meetings = verified_meetings(root, &capture).context(STALE)?;
    migrate(&mut connection, &directory, &workspace)?;
    let (_, revision, _) = state(&connection)?;
    let next = i64::try_from(revision)?.checked_add(1).context("Слишком большая ревизия базы знаний")?;
    let transaction = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    transaction.execute_batch(TABLE)?;
    let count: i64 = transaction.query_row("SELECT COUNT(*) FROM kb_graph_ai_edges", [], |row| row.get(0))?;
    let created = changes.additions.keys().filter(|pair| !capture.existing.contains_key(*pair)).count();
    ensure!(count.saturating_add(created as i64) <= 10_000, "Достигнут предел сохранённых связей графа");
    let mut before = Vec::new();
    let mut after = Vec::new();
    for (pair, (relation, reason)) in &changes.additions {
        let edge = Edge { pair: pair.clone(), relation: *relation, reason: reason.clone(), deleted: false, revision: next };
        store_edge(&transaction, &edge)?;
        before.push(capture.existing.get(pair).cloned());
        after.push(Some(edge));
    }
    for pair in &changes.removals {
        let original = capture.existing.get(pair).context(STALE)?;
        let edge = Edge { deleted: true, revision: next, ..original.clone() };
        store_edge(&transaction, &edge)?;
        before.push(Some(original.clone()));
        after.push(Some(edge));
    }
    let result = record_edit(&transaction, &workspace, revision, input, APPLY,
        &history(folder, before)?, &history(folder, after)?, changes.additions.len(), changes.removals.len())?;
    transaction.commit()?;
    Ok(result)
}

fn undo(root: &Path, input: &Value) -> Result<Value> {
    let folder = folder_scope(input)?;
    let id = operation_id(input)?;
    let target = required_string(input, "targetOperationID")?;
    ensure!(Uuid::parse_str(target).is_ok() && id != target, "Некорректный идентификатор отмены графа");
    let directory = crate::infrastructure::workspace_files::directory(root)?;
    let _lock = crate::infrastructure::workspace_files::lock(&directory)?;
    crate::infrastructure::corrections::recover_notes_transaction(&directory)?;
    let mut connection = open(&directory)?;
    ensure!(has_extension(&connection)? && enabled_anywhere(root)?, "Изменение графа больше недоступно");
    let workspace = read_snapshot(&connection)?.context(STALE)?;
    migrate(&mut connection, &directory, &workspace)?;
    if let Some(result) = replay(&connection, id, &request_hash(input)?)? { return receipt(&result); }
    let (before, after): (String, String) = connection.query_row(
        "SELECT before_value,after_value FROM kb_operations WHERE operation_id=?1 AND kind=?2 AND undone=0",
        params![target, APPLY], |row| Ok((row.get(0)?, row.get(1)?)),
    ).optional()?.context("Изменение графа больше недоступно")?;
    let before: History = serde_json::from_str(&before)?;
    let after: History = serde_json::from_str(&after)?;
    ensure!(before.folder_id.as_deref() == folder && after.folder_id.as_deref() == folder
        && before.rows.len() == after.rows.len() && !after.rows.is_empty(), "Область отмены графа изменилась");

    let data: NotesWorkspace = NotesWorkspace::deserialize(&workspace.value)?;
    let meetings = crate::storage::list_meetings(root)?;
    let (nodes, _) = catalog(root, folder, &data, &meetings)?;
    let visible: HashSet<_> = nodes.iter().map(|node| node.id.as_str()).collect();
    let note_links = list_links(&connection)?;
    let meeting_links = list_meeting_links(&connection, None)?;
    let (mut original, possible_original, _) = original_pairs(&data, &nodes, &note_links, &meeting_links)?;
    original.extend(possible_original);
    original.extend(manual_suppressions(&connection)?);
    let current: BTreeMap<_, _> = edges(&connection)?.into_iter().map(|edge| (edge.pair.clone(), edge)).collect();
    let (_, revision, _) = state(&connection)?;
    let next = i64::try_from(revision)?.checked_add(1).context("Слишком большая ревизия базы знаний")?;
    let transaction = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut restored = Vec::new();
    let mut added = 0;
    let mut removed = 0;
    for (previous, applied) in before.rows.into_iter().zip(&after.rows) {
        let applied = applied.as_ref().context("Изменение графа больше недоступно")?;
        let pair = &applied.pair;
        ensure!(current.get(pair) == Some(applied) && visible.contains(pair.0.as_str()) && visible.contains(pair.1.as_str())
            && !original.contains(pair), "Связи изменились после построения. Отмена недоступна.");
        match previous {
            Some(previous) => {
                ensure!(previous.pair == *pair, "Повреждена история графа");
                let edge = Edge { revision: next, ..previous };
                if edge.deleted { removed += 1; } else { added += 1; }
                store_edge(&transaction, &edge)?;
                restored.push(Some(edge));
            }
            None => {
                transaction.execute("DELETE FROM kb_graph_ai_edges WHERE source_id=?1 AND target_id=?2", params![pair.0, pair.1])?;
                removed += 1;
                restored.push(None);
            }
        }
    }
    ensure!(transaction.execute("UPDATE kb_operations SET undone=1 WHERE operation_id=?1 AND undone=0", [target])? == 1,
        "Операция уже отменена");
    let saved: String = transaction.query_row(
        "SELECT payload FROM operation_receipts WHERE namespace='knowledge' AND operation_id=?1",
        [target], |row| row.get(0),
    )?;
    let mut saved: Value = serde_json::from_str(&saved)?;
    saved["result"]["undone"] = json!(true);
    transaction.execute("UPDATE operation_receipts SET payload=?1 WHERE namespace='knowledge' AND operation_id=?2",
        params![serde_json::to_string(&saved)?, target])?;
    let result = record_edit(&transaction, &workspace, revision, input, UNDO,
        &serde_json::to_value(after)?, &history(folder, restored)?, added, removed)?;
    transaction.commit()?;
    Ok(result)
}

pub(in super::super) fn dispatch(root: &Path, input: &Value, command: &str) -> Result<Value> {
    match command {
        "kb-graph-ai-context" => expose_context(root, input),
        "kb-graph-ai-preview" => preview(root, input),
        "kb-graph-ai-apply" => apply(root, input),
        "kb-graph-ai-undo" => undo(root, input),
        _ => bail!("Неизвестная команда графа"),
    }
}

#[cfg(all(test, unix))]
mod tests;
