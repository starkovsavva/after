//! A bounded view of saved links between openable notes and meetings.
use super::*;
use crate::ai_config::FeatureResolver;
use crate::domain::workspace::NotesWorkspace;
use serde::Serialize;
use std::collections::{HashMap, HashSet};

pub(super) mod ai;

const NODE_LIMIT: usize = 240;

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Note,
    Meeting,
}

#[derive(Serialize)]
struct Node<'a> {
    id: String,
    #[serde(rename = "materialID")]
    material_id: &'a str,
    title: String,
    kind: Kind,
    #[serde(skip)]
    updated: f64,
}

impl<'a> Node<'a> {
    fn new(kind: Kind, material_id: &'a str, title: &str, updated: f64) -> Self {
        let prefix = match kind {
            Kind::Note => "note",
            Kind::Meeting => "meeting",
        };
        Self {
            id: format!("{prefix}:{material_id}"),
            material_id,
            title: title.chars().take(300).collect(),
            kind,
            updated,
        }
    }
}

struct CanonicalLinks {
    workspace: WorkspaceSnapshot,
    revision: Option<u64>,
    notes: Vec<Value>,
    meetings: Vec<Value>,
    generated: Vec<ai::Edge>,
    suppressions: BTreeSet<Pair>,
}

type Pair = (String, String);

fn visible_nodes<'a>(mut nodes: Vec<Node<'a>>, confirmed: &BTreeSet<Pair>, possible: &BTreeSet<Pair>) -> Vec<Node<'a>> {
    nodes.sort_by(|first, second| second.updated.total_cmp(&first.updated).then_with(|| first.id.cmp(&second.id)));
    if nodes.len() <= NODE_LIMIT { return nodes; }
    let ages: HashMap<_, _> = nodes.iter().enumerate().map(|(index, node)| (node.id.as_str(), index)).collect();
    let mut selected = HashSet::new();
    // Keep both ends together and give known links priority over fragment
    // references that still need to be checked against the current recording.
    for pairs in [confirmed, possible] {
        let mut by_recency: Vec<_> = pairs.iter().map(|(first, second)| {
            let a = ages[first.as_str()];
            let b = ages[second.as_str()];
            (a.min(b), a.max(b))
        }).collect();
        by_recency.sort_unstable();
        for (first, second) in by_recency {
            let missing = usize::from(!selected.contains(&first)) + usize::from(!selected.contains(&second));
            if selected.len() + missing <= NODE_LIMIT { selected.extend([first, second]); }
        }
    }
    for index in 0..nodes.len() {
        if selected.len() == NODE_LIMIT { break; }
        selected.insert(index);
    }
    nodes.into_iter().enumerate().filter_map(|(index, node)| selected.contains(&index).then_some(node)).collect()
}

fn canonical_links(root: &Path) -> Result<CanonicalLinks> {
    let directory = crate::infrastructure::workspace_files::directory(root)?;
    let _lock = crate::infrastructure::workspace_files::lock(&directory)?;
    crate::infrastructure::corrections::recover_notes_transaction(&directory)?;
    let mut connection = open(&directory)?;
    let workspace = initialize(&mut connection, &directory)?;
    ensure!(enabled_anywhere(root)?, "Включите базу знаний в настройках");
    // A library with only note attachments need not initialize the KB extension.
    if !has_extension(&connection)? {
        return Ok(CanonicalLinks { workspace, revision: None, notes: vec![], meetings: vec![],
            generated: vec![], suppressions: BTreeSet::new() });
    }
    // Reconcile legacy deletions before exposing any saved edges.
    migrate(&mut connection, &directory, &workspace)?;
    let (_, revision, _) = state(&connection)?;
    Ok(CanonicalLinks {
        workspace,
        revision: Some(revision),
        notes: list_links(&connection)?,
        meetings: list_meeting_links(&connection, None)?,
        generated: ai::edges(&connection)?,
        suppressions: ai::manual_suppressions(&connection)?,
    })
}

fn folder_scope(input: &Value) -> Result<Option<&str>> {
    match input.get("folderID") {
        None | Some(Value::Null) => Ok(None),
        Some(value) => Ok(Some(value.as_str().filter(|id| identifier(id)).context("Некорректная область графа")?)),
    }
}

type Grants = BTreeMap<Option<String>, bool>;

