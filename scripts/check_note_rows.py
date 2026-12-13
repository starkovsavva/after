#!/usr/bin/env python3
"""Check v1 -> v3 note storage with the 0.19.0 and 0.20.0 C libraries.

Run with --old-library OLD --new-library NEW. The new posle-engine is
expected alongside NEW unless --engine is given. Add --benchmark to measure
one-note saves on identical synthetic 50/500/5000-note fixtures instead.
Each C call runs in a fresh process. Only this parent uses Python SQLite.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import uuid


WORKER = r"""
import ctypes, sys, time
core = ctypes.CDLL(sys.argv[1])
core.posle_request.argtypes = [ctypes.c_char_p]
core.posle_request.restype = ctypes.c_void_p
core.posle_free_string.argtypes = [ctypes.c_void_p]
core.posle_free_string.restype = None
request = sys.stdin.buffer.read()
start = time.perf_counter_ns()
pointer = core.posle_request(request)
elapsed = time.perf_counter_ns() - start
if not pointer:
    raise RuntimeError("Null C ABI response")
try:
    sys.stdout.buffer.write(str(elapsed).encode() + b"\n" + ctypes.string_at(pointer))
finally:
    core.posle_free_string(pointer)
"""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def invoke(library: Path, root: Path, command: str, **fields) -> tuple[dict, float]:
    wire = json.dumps(dict(root=str(root), command=command, **fields), ensure_ascii=False).encode()
    process = subprocess.run(
        [sys.executable, "-I", "-B", "-c", WORKER, str(library)], input=wire,
        cwd=root, env={"HOME": str(root), "TMPDIR": str(root), "PATH": "/usr/bin:/bin"},
        capture_output=True, timeout=90, check=True,
    )
    elapsed, data = process.stdout.split(b"\n", 1)
    reply = json.loads(data)
    require(isinstance(reply.get("ok"), bool), f"Invalid {command} envelope")
    return reply, int(elapsed) / 1_000_000


def ok(library: Path, root: Path, command: str, **fields) -> dict:
    reply, _ = invoke(library, root, command, **fields)
    require(reply["ok"], f"{command} failed: {reply.get('error')}")
    return reply["value"]


def rejected(library: Path, root: Path, command: str, **fields) -> str:
    reply, _ = invoke(library, root, command, **fields)
    require(not reply["ok"] and bool(reply.get("error")), f"{command} must fail")
    return reply["error"]


@contextmanager
def database(root: Path):
    # mode=rw refuses to create an empty DB on a mistaken fixture path.
    uri = (root / "core.sqlite").as_uri() + "?mode=rw"
    with closing(sqlite3.connect(uri, uri=True)) as db:
        with db:
            db.execute("BEGIN")
            yield db


def fixture(root: Path, count: int) -> bytes:
    root.mkdir(mode=0o700)
    directory = root / "notes"
    directory.mkdir(mode=0o700)
    (root / "settings.json").write_text('{"features":{"tasks":true}}', encoding="utf-8")
    # Descending IDs expose accidental reconstruction in primary-key order.
    notes = [
        dict(id=f"n-{i:05d}", revision=1, createdAt=28.765573501586914, updatedAt=32.0,
             text=f"Синтетическая заметка {i} " + "local entry " * 12,
             futureNote={"id": i, "extra": ["текст", None, True]})
        for i in reversed(range(count))
    ]
    notes[count // 2]["attachments"] = [
        dict(id="scan", relativePath="notes/attachments/scan.txt", name="Scan",
             contentType="text/plain", extractedText="fixture", futureAttachment={"page": 7})
    ]
    data = {"notes": notes, "futureRoot": {"nested": [3, 5, 8], "notes": [{"id": "future"}]},
            "templates": [{"id": "t", "name": "Fixture", "body": "Body", "futureTemplate": 19}]}
    original = json.dumps(data, ensure_ascii=False, indent=2).encode()
    (directory / "workspace.json").write_bytes(original)
    return original


def checksum(value: dict) -> str:
    # The fixture uses finite, non-exponential numbers with the same shortest
    # representation in Python and serde_json. This is not a general JSON codec.
    data = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(data.encode()).hexdigest()


def snapshot(root: Path, version: int = 3) -> tuple[int, str, dict]:
    with database(root) as db:
        require(db.execute("PRAGMA user_version").fetchone() == (version,), f"Expected v{version}")
        require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "SQLite integrity")
        revision, fingerprint, raw = db.execute(
            "SELECT revision,fingerprint,payload FROM workspace_state WHERE singleton=1"
        ).fetchone()
        workspace = json.loads(raw)
        if version == 3:
            require(workspace.get("notes", []) == [], "Notes duplicated in header")
            rows = db.execute(
                "SELECT note_id,position,payload FROM workspace_note_rows ORDER BY position"
            )
            for expected, (key, position, payload) in enumerate(rows):
                require(position == expected, "Non-contiguous note positions")
                item = json.loads(payload)
                require(key == item["id"], "Row identity mismatch")
                workspace["notes"].append(item)
        require(checksum(workspace) == fingerprint, "Reconstructed workspace fingerprint mismatch")
        return revision, fingerprint, workspace


def related_rows(root: Path) -> dict:
    with database(root) as db:
        return {name: db.execute(f"SELECT * FROM {name} ORDER BY rowid").fetchall()
                for name in ("workspace_entities", "workspace_outbox", "workspace_outbox_deliveries",
                             "operation_receipts")}


def check_notes_list(legacy: dict, current: dict, series: list[dict]) -> None:
    # 0.20.0 exposes meetingSeries in its response. The persisted state
    # must still match exactly, including fields the old reader cannot show.
    require("meetingSeries" not in legacy, "Unexpected series field in v1 response")
    require(current == dict(legacy, meetingSeries=series), "Unexpected notes-list change across versions")


def check_migration(old: Path, new: Path, root: Path) -> dict:
    original = fixture(root, 9)
    target = ok(old, root, "notes-list")["notes"][4]
    # The old writer canonicalizes optional fields on first typed save.
    target = ok(old, root, "note-save", note=dict(target, text="Before upgrade"))
    before = snapshot(root, 1)
    related = related_rows(root)
    (root / "notes/workspace.json").write_bytes(original)
    legacy = ok(old, root, "notes-list")
    current = ok(new, root, "notes-list")
    check_notes_list(legacy, current, [])
    require(snapshot(root) == before and related_rows(root) == related, "Migration changed logical state")
    require((root / "notes/workspace.pre-sqlite.json").read_bytes() == original, "Legacy bytes changed")
    with database(root) as db:
        name, = db.execute("SELECT value FROM workspace_metadata WHERE key='preRowsBackup'").fetchone()
    require(Path(name).name == name, "Backup must be a local filename")
    backup = root / "notes" / name
    require(backup.is_file() and not backup.is_symlink(), "Missing pre-migration backup")
    with closing(sqlite3.connect(backup.as_uri() + "?mode=ro", uri=True)) as db:
        require(db.execute("PRAGMA user_version").fetchone() == (1,), "Backup is not v1")
        revision, digest, body = db.execute("SELECT revision,fingerprint,payload FROM workspace_state").fetchone()
        require((revision, digest, json.loads(body)) == before, "Backup does not match v1")
    for command, args in [("notes-list", {}), ("note-save", {"note": dict(target, text="Old writer")})]:
        error = rejected(old, root, command, **args)
        require("новой версией" in error, "Old writer was not stopped by the schema version")
    require(ok(new, root, "notes-list") == current, "Restart changed the migrated library")
    require(snapshot(root) == before and related_rows(root) == related, "Second open mutated state")
    return target


def install_probe(root: Path, version: int) -> None:
    # Trace committed physical row mutations, including a rewrite with identical
    # data. Measure changed JSON payloads, excluding SQLite pages, WAL and exports.
    tables = {"workspace_state": "singleton", "workspace_entities": "entity_id",
              "workspace_outbox": "event_id", "operation_receipts": "operation_id"}
    if version == 3:
        tables["workspace_note_rows"] = "note_id"
    with database(root) as db:
        db.execute("CREATE TABLE fixture_writes(name TEXT, op TEXT, key TEXT, bytes INTEGER)")
        for table, key in tables.items():
            for operation in ("INSERT", "UPDATE", "DELETE"):
                source = "OLD" if operation == "DELETE" else "NEW"
                size = "0"
                if table in ("workspace_state", "workspace_note_rows") and operation != "DELETE":
                    size = "length(CAST(NEW.payload AS BLOB))"
                    if operation == "UPDATE":
                        size = f"CASE WHEN NEW.payload = OLD.payload THEN 0 ELSE {size} END"
                db.execute(
                    f"CREATE TRIGGER fixture_{table}_{operation} AFTER {operation} ON {table} "
                    f"BEGIN INSERT INTO fixture_writes VALUES('{table}','{operation}',{source}.{key},{size}); END"
                )


def probe(root: Path, version: int, target: str) -> dict:
    with database(root) as db:
        changes = db.execute("SELECT name,op,key,bytes FROM fixture_writes").fetchall()
        db.execute("DELETE FROM fixture_writes")
    notes = [(op, key) for name, op, key, _ in changes if name == "workspace_note_rows"]
    require(notes == ([("UPDATE", target)] if version == 3 else []), f"Unexpected note writes: {notes[:5]}")
    for table in ("workspace_state", "workspace_entities", "workspace_outbox"):
        require(sum(1 for name, *_ in changes if name == table) == 1, f"Unexpected writes to {table}")
    return {"sql_rows": len(changes), "note_rows": len(notes), "payload_bytes": sum(row[3] for row in changes)}


def check_edit(new: Path, root: Path, target: dict) -> None:
    before, _, previous = snapshot(root)
    install_probe(root, 3)
    with ThreadPoolExecutor(max_workers=2) as pool:
        calls = [pool.submit(invoke, new, root, "note-save", note=dict(target, text=body))
                 for body in ("Winning Alpha", "Winning Beta")]
        results = [job.result()[0] for job in calls]
    winners = [reply["value"] for reply in results if reply["ok"]]
    require(len(winners) == 1, "CAS must allow exactly one writer")
    require("изменена" in next(reply["error"] for reply in results if not reply["ok"]), "Expected a CAS conflict")
    saved = winners[0]
    require(saved["revision"] == target["revision"] + 1, "Wrong note revision")
    probe(root, 3, target["id"])
    revision, _, value = snapshot(root)
    require(revision == before + 1, "Concurrent edits emitted more than one revision")
    require(json.loads((root / "notes/workspace.json").read_bytes()) == value, "Incorrect compatibility export")
    require(value["futureRoot"] == previous["futureRoot"] and value["templates"] == previous["templates"],
            "Unknown workspace/template fields changed")
    for old_note, note in zip(previous["notes"], value["notes"]):
        if note["id"] != saved["id"]:
            require(old_note == note, "Unrelated note changed")
        else:
            require(note["text"] == saved["text"] and old_note["futureNote"] == note["futureNote"]
                    and note["attachments"] == old_note["attachments"], "Unknown note/attachment data lost")
    with database(root) as db:
        event = json.loads(db.execute("SELECT payload FROM workspace_outbox WHERE revision=?", (revision,)).fetchone()[0])
        require([(row["kind"], row["id"], row["change"]) for row in event["changes"]]
                == [("note", saved["id"], "upsert")], "Outbox did not isolate the edited note")
    found = ok(new, root, "search", query="winning", scope="captured-notes")
    require(found["total"] == 1 and found["hits"][0]["noteRevision"] == saved["revision"], "Stale search")
    archived = ok(new, root, "note-trash", id=saved["id"], revision=saved["revision"])
    require(ok(new, root, "search", query="winning", scope="captured-notes")["total"] == 0, "Trashed note found")
    restored = ok(new, root, "note-restore", id=saved["id"], revision=archived["revision"])
    ok(new, root, "note-delete", id=saved["id"], revision=restored["revision"])
    remaining = [note for note in previous["notes"] if note["id"] != saved["id"]]
    require(snapshot(root)[2]["notes"] == remaining, "Deletion changed surviving note order or data")
    ok(new, root, "note-save", note=dict(id=saved["id"], createdAt=0, updatedAt=0, text="Reused ID"))
    recreated = snapshot(root)[2]["notes"][-1]
    require(recreated["id"] == saved["id"] and "futureNote" not in recreated, "Reused ID inherited deleted data")


def check_migration_rollback(old: Path, new: Path, root: Path) -> None:
    fixture(root, 4)
    legacy = ok(old, root, "notes-list")
    before = snapshot(root, 1)
    related = related_rows(root)
    with database(root) as db:
        db.execute("""CREATE TRIGGER fixture_fail_upgrade BEFORE UPDATE OF payload ON workspace_state
                      BEGIN SELECT RAISE(ABORT,'fixture-upgrade-aborted'); END""")
    for _ in range(2):
        error = rejected(new, root, "notes-list")
        require("fixture-upgrade-aborted" in error, f"Failed before reaching the migration trigger: {error}")
        require(len(list((root / "notes").glob("workspace-before-rows-*.sqlite"))) == 1,
                "Repeated failed upgrades duplicated the backup of the same state")
    require(snapshot(root, 1) == before and related_rows(root) == related, "Migration did not roll back")
    with database(root) as db:
        require(not db.execute("SELECT 1 FROM sqlite_master WHERE name='workspace_note_rows'").fetchall(),
                "Rolled-back migration left a partial table")
        db.execute("DROP TRIGGER fixture_fail_upgrade")
    # A legitimate v1 edit can land between a failed upgrade and the retry.
    target = ok(old, root, "note-save", note=dict(legacy["notes"][0], text="Saved after failed upgrade"))
    before = snapshot(root, 1)
    require(ok(new, root, "notes-list")["notes"][0] == target and snapshot(root) == before,
            "Upgrade retry lost a newer v1 write")


def check_first_upgrade(old: Path, new: Path, root: Path) -> None:
    directory = root / "notes"
    directory.mkdir(mode=0o700, parents=True)
    (directory / "workspace.json").write_text('{"folders":[],"futureData":{"notes":[1,2]}}', encoding="utf-8")
    ok(old, root, "notes-list")
    before = snapshot(root, 1)
    require("notes" not in before[2], "Fixture requires an absent notes key")
    ok(new, root, "notes-list")
    require(snapshot(root) == before, "Migration materialized an absent notes key")
    ok(new, root, "note-save", note=dict(id="first", createdAt=1, updatedAt=1, text="First"))
    require(snapshot(root)[2]["futureData"] == before[2]["futureData"], "Nested notes were replaced")

    race = root.parent / "race"
    fixture(race, 5)
    note = ok(old, race, "notes-list")["notes"][0]
    with ThreadPoolExecutor(max_workers=2) as pool:
        edit = pool.submit(invoke, old, race, "note-save", note=dict(note, text="Last edit by v1 writer"))
        migration = pool.submit(ok, new, race, "notes-list")
        result = edit.result()[0]
        migrated = migration.result()["notes"][0]
    # Whichever client acquires the shared lock first decides the outcome.
    if result["ok"]:
        require(migrated == result["value"], "First upgrade lost an acknowledged v1 edit")
    else:
        require("новой версией" in result["error"] and migrated == note, "Unexpected concurrent v1 refusal")
    require(ok(new, race, "notes-list")["notes"][0] == migrated, "Concurrent upgrade was not durable")
    snapshot(race)


def check_commit_rollback(new: Path, root: Path) -> None:
    root.mkdir(mode=0o700)
    (root / "settings.json").write_text('{"features":{"tasks":true}}', encoding="utf-8")
    require(not ok(new, root, "notes-list")["notes"], "New library was not empty")
    before = snapshot(root)
    related = related_rows(root)
    request = dict(title="Synthetic task", operationID=str(uuid.uuid4()))
    with database(root) as db:
        db.execute("""CREATE TRIGGER fixture_fail_commit AFTER INSERT ON workspace_outbox
                      BEGIN SELECT RAISE(ABORT,'fixture-outbox-aborted'); END""")
    error = rejected(new, root, "task-create", **request)
    require("fixture-outbox-aborted" in error, f"Failed before reaching the outbox: {error}")
    require(snapshot(root) == before and related_rows(root) == related, "Partial save survived outbox failure")
    with database(root) as db:
        db.execute("DROP TRIGGER fixture_fail_commit")
    result = ok(new, root, "task-create", **request)
    committed = snapshot(root)
    receipts = related_rows(root)
    require(committed[0] == before[0] + 1 and len(committed[2]["notes"]) == 1, "Task retry did not commit once")
    require(len(receipts["operation_receipts"]) == 1, "Task retry did not record its receipt")
    require(ok(new, root, "task-create", **request) == result, "Retry returned a different task")
    require(snapshot(root) == committed and related_rows(root) == receipts, "Replay changed committed state")
    # An existing-note edit uses a separate, incremental transaction.
    note = ok(new, root, "notes-list")["notes"][0]
    with database(root) as db:
        db.execute("""CREATE TRIGGER fixture_fail_edit AFTER INSERT ON workspace_outbox
                      BEGIN SELECT RAISE(ABORT,'fixture-edit-aborted'); END""")
    error = rejected(new, root, "note-save", note=dict(note, text="Must roll back"))
    require("fixture-edit-aborted" in error, f"Failed before reaching the outbox: {error}")
    require(snapshot(root) == committed and related_rows(root) == receipts, "Partial single-row edit")
    require(json.loads((root / "notes/workspace.json").read_bytes()) == committed[2], "Failed edit reached export")


def check_corruption(new: Path, root: Path) -> None:
    fixture(root, 4)
    legacy = ok(new, root, "notes-list")
    before = snapshot(root)
    with database(root) as db:
        key, raw = db.execute("SELECT note_id,payload FROM workspace_note_rows WHERE position=1").fetchone()
        altered = dict(json.loads(raw), text="Wrong checksum")
        db.execute("UPDATE workspace_note_rows SET payload=? WHERE position=1", (json.dumps(altered),))
    for command, args in [("notes-list", {}), ("note-save", {"note": legacy["notes"][0]})]:
        rejected(new, root, command, **args)
    with database(root) as db:
        db.execute("UPDATE workspace_note_rows SET payload=?,note_id='other-id' WHERE position=1", (raw,))
    rejected(new, root, "notes-list")
    rejected(new, root, "note-save", note=dict(legacy["notes"][0], text="Edit beside mismatched row"))
    with database(root) as db:
        db.execute("UPDATE workspace_note_rows SET note_id=?,position=10 WHERE position=1", (key,))
    rejected(new, root, "notes-list")
    with database(root) as db:
        db.execute("UPDATE workspace_note_rows SET position=1 WHERE position=10")
    require(ok(new, root, "notes-list") == legacy and snapshot(root) == before, "Corruption altered logical state")


def check_return(old: Path, new: Path, engine: Path, root: Path, destination: Path) -> None:
    def export() -> subprocess.CompletedProcess:
        return subprocess.run(
            [str(engine), "export-workspace-v1", "--root", str(root), "--path", str(destination)],
            cwd=root, env={"HOME": str(root), "TMPDIR": str(root), "PATH": "/usr/bin:/bin"},
            capture_output=True, timeout=60,
        )

    # Make the v3 library newer than the v1 backup. Include an operation receipt.
    request = dict(title="Synthetic task for return", operationID=str(uuid.uuid4()))
    task = ok(new, root, "task-create", **request)
    series = ok(new, root, "series-save", series=dict(
        id=str(uuid.uuid4()), name="Weekly lesson", project="English", person="Tutor", speakerCount=2, revision=0,
    ))
    original = ok(new, root, "notes-list")
    before = snapshot(root)
    related = related_rows(root)
    result = export()
    require(result.returncode == 0, f"Export failed: {result.stdout[-300:]}")
    event = json.loads(result.stdout)
    require(event["event"] == "done" and event["schemaVersion"] == 1 and
            event["workspaceRevision"] == before[0] and event["notes"] == len(original["notes"]),
            "Export returned an incorrect version or count")
    require(snapshot(destination, 1) == before and related_rows(destination) == related, "Incomplete v1 export")
    check_notes_list(ok(old, destination, "notes-list"), original, [series])
    require(ok(old, destination, "task-create", **request) == task, "Receipt did not survive return to v1")
    note = original["notes"][0]
    saved = ok(old, destination, "note-save", note=dict(note, text="Edited by v1 writer"))
    changed = snapshot(destination, 1)
    require(changed[0] == before[0] + 1, "Unexpected extra v1 operation")
    refused = export()
    require(refused.returncode != 0 and json.loads(refused.stdout)["event"] == "error", "Overwrote existing path")
    require(snapshot(destination, 1) == changed, "Second export damaged the old editor's changes")
    reopened = ok(new, destination, "notes-list")
    require(reopened["notes"][0] == saved and snapshot(destination) == changed,
            "Upgrading the returned copy lost the v1 edit")
    require(reopened["meetingSeries"] == [series], "A v1 note edit lost meeting series data")
    require(snapshot(root) == before and related_rows(root) == related, "Export changed the original v3 DB")


def benchmark(library: Path, root: Path, count: int, version: int, repeats: int) -> None:
    target = ok(library, root, "notes-list")["notes"][count // 2]
    target = ok(library, root, "note-save", note=dict(target, text="Sample 000"))
    start = snapshot(root, version)[0]
    times = []
    for index in range(1, repeats + 1):
        reply, elapsed = invoke(library, root, "note-save", note=dict(target, text=f"Sample {index:03d}"))
        require(reply["ok"], f"Benchmark failed: {reply.get('error')}")
        target = reply["value"]
        times.append(round(elapsed, 2))
    revision, _, value = snapshot(root, version)
    require(revision == start + repeats and len(value["notes"]) == count, "Benchmark lost data")
    # Measure write volume on one equivalent additional save. Triggers must
    # not charge either timed run for inspecting or copying large JSON values.
    install_probe(root, version)
    ok(library, root, "note-save", note=dict(target, text="Sample 999"))
    writes = probe(root, version, target["id"])
    print(json.dumps(dict(schema=version, notes=count, samples_ms=times, median_ms=statistics.median(times),
                          sql_rows=writes["sql_rows"], note_rows=writes["note_rows"],
                          notes_in_written_payload=count if version == 1 else writes["note_rows"],
                          changed_payload_bytes=writes["payload_bytes"],
                          export_bytes=(root / "notes/workspace.json").stat().st_size)), flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--old-library", type=Path, required=True)
    parser.add_argument("--new-library", type=Path, required=True)
    parser.add_argument("--engine", type=Path, help="Path to the new posle-engine CLI")
    parser.add_argument("--benchmark", action="store_true", help="Measure saves instead of running regression checks")
    parser.add_argument("--repeats", type=int, default=5)
    options = parser.parse_args()
    old = options.old_library.resolve(strict=True)
    new = options.new_library.resolve(strict=True)
    require(old.is_file() and new.is_file() and not old.samefile(new), "Supply two distinct libraries")
    require(1 <= options.repeats <= 100, "Use 1 to 100 samples")
    print(json.dumps({"sha256": {label: hashlib.sha256(path.read_bytes()).hexdigest()
                                 for label, path in (("old", old), ("new", new))}}), flush=True)
    with tempfile.TemporaryDirectory(prefix="after-note-rows-") as directory:
        root = Path(directory).resolve()
        if options.benchmark:
            for count in (50, 500, 5000):
                # Normalize defaults once with the released writer, then copy
                # the quiescent v1 fixture before either benchmark changes it.
                source = root / f"v1-{count}"
                fixture(source, count)
                target = ok(old, source, "notes-list")["notes"][count // 2]
                ok(old, source, "note-save", note=dict(target, text="Sample 998"))
                shutil.copytree(source, root / f"v3-{count}")
                for library, version in ((old, 1), (new, 3)):
                    benchmark(library, root / f"v{version}-{count}", count, version, options.repeats)
            return
        target = check_migration(old, new, root / "migration")
        print("PASS  v1 to v3 preserves the full snapshot, order, original JSON and journal. v1 refuses v3.")
        check_first_upgrade(old, new, root / "absent")
        print("PASS  Absent notes stay absent. An overlapping v1 edit commits before migration or is refused.")
        check_edit(new, root / "migration", target)
        print("PASS  Two competing saves produce one changed row and one event. Search, deletion and reuse agree.")
        engine = (options.engine or new.with_name("posle-engine")).resolve(strict=True)
        check_return(old, new, engine, root / "migration", root / "returned")
        print("PASS  CLI exports a new v1 DB. The v1 note edit and meeting series survive the v3 upgrade.")
        check_migration_rollback(old, new, root / "retry")
        print("PASS  Migration rolls back and retries from the latest v1 state.")
        check_commit_rollback(new, root / "transaction")
        print("PASS  A fresh v3 library rolls back a failed outbox write and replays one durable task.")
        check_corruption(new, root / "corruption")
        print("PASS  Wrong row content, ID and order are rejected. The JSON export cannot replace the database.")


if __name__ == "__main__":
    main()
