//! Version 1 adapter for cards created before per-card provenance existed.
//! It recognizes actual historical writer signatures, never meeting membership
//! or an edit flag alone. Projection is read-only; writers may persist it only
//! alongside an already authorized card mutation under the meeting lock.
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{collections::HashSet, path::Path};
use uuid::{Uuid, Variant};

pub(super) struct LegacyContext {
    meeting_id: Option<String>,
    generated: bool,
    imported: bool,
    imported_source_ids: HashSet<String>,
    voice_operation: Option<String>,
}

impl LegacyContext {
    pub(super) fn load(directory: &Path, meta: &Value, summary: &Value) -> Self {
        let imported = meta["libraryKind"] == "cards"
            && meta["source"] == "cards.tsv"
            && summary["provider"] == "import"
            && summary["model"] == "text-deck";
        // cards.tsv is the immutable normalized deck written by the importer.
        // An edited imported card keeps that original deterministic identifier.
        // An absent/unsafe/corrupt source contributes no evidence and never
        // prevents the existing summary from remaining readable.
        let imported_source_ids = if imported {
            super::read(&directory.join("cards.tsv"))
                .ok()
                .and_then(|text| super::parse(&text, None).ok())
                .map(|parsed| {
                    parsed.cards.iter()
                        .filter_map(|card| card["id"].as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_default()
        } else {
            HashSet::new()
        };
        let voice_operation = if meta["libraryKind"] == "cards"
            && meta["source"] == "voice-cards.txt"
            && summary["provider"] == "voice"
            && summary["model"] == "voice-command"
        {
            meta["voiceOperationID"].as_str()
                .filter(|id| canonical_uuid_v4(id))
                .map(str::to_owned)
        } else {
            None
        };
        Self {
            meeting_id: meta["id"].as_str().map(str::to_owned),
            generated: matches!(summary["provider"].as_str(), Some("local" | "cloud"))
                && summary["model"].as_str().is_some_and(|model| !model.is_empty()),
            imported,
            imported_source_ids,
            voice_operation,
        }
    }

    pub(super) fn project_v1(&self, card: &Value) -> Value {
        let mut projected = card.clone();
        if let Some(origin) = self.derive_v1(card) {
            projected["creationOrigin"] = json!(origin);
        }
        projected
    }

    fn derive_v1(&self, card: &Value) -> Option<&'static str> {
        // Explicit unknown, null, known and future values all remain canonical.
        if card.get("creationOrigin").is_some()
            || !super::workspace::valid_card(card)
            || !matches!(card["kind"].as_str(), Some("phrase" | "concept"))
        {
            return None;
        }
        let id = card["id"].as_str()?;
        if self.imported && (self.imported_source_ids.contains(id) || id == import_id(card)) {
            return Some("imported");
        }
        // The historical card-save writer exclusively issued UUIDv4 IDs,
        // integer editedAt, empty context and no transcript references. AI
        // editing also sets editedAt, but retains its non-UUID generated ID.
        if canonical_uuid_v4(id)
            && card["editedAt"].as_i64().is_some_and(|at| at > 0)
            && card["context"] == ""
            && card["segmentIDs"].as_array().is_some_and(Vec::is_empty)
        {
            return Some("manual");
        }
        if let Some(operation) = &self.voice_operation {
            if let Some(index) = id.strip_prefix(&format!("voice-{operation}-"))
                .and_then(|value| value.parse::<u8>().ok())
            {
                if index < 20 && id == format!("voice-{operation}-{index}") {
                    return Some("ai");
                }
            }
        }
        if self.generated
            && !card["context"].as_str()?.trim().is_empty()
            && card["segmentIDs"].as_array().is_some_and(|ids| !ids.is_empty())
        {
            let meeting = self.meeting_id.as_deref()?;
            let input = format!("{meeting}{}", card["front"].as_str()?.to_lowercase().trim());
            let expected = format!("{:x}", Sha256::digest(input.as_bytes()));
            if id == &expected[..24] {
                return Some("ai");
            }
        }
        None
    }
}

fn canonical_uuid_v4(id: &str) -> bool {
    Uuid::parse_str(id).is_ok_and(|uuid| {
        uuid.get_version_num() == 4
            && uuid.get_variant() == Variant::RFC4122
            && uuid.to_string() == id
    })
}
fn import_id(card: &Value) -> String {
    let bytes = serde_json::to_vec(&json!([card["front"], card["back"], card["context"]])).unwrap_or_default();
    format!("import-{:x}", Sha256::digest(bytes))
}

#[cfg(test)]
mod tests;