fn catalog<'a>(root: &Path, folder: Option<&str>, workspace: &'a NotesWorkspace,
               meetings: &'a [Value]) -> Result<(Vec<Node<'a>>, Grants)> {
    let profiles = FeatureResolver::new(root)?;
    if let Some(id) = folder {
        ensure!(profiles.features_for(&json!({"folderID":id}))?.knowledge_base,
            "База знаний выключена в этой папке");
    }
    let mut grants = BTreeMap::new();
    let mut allowed = |actual: Option<&str>| -> Result<bool> {
        if folder.is_some() && folder != actual { return Ok(false); }
        if let Some(&enabled) = grants.get(&actual.map(str::to_owned)) { return Ok(enabled); }
        let enabled = profiles.features_for(&json!({"folderID":actual}))?.knowledge_base;
        grants.insert(actual.map(str::to_owned), enabled);
        Ok(enabled)
    };
    let meeting_folders: HashMap<_, _> = workspace.contexts.iter()
        .map(|context| (context.meeting_id.as_str(), context.folder_id.as_deref()))
        .collect();
    let meeting_folder = |id: &str| meeting_folders.get(id).copied().flatten();
    let mut nodes = Vec::new();
    for note in &workspace.notes {
        if note.kind != "note" || note.trashed_at.is_some() { continue; }
        let actual = note.folder_id.as_deref().or_else(|| note.meeting_id.as_deref().and_then(meeting_folder));
        if !allowed(actual)? { continue; }
        let title = if note.title.trim().is_empty() {
            note.text.lines().find(|line| !line.trim().is_empty()).unwrap_or_default()
        } else { note.title.as_str() };
        nodes.push(Node::new(Kind::Note, &note.id, title, note.updated_at));
    }
    for meeting in meetings {
        let id = required_string(meeting, "id")?;
        if meeting["libraryKind"] == "cards" ||
            !matches!(meeting["status"].as_str(), Some("ready" | "transcribed")) ||
            !allowed(meeting_folder(id))? { continue; }
        nodes.push(Node::new(Kind::Meeting, id, required_string(meeting, "title")?,
            meeting["createdAt"].as_f64().unwrap_or_default()));
    }

    Ok((nodes, grants))
}

type MeetingRefs<'a> = BTreeMap<&'a str, Vec<(&'a str, &'a Value)>>;

fn original_pairs<'a>(workspace: &'a NotesWorkspace, nodes: &[Node<'_>],
                      note_links: &[Value], meeting_links: &'a [Value])
    -> Result<(BTreeSet<Pair>, BTreeSet<Pair>, MeetingRefs<'a>)> {
    let note_ids: HashSet<_> = nodes.iter().filter(|node| matches!(node.kind, Kind::Note)).map(|node| node.material_id).collect();
    let meeting_ids: HashSet<_> = nodes.iter().filter(|node| matches!(node.kind, Kind::Meeting)).map(|node| node.material_id).collect();
    let mut pairs = BTreeSet::new();
    for note in &workspace.notes {
        if let Some(meeting) = note.meeting_id.as_deref().filter(|id| meeting_ids.contains(id)) {
            if note_ids.contains(note.id.as_str()) {
                let pair = (format!("meeting:{meeting}"), format!("note:{}", note.id));
                pairs.insert(pair);
            }
        }
    }
    for link in note_links {
        if link["deleted"] == true { continue; }
        let from = required_string(link, "fromID")?;
        let to = required_string(link, "toID")?;
        if from == to || !note_ids.contains(from) || !note_ids.contains(to) { continue; }
        let (first, second) = if from < to { (from, to) } else { (to, from) };
        let pair = (format!("note:{first}"), format!("note:{second}"));
        pairs.insert(pair);
    }
    let mut possible = BTreeSet::new();
    let mut saved_meeting_refs = BTreeMap::<&str, Vec<(&str, &Value)>>::new();
    for link in meeting_links {
        if link["deleted"] == true { continue; }
        let note = required_string(link, "noteID")?;
        let meeting = required_string(&link["sourceRef"], "meetingID")?;
        if !note_ids.contains(note) || !meeting_ids.contains(meeting) { continue; }
        let pair = (format!("meeting:{meeting}"), format!("note:{note}"));
        if pairs.contains(&pair) { continue; }
        possible.insert(pair);
        saved_meeting_refs.entry(meeting).or_default().push((note, &link["sourceRef"]));
    }

    Ok((pairs, possible, saved_meeting_refs))
}

fn confirm_meeting_pairs(root: &Path, folder: Option<&str>, shown: &HashSet<&str>,
                         refs: MeetingRefs<'_>, pairs: &mut BTreeSet<Pair>) -> Result<()> {
    // Validate each linked meeting once, outside the notes lock. Legacy,
    // potential, and revoked excerpt matches cannot create a line in the graph.
    for (meeting, refs) in refs {
        let meeting_id = format!("meeting:{meeting}");
        if !shown.contains(meeting_id.as_str()) { continue; }
        let mut refs = refs.into_iter().map(|(note, source)| (format!("note:{note}"), source))
            .filter(|(note, _)| shown.contains(note.as_str())).peekable();
        if refs.peek().is_none() { continue; }
        let Ok((sources, _)) = crate::knowledge_meetings::snapshot(root, meeting, folder) else { continue; };
        let sources_by_route: HashMap<_, _> = sources.iter().map(|source| {
            ((source.kind.as_str(), source.segment_id, source.item_index), source)
        }).collect();
        for (note, saved) in refs {
            let kind = required_string(saved, "kind")?;
            let item_index = saved["itemIndex"].as_u64().and_then(|index| usize::try_from(index).ok());
            let route = (kind, saved["segmentID"].as_u64(), item_index);
            if sources_by_route.get(&route).is_some_and(|source| meeting_ref_matches(source, saved)) {
                pairs.insert((meeting_id.clone(), note));
            }
        }
    }
    Ok(())
}

fn check_current(root: &Path, connection: &Connection, workspace_revision: u64,
                 kb_revision: Option<u64>, grants: &Grants) -> Result<WorkspaceSnapshot> {
    let current = read_snapshot(connection)?.context("Библиотека больше недоступна")?;
    let current_revision = if has_extension(connection)? { Some(state(connection)?.1) } else { None };
    ensure!(current.revision == workspace_revision && current_revision == kb_revision,
        "База знаний изменилась. Обновите граф.");
    let current_profiles = FeatureResolver::new(root)?;
    for (folder_id, enabled) in grants {
        ensure!(current_profiles.features_for(&json!({"folderID":folder_id}))?.knowledge_base == *enabled,
            "База знаний изменилась. Обновите граф.");
    }
    Ok(current)
}

pub(super) fn read(root: &Path, input: &Value) -> Result<Value> {
    let folder = folder_scope(input)?;
    let CanonicalLinks {
        workspace: WorkspaceSnapshot { revision: workspace_revision, value, .. },
        revision: kb_revision,
        notes: note_links,
        meetings: meeting_links,
        generated,
        suppressions,
    } = canonical_links(root)?;
    let workspace: NotesWorkspace = serde_json::from_value(value)?;
    let meetings = crate::storage::list_meetings(root)?;
    let (nodes, grants) = catalog(root, folder, &workspace, &meetings)?;
    let (mut pairs, pending_manual, refs) = original_pairs(&workspace, &nodes, &note_links, &meeting_links)?;
    let mut possible = pending_manual.clone();
    let ids: HashSet<_> = nodes.iter().map(|node| node.id.as_str()).collect();
    for edge in &generated {
        if !edge.deleted && !suppressions.contains(&edge.pair)
            && ids.contains(edge.pair.0.as_str()) && ids.contains(edge.pair.1.as_str()) {
            possible.insert(edge.pair.clone());
        }
    }
    let total = nodes.len();
    let nodes = visible_nodes(nodes, &pairs, &possible);
    let shown: HashSet<_> = nodes.iter().map(|node| node.id.as_str()).collect();
    confirm_meeting_pairs(root, folder, &shown, refs, &mut pairs)?;
    let visible = |source: &str, target: &str| shown.contains(source) && shown.contains(target);
    let mut edges: Vec<_> = pairs.iter().filter(|(source, target)| visible(source, target))
        .map(|(source, target)| json!({"sourceID":source,"targetID":target})).collect();
    edges.extend(generated.iter().filter(|edge| !edge.deleted && !suppressions.contains(&edge.pair)
        && !pairs.contains(&edge.pair) && visible(&edge.pair.0, &edge.pair.1)).map(ai::Edge::projection));

    // Both endpoints and all saved links must come from the same workspace commit.
    let directory = crate::infrastructure::workspace_files::directory(root)?;
    let _lock = crate::infrastructure::workspace_files::lock(&directory)?;
    let connection = open(&directory)?;
    check_current(root, &connection, workspace_revision, kb_revision, &grants)?;
    // Undo must also honor saved manual references whose fragments cannot be shown.
    let undoable = |pair: &Pair| visible(&pair.0, &pair.1) && !suppressions.contains(pair)
        && !pairs.contains(pair) && !pending_manual.contains(pair);
    let mut result = json!({"nodes":nodes,"edges":edges,"total":total});
    if kb_revision.is_some() {
        if let Some(id) = ai::latest_operation(&connection, folder, &generated, undoable)? {
            result["lastAIOperationID"] = json!(id);
        }
    }
    Ok(result)
}
