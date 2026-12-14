# SPDX-License-Identifier: GPL-3.0-or-later
"""Local transcript library for the Harqin Emacs home buffer (Python 3.9+)."""
import contextlib
from datetime import datetime
import gzip
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import time
import uuid
from typing import NamedTuple, Optional
from urllib.parse import unquote

import harqin_projects as projects

HOME = Path.home()
# Retain the original on-disk format and directory across upgrades.
ROOT = Path(os.environ.get("XDG_DATA_HOME") or HOME / ".local/share") / "herdrel-home"
AGENTS = ("codex", "claude", "agy", "agy-desktop", "kiro")
FORMAT = "herdrel-history-v1"
ID = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$")


def connect():
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    db = sqlite3.connect(ROOT / "history.sqlite3", timeout=5)
    db.row_factory = sqlite3.Row
    db.execute("""CREATE TABLE IF NOT EXISTS sessions (
        uid TEXT PRIMARY KEY, agent TEXT, sid TEXT, cwd TEXT, updated INTEGER,
        title TEXT, turns INTEGER, preview TEXT, body TEXT, stamp TEXT,
        native INTEGER, archived INTEGER, alias TEXT DEFAULT '')""")
    db.execute("CREATE TABLE IF NOT EXISTS pending_aliases (terminal TEXT PRIMARY KEY, alias TEXT)")
    # Old backups lack source metadata. Remember only the excluded IDs so
    # restoring one cannot revive a child whose rollout has since disappeared.
    db.execute("CREATE TABLE IF NOT EXISTS codex_internal (sid TEXT PRIMARY KEY)")
    db.execute("""CREATE TABLE IF NOT EXISTS codex_forks (
        uid TEXT PRIMARY KEY REFERENCES sessions(uid) ON DELETE CASCADE,
        parent TEXT NOT NULL, created REAL)""")
    if "created" not in {r[1] for r in db.execute("PRAGMA table_info(codex_forks)")}:
        with db:
            db.execute("BEGIN IMMEDIATE")
            if "created" not in {r[1] for r in db.execute("PRAGMA table_info(codex_forks)")}:
                db.execute("ALTER TABLE codex_forks ADD COLUMN created REAL")
    # ACP returns the child ID before its transcript can be indexed.
    db.execute("""CREATE TABLE IF NOT EXISTS acp_forks (
        uid TEXT PRIMARY KEY, parent TEXT NOT NULL, created REAL)""")
    db.execute("""CREATE TEMP VIEW session_forks AS
        SELECT uid,parent,created FROM codex_forks UNION ALL
        SELECT uid,parent,created FROM acp_forks""")
    projects.setup(db)
    return db


@contextlib.contextmanager
def reader(path):
    with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True,
                                           timeout=1)) as db:
        yield db


@contextlib.contextmanager
def stream(path):
    if path.suffix != ".zst":
        with path.open(encoding="utf8", errors="replace") as src:
            yield src
        return
    try:
        from compression import zstd
    except ImportError:
        if not shutil.which("zstd"):
            raise OSError("Compressed history requires zstd or Python 3.14")
        with subprocess.Popen(["zstd", "-dc", "--", str(path)], stdout=subprocess.PIPE,
                              encoding="utf8", errors="replace") as proc:
            yield proc.stdout
            if proc.wait():
                raise ValueError("Cannot decompress history")
    else:
        try:
            with zstd.open(path, "rt", encoding="utf8", errors="replace") as src:
                yield src
        except zstd.ZstdError as exc:
            raise OSError("Cannot decompress history") from exc


def records(path):
    with stream(path) as src:
        for line in src:
            try:
                item = json.loads(line)
            except json.JSONDecodeError:
                continue  # A running CLI may still be writing the last line.
            if isinstance(item, dict):
                yield item


def text(value):
    if isinstance(value, str):
        return value.strip()
    if isinstance(value, list):
        return "\n".join(text(block.get("text") or block.get("data"))
                         for block in value if isinstance(block, dict)
                         and (block.get("type") or block.get("kind"))
                         in ("text", "input_text", "output_text")).strip()
    return ""


def compact(value, limit):
    return " ".join(value.split())[:limit]


def transcript(path, agent, limit=None):
    """Only exchange user and assistant text, never tool payloads or reasoning."""
    messages, events = [], []
    cwd = title = ""
    for ordinal, row in enumerate(records(path)):
        if limit is not None and ordinal >= limit:
            break
        kind = row.get("type")
        data = row.get("payload") or {}
        role = content = None
        if agent == "codex":
            if kind == "session_meta":
                cwd = data.get("cwd", "")
            elif kind == "event_msg":
                who = {"user_message": "user", "agent_message": "assistant"}.get(data.get("type"))
                if who and text(data.get("message")):
                    events.append([who, text(data["message"])])
            elif kind == "response_item" and data.get("type") == "message":
                role, content = data.get("role"), text(data.get("content"))
                if role == "user" and content.startswith("<user_shell_command>"):
                    command = re.search(r"<command>(.*?)</command>", content, re.S)
                    content = "Shell · " + command[1].strip() if command else ""
                if role == "user" and content.startswith(("<environment_context>", "<permissions ",
                    "# AGENTS.md instructions", "<turn_aborted>", "<collaboration_mode>")):
                    continue
        elif agent == "claude":
            if row.get("isSidechain") or row.get("isMeta"):
                continue
            cwd = row.get("cwd") or cwd
            title = row.get("customTitle") or title
            if kind in ("user", "assistant"):
                role, content = kind, text((row.get("message") or {}).get("content"))
        elif agent.startswith("agy"):
            role = {"USER_INPUT": "user", "PLANNER_RESPONSE": "assistant"}.get(kind)
            content = text(row.get("content"))
            if role == "user":
                match = re.search(r"<USER_REQUEST>(.*?)</USER_REQUEST>", content, re.S)
                if match:
                    content = match[1].strip()
        elif agent == "kiro":
            role = data.get("type") or row.get("kind")
            content = text((data or row.get("data") or {}).get("content"))
        if role in ("user", "assistant") and content:
            messages.append([role, content])
    return cwd, title, messages or events


class CodexPage(NamedTuple):
    path: Path
    start: Optional[int]
    legacy_id: str
    archived: bool
    fork_parent: Optional[str]
    created: Optional[float]


def creation_time(value):
    """Accept Unix seconds or milliseconds and timezone-aware ISO timestamps."""
    if isinstance(value, str):
        with contextlib.suppress(ValueError, OverflowError, OSError):
            date = datetime.fromisoformat(value.replace("Z", "+00:00"))
            if date.tzinfo:
                return date.timestamp()
    elif type(value) in (float, int) and 0 <= value < 10**14:
        return value / 1000 if value >= 10**11 else value
    return None


def codex_is_internal(thread_source, source):
    """Classify by origin, never by title, parent ID or fork ancestry."""
    if thread_source in ("subagent", "guardian_review"):
        return True
    if thread_source == "user":
        return False
    # Older Codex versions serialize the rollout's source object in SQLite.
    if isinstance(source, str) and source.lstrip().startswith("{"):
        with contextlib.suppress(json.JSONDecodeError):
            source = json.loads(source)
    if isinstance(source, dict):
        return "subagent" in source or "guardian_review" in source
    return source in ("subagent", "guardian_review")


def codex_index(root):
    titles, current, internal, created = {}, {}, set(), {}
    index = root / "session_index.jsonl"
    if index.is_file():
        titles.update((r.get("id"), r.get("thread_name")) for r in records(index))
    for state in sorted(root.glob("state_*.sqlite"), reverse=True):
        with contextlib.suppress(sqlite3.Error), reader(state) as db:
            columns = {r[1] for r in db.execute("PRAGMA table_info(threads)")}
            fields = [k if k in columns else "NULL"
                      for k in ("title", "rollout_path", "thread_source", "source", "created_at_ms", "created_at")]
            for sid, title, path, kind, source, millis, seconds in db.execute(
                    "SELECT id," + ",".join(fields) + " FROM threads"):
                if codex_is_internal(kind, source):
                    internal.add(sid)
                timestamp = creation_time(millis if millis is not None else seconds)
                if timestamp is not None:
                    created.setdefault(sid, timestamp)
                if title:
                    titles.setdefault(sid, title)
                if path:
                    current.setdefault(sid, Path(path))
    return titles, current, internal, created


def codex_sources(db, warnings):
    """Group user rollouts and identify internal threads across all pages."""
    root = Path(os.environ.get("CODEX_HOME") or HOME / ".codex")
    titles, current, internal, created = codex_index(root)
    internal.update(sid for sid, in db.execute("SELECT sid FROM codex_internal"))
    by_path = {path: sid for sid, path in current.items()}
    groups = {}
    for folder in ("sessions", "archived_sessions"):
        for path in (root / folder).rglob("*.jsonl*"):
            # A continuation is named ...-<thread UUID>_<page UUID>.jsonl.
            match = re.search(r"([\da-fA-F-]{36})(?:_([\da-fA-F-]{36}))?\.jsonl(?:\.zst)?$", path.name)
            if not match:
                continue
            try:
                with contextlib.closing(records(path)) as rows:
                    first = next(rows, {})
                meta = first["payload"] if first.get("type") == "session_meta" else {}
                child = codex_is_internal(meta.get("thread_source"), meta.get("source"))
                # A child may share session_id with its parent. Never mark
                # that parent as internal when a legacy file lacks id.
                sid = meta.get("id") or by_path.get(path)
                if not sid and not child and match[1] not in internal:
                    sid = meta.get("session_id")
                sid = sid or match[1]
                if not ID.fullmatch(sid):
                    raise ValueError("Invalid Codex thread ID")
                if child:
                    internal.add(sid)
                base = meta.get("history_base") or {}
                start = base.get("end_ordinal_exclusive") if base.get("thread_id") == sid else None
                if start is not None and (not isinstance(start, int) or start < 0):
                    raise ValueError("Invalid Codex page offset")
                # A .zst version may coexist with the uncompressed rollout.
                key = path.name.removesuffix(".zst")
                pages = groups.setdefault(sid, {})
                if key not in pages or path == current.get(sid) or (
                        path.suffix != ".zst" and pages[key].path != current.get(sid)):
                    parent = meta.get("forked_from_id")
                    if not isinstance(parent, str) or not ID.fullmatch(parent) or parent == sid:
                        parent = None
                    timestamp = created.get(sid)
                    if timestamp is None:
                        timestamp = creation_time(meta.get("timestamp") or first.get("timestamp"))
                    pages[key] = CodexPage(path, start, match[2] or match[1],
                                           folder == "archived_sessions", parent, timestamp)
            except (OSError, ValueError, KeyError, TypeError, AttributeError, EOFError) as exc:
                warnings.append("codex " + type(exc).__name__)
    threads = []
    for sid, pages in groups.items():
        if sid in internal:
            # Older versions indexed a continuation's page UUID as a thread.
            internal.update(p.legacy_id for p in pages.values()
                            if p.legacy_id not in groups and p.legacy_id not in current)
            continue
        ordered = [pages[key] for key in sorted(pages)]
        for i, page in enumerate(ordered):
            if page.path == current.get(sid):
                ordered = ordered[:i + 1]
                break
        threads.append((sid, ordered, titles.get(sid)))
    return threads, internal


def prune_codex_internal(db, internal):
    """Remove only confirmed background records from Harqin's own cache."""
    db.executemany("INSERT OR IGNORE INTO codex_internal VALUES (?)",
                   ((sid,) for sid in internal))
    db.execute("""DELETE FROM sessions WHERE agent='codex'
                  AND sid IN (SELECT sid FROM codex_internal)""")
    db.execute("""DELETE FROM session_projects WHERE uid IN
                  (SELECT 'codex:' || sid FROM codex_internal)""")


def codex_page_limits(pages):
    """Yield pages newest first with the prefix retained after each rollback."""
    end = None
    for page in reversed(pages):
        start = page.start
        yield page, None if end is None else max(0, end - (start or 0))
        if start is not None:
            end = start if end is None else min(end, start)


def codex_transcript(pages):
    chunks, cwd = [], ""
    for page, limit in codex_page_limits(pages):
        project, _, body = transcript(page.path, "codex", limit)
        cwd = cwd or project
        chunks.append(body)
    return cwd, [message for chunk in reversed(chunks) for message in chunk]


QUESTION_TOOL = "request_user_input_async"


def question_replies(body):
    """Yield valid reply keys from complete user messages in the saved transcript."""
    tag = "<send_user_message_question_reply>"
    closing = "</send_user_message_question_reply>"
    fields = ("questionItemId", "question", "answer")
    for role, message in body:
        if role != "user" or not message.startswith(tag) or not message.endswith(closing):
            continue
        try:
            items = json.loads(message[len(tag):-len(closing)])
        except ValueError:
            continue
        if not isinstance(items, list) or not all(
                isinstance(item, dict) and all(isinstance(item.get(k), str) for k in fields)
                for item in items):
            continue
        for item in items:
            key = item["questionItemId"]
            try:
                ref = json.loads(key)
            except ValueError:
                continue
            if (isinstance(ref, list) and len(ref) == 3 and ref[0] == QUESTION_TOOL
                    and isinstance(ref[1], str) and ref[1] and type(ref[2]) is int and ref[2] >= 0):
                yield key, item["question"], ref[1], ref[2]


def question_options(db, uid):
    """Look up only the options needed by the reader. Never change stored messages."""
    row = db.execute("SELECT sid,body FROM sessions WHERE uid=? AND agent='codex'", (uid,)).fetchone()
    if not row:
        return []
    sid, body = row
    try:
        replies = list(question_replies(json.loads(body)))
        if not replies:
            return []
        wanted = {reply[2] for reply in replies}
        threads, _ = codex_sources(db, [])
        pages = next((pages for thread, pages, _ in threads if thread == sid), [])
        calls = {}
        for page, limit in codex_page_limits(pages):
            for ordinal, entry in enumerate(records(page.path)):
                if limit is not None and ordinal >= limit:
                    break
                call = entry.get("payload")
                if (entry.get("type") != "response_item" or not isinstance(call, dict)
                        or call.get("type") != "function_call" or call.get("name") != QUESTION_TOOL):
                    continue
                call_id = call.get("call_id")
                if not isinstance(call_id, str) or call_id not in wanted:
                    continue
                if call_id in calls:
                    calls[call_id] = None  # Never guess between duplicate calls.
                    continue
                calls[call_id] = None
                with contextlib.suppress(TypeError, ValueError):
                    args = json.loads(call.get("arguments"))
                    if isinstance(args, dict) and isinstance(args.get("questions"), list):
                        calls[call_id] = args["questions"]
    except (OSError, EOFError, ValueError, TypeError, AttributeError, RecursionError):
        return []
    result = []
    for key, title, call_id, index in replies:
        questions = calls.get(call_id)
        if not questions or index >= len(questions):
            continue
        item = questions[index]
        if not isinstance(item, dict) or item.get("title") != title:
            continue
        options = item.get("options")
        if isinstance(options, list) and options and all(isinstance(o, str) for o in options):
            result.append([key, title, options])
    return result


def codex_change(sid, pages, title, previous=None):
    """Construct one index entry, invalidated by changes to any retained page."""
    files = [(page.path, page.path.stat()) for page in pages]
    stamp = json.dumps([3, [[str(p), st.st_mtime_ns, st.st_size] for p, st in files], title])
    if previous == stamp:
        return None
    cwd, body = codex_transcript(pages)
    archived = pages[-1].archived
    if body:
        return ("codex", sid, cwd, int(files[-1][1].st_mtime), title, body, stamp,
                not archived, archived)


def agy_project(database):
    if database.exists():
        with contextlib.suppress(sqlite3.Error), reader(database) as db:
            for data, in db.execute("SELECT data FROM trajectory_metadata_blob"):
                match = re.search(rb"file://(/[^\x00-\x20]+)", data)
                if match:
                    return unquote(match[1].decode("utf8", "replace"))
    return ""


def sources(warnings):
    root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or HOME / ".claude")
    for path in (root / "projects").glob("*/*.jsonl"):
        if not path.stem.startswith("agent-"):
            yield "claude", path.stem, path, "", "", False, None
    for folder, agent in (("antigravity-cli", "agy"), ("antigravity", "agy-desktop")):
        root = HOME / ".gemini" / folder
        for path in (root / "brain").glob("*/.system_generated/logs/transcript.jsonl"):
            sid = path.parents[2].name
            database = root / "conversations" / (sid + ".db")
            yield agent, sid, path, "", agy_project(database), False, database
    for path in (HOME / ".kiro/sessions").rglob("*.jsonl"):
        current = path.name == "messages.jsonl" and path.parent.name.startswith("sess_")
        if not current and not path.with_suffix(".json").exists():
            continue
        meta = path.with_name("session.json") if current else path.with_suffix(".json")
        try:
            data = json.loads(meta.read_text()) if meta.is_file() else {}
            sid = path.parent.name if current else data.get("session_id") or path.stem
            cwd = data.get("cwd") or (data.get("workspacePaths") or [""])[0]
            yield "kiro", sid, path, data.get("title"), cwd, False, None
        except (OSError, ValueError, TypeError, AttributeError):
            warnings.append("Kiro metadata")


def store(db, agent, sid, cwd, updated, title, body, stamp, native, archived):
    if not body or not ID.fullmatch(sid):
        return
    first = next((s for role, s in body if role == "user"), body[0][1])
    db.execute("""INSERT INTO sessions
        (uid,agent,sid,cwd,updated,title,turns,preview,body,stamp,native,archived)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(uid) DO UPDATE SET cwd=excluded.cwd,updated=excluded.updated,
        title=excluded.title,turns=excluded.turns,preview=excluded.preview,
        body=excluded.body,stamp=excluded.stamp,native=excluded.native""",
        (agent + ":" + sid, agent, sid, cwd or "", updated, compact(title or first, 220),
         len(body), compact(body[-1][1], 180), json.dumps(body, ensure_ascii=False),
         stamp, int(native), int(archived)))


def sync_kiro(db):
    path = HOME / ".local/share/kiro-cli/data.sqlite3"
    if not path.exists():
        return
    with reader(path) as src:
        for cwd, sid, value, updated in src.execute(
                "SELECT key,conversation_id,value,updated_at FROM conversations_v2 ORDER BY updated_at"):
            doc = json.loads(value)
            body = []
            for turn in doc.get("history", []):
                user = turn.get("user") or {}
                question = ((user.get("content") or {}).get("Prompt") or {}).get("prompt")
                reply = turn.get("assistant") or {}
                answer = (reply.get("Response") or reply.get("ToolUse") or {}).get("content")
                for who, msg in (("user", question), ("assistant", answer)):
                    if text(msg):
                        body.append([who, text(msg)])
            updated = int(updated)
            store(db, "kiro", sid, cwd, updated // 1000 if updated > 10**11 else updated,
                  doc.get("title"), body, "", True, False)


def merge_codex_pages(db, redirects):
    """Retire only misindexed pages, preserving local titles and archive flags."""
    for legacy, (sid, path) in redirects.items():
        old = db.execute("SELECT stamp,alias,archived FROM sessions WHERE uid=?",
                         ("codex:" + legacy,)).fetchone()
        if not old:
            continue
        # Leave unrelated records alone if a filename and metadata disagree.
        if old["stamp"]:
            stamp = json.loads(old["stamp"])
            if stamp[0] != 2 or Path(stamp[1]).name.removesuffix(".zst") != path.name.removesuffix(".zst"):
                continue
        updated = db.execute("""UPDATE sessions SET
            alias=coalesce(nullif(alias,''),?), archived=max(archived,?)
            WHERE uid=? AND stamp!=''""", (old["alias"], old["archived"], "codex:" + sid))
        if updated.rowcount:
            projects.merge_session(db, "codex:" + legacy, "codex:" + sid)
            db.execute("DELETE FROM sessions WHERE uid=?", ("codex:" + legacy,))


def sync_codex_forks(db, threads, internal):
    """Refresh native ancestry even when cached transcripts have not changed."""
    indexed = {sid for sid, in db.execute("SELECT sid FROM sessions WHERE agent='codex'")}
    for sid, pages, _ in threads:
        if sid not in indexed:
            continue
        # history_base also describes continuations and is not evidence of a fork.
        parents = {p.fork_parent for p in pages if p.fork_parent}
        uid = "codex:" + sid
        if len(parents) == 1 and not parents.intersection(internal):
            db.execute("""INSERT INTO codex_forks VALUES (?,?,?)
                          ON CONFLICT(uid) DO UPDATE SET parent=excluded.parent,
                          created=excluded.created
                          WHERE parent!=excluded.parent OR created IS NOT excluded.created""",
                       (uid, "codex:" + parents.pop(), pages[0].created))
        else:
            db.execute("DELETE FROM codex_forks WHERE uid=?", (uid,))


def sync(db):
    warnings = []
    old = dict(db.execute("SELECT uid,stamp FROM sessions"))
    # Parse outside the write transaction so startup and searches stay responsive.
    changes, native_ids = [], []
    redirects = {}
    threads, internal = codex_sources(db, warnings)
    for sid, pages, title in threads:
        uid = "codex:" + sid
        try:
            change = codex_change(sid, pages, title, old.get(uid))
            if not pages[-1].archived:
                native_ids.append((uid,))
            if change:
                changes.append(change)
            for page in pages:
                if page.legacy_id != sid:
                    redirects[page.legacy_id] = (sid, page.path)
        except (OSError, ValueError, AttributeError, TypeError, EOFError) as exc:
            warnings.append("codex " + type(exc).__name__)
    for agent, sid, path, title, cwd, archived, database in sources(warnings):
        uid = agent + ":" + sid
        try:
            stat = path.stat()
            stamp = json.dumps([2, str(path), stat.st_mtime_ns, stat.st_size, title, cwd])
            native = not archived and agent != "agy-desktop" and (not database or database.exists())
            if native:
                native_ids.append((uid,))
            if old.get(uid) == stamp:
                continue
            project, label, body = transcript(path, agent)
            changes.append((agent, sid, cwd or project, int(stat.st_mtime),
                            title or label, body, stamp, native, archived))
        except (OSError, ValueError, AttributeError, TypeError, EOFError) as exc:
            warnings.append(agent + " " + type(exc).__name__)
    with db:
        prune_codex_internal(db, internal)
        db.execute("UPDATE sessions SET native=0 WHERE native=1")
        db.executemany("UPDATE sessions SET native=1 WHERE uid=?", native_ids)
        for args in changes:
            # A native deletion may have committed while we parsed the file.
            if args[0] == "codex" and not Path(json.loads(args[6])[1][-1][0]).is_file():
                continue
            if args[0] in ("agy", "agy-desktop", "kiro", "claude") and not Path(json.loads(args[6])[1]).is_file():
                continue
            store(db, *args)
        merge_codex_pages(db, redirects)
        sync_codex_forks(db, threads, internal)
        try:
            sync_kiro(db)
        except (sqlite3.Error, ValueError, TypeError, AttributeError):
            warnings.append("Kiro SQLite")
    return {"warnings": sorted(set(warnings)), "changed": len(changes)}


def listing(db, query="", project_match=None):
    # A full date (optionally with HH:MM) filters the displayed local time.
    # A mention of that date in a different session must not match.
    modified_only = re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}(?: [0-9]{2}:[0-9]{2})?", query)
    db.create_function("project_match", 2, project_match or (lambda *_: False))
    rows = db.execute("""SELECT uid,agent,sid,cwd,updated,title,alias,archived,turns,preview,native
        FROM sessions WHERE :q=''
        OR instr(strftime('%Y-%m-%d %H:%M',updated,'unixepoch','localtime'),:q)
        OR (:text AND (project_match(uid,cwd) OR instr(lower(title||' '||alias||' '||cwd||' '||
            agent||' '||sid||' '||body),lower(:q))))
        ORDER BY updated DESC,uid""", {"q": query, "text": not modified_only})
    return [dict(row) for row in rows]


def backup(db, path=None):
    folder = ROOT / "backups"
    folder.mkdir(exist_ok=True, mode=0o700)
    path = Path(path) if path else folder / (time.strftime("%Y%m%d-%H%M%S") +
                                             "-%06d.json.gz" % (time.time_ns() % 1000000))
    rows = [dict(row) for row in db.execute(
        "SELECT agent,sid,cwd,updated,title,alias,archived,body,parent AS fork_parent,created "
        "FROM sessions LEFT JOIN session_forks USING(uid)")]
    for row in rows:
        row["body"] = json.loads(row["body"])
    with gzip.open(path, "xt", encoding="utf8") as out:
        json.dump({"format": FORMAT, "sessions": rows, **projects.snapshot(db, ROOT)},
                  out, ensure_ascii=False)
    return {"path": str(path), "count": len(rows)}


def restore(db, path):
    with gzip.open(path, "rt", encoding="utf8") as src:
        data = json.load(src)
    if data["format"] != FORMAT or not isinstance(data["sessions"], list):
        raise ValueError("Unknown backup format")
    # Older backups can contain multiple rows for the same Codex thread.
    # Reconstruct only when the source still exists; otherwise keep the text.
    saved = {r["sid"] for r in data["sessions"] if r["agent"] == "codex"}
    redirects, rebuilt = {}, []
    threads, internal = codex_sources(db, [])
    for sid, pages, title in threads:
        legacy = {page.legacy_id: (sid, page.path) for page in pages
                  if page.legacy_id in saved and page.legacy_id != sid}
        if legacy:
            with contextlib.suppress(OSError, ValueError, TypeError, AttributeError, EOFError):
                change = codex_change(sid, pages, title)
                if change:
                    rebuilt.append(change)
                    redirects.update(legacy)
    with db:
        db.execute("BEGIN IMMEDIATE")
        prune_codex_internal(db, internal)
        previous = backup(db)
        restored = 0
        for row in data["sessions"]:
            agent, sid, body = row["agent"], row["sid"], row["body"]
            if not (agent in AGENTS and ID.fullmatch(sid) and body
                    and isinstance(row["updated"], int) and row["archived"] in (0, 1)
                    and all(isinstance(row[k], str) for k in ("alias", "title", "cwd"))
                    and all(role in ("user", "assistant") and isinstance(msg, str)
                            for role, msg in body)):
                raise ValueError("Invalid session in backup")
            if agent == "codex" and sid in internal:
                continue
            restored += 1
            uid = agent + ":" + sid
            current = db.execute("SELECT updated,native FROM sessions WHERE uid=?", (uid,)).fetchone()
            if not current or (not current["native"] and current["updated"] < row["updated"]):
                store(db, agent, sid, row["cwd"], row["updated"], row["title"],
                      body, "", False, row["archived"])
            if not current and agent in ("codex", "agy", "kiro") and row.get("fork_parent"):
                parent = row["fork_parent"]
                check_uid(parent)
                if parent.startswith(agent + ":") and parent != uid:
                    values = (uid, parent, creation_time(row.get("created")))
                    if agent != "codex":
                        db.execute("INSERT OR IGNORE INTO acp_forks VALUES (?,?,?)", values)
                    elif parent[6:] not in internal:
                        db.execute("INSERT INTO codex_forks VALUES (?,?,?)", values)
            db.execute("UPDATE sessions SET alias=?,archived=? WHERE uid=?",
                       (row["alias"], row["archived"], uid))
        for args in rebuilt:
            store(db, *args)
        projects.restore(db, ROOT, data, check_uid, internal)
        merge_codex_pages(db, redirects)
        sync_codex_forks(db, threads, internal)
    return {"count": restored, "previous": previous["path"]}


def check_uid(uid):
    agent, _, sid = uid.partition(":")
    if agent not in AGENTS or not ID.fullmatch(sid):
        raise ValueError("Invalid session ID")


def archive_many(db, value, uids):
    """Set one archive state for all selected sessions, or leave all unchanged."""
    if type(value) is not int or value not in (0, 1):
        raise ValueError("Expected integer archive state 0 or 1")
    if not isinstance(uids, list) or not uids or not all(isinstance(uid, str) for uid in uids):
        raise ValueError("Expected a nonempty list of session IDs")
    unique = dict.fromkeys(uids)
    for uid in unique:
        check_uid(uid)
    with db:
        updated = db.executemany("UPDATE sessions SET archived=? WHERE uid=?",
                                 ((value, uid) for uid in unique))
        if updated.rowcount != len(unique):
            raise ValueError("Unknown session. Refresh History and retry")
    return len(unique)


def kiro_delete_directory(sid):
    """Reject IDs also present in older flat files or shared storage."""
    legacy = HOME / ".local/share/kiro-cli/data.sqlite3"
    if legacy.exists():
        with reader(legacy) as src:
            if src.execute("SELECT 1 FROM conversations_v2 WHERE conversation_id=?", (sid,)).fetchone():
                raise ValueError("Shared Kiro database session")

    def fail(error):
        raise error

    matches = []
    for folder, dirs, files in os.walk(HOME / ".kiro/sessions", onerror=fail):
        if sid in dirs:
            matches.append(Path(folder) / sid)
        for name in files:
            path = Path(folder) / name
            if name == "session.json" and path.parent.name.startswith("sess_"):
                if path.parent.name == sid:
                    continue
                meta = path
            elif name.endswith(".jsonl") and not (name == "messages.jsonl" and path.parent.name.startswith("sess_")):
                meta = path.with_suffix(".json")
            else:
                continue
            if meta.name in files:
                if meta.is_symlink() or not meta.is_file():
                    raise ValueError("Unsafe Kiro metadata")
                info = json.loads(meta.read_text(encoding="utf8"))
                if sid in (path.stem, info.get("id"), info.get("sessionId"), info.get("session_id")):
                    raise ValueError("Ambiguous Kiro session")
    if len(matches) != 1:
        raise ValueError("Missing or ambiguous Kiro directory")
    if any(p.name.endswith(".lock") and p.name != "session.lock" for p in matches[0].iterdir()):
        raise ValueError("Cannot verify additional Kiro locks")
    return matches[0]


def delete_sources(agent, sid, stamp):
    """Derive native paths independently of the index, including restored rows."""
    if agent in ("agy", "agy-desktop"):
        folder = "antigravity" if agent == "agy-desktop" else "antigravity-cli"
        root = HOME / ".gemini" / folder
        transcript_path = root / "brain" / sid / ".system_generated/logs/transcript.jsonl"
        metadata = root / "conversations" / (sid + ".db")
        lock = root / "presence" / (sid + ".lock")
    elif agent == "kiro" and sid.startswith("sess_"):
        # Kiro V3 uses either a dedicated lock or a CLI-managed lease.
        directory = kiro_delete_directory(sid)
        transcript_path = directory / "messages.jsonl"
        metadata = directory / "session.json"
        lock = directory / "session.lock"
        if not os.path.lexists(lock):
            lock = None
    else:
        raise ValueError("No verified native deletion method for this session")
    for path in (transcript_path, metadata, lock):
        if path is None:
            continue
        if not os.path.lexists(path):
            raise ValueError("Missing session file: " + path.name)
        if (path.resolve(strict=True) != path or not path.is_file()
                or path.stat().st_nlink != 1 or path.stat().st_uid != os.getuid()):
            raise ValueError("Unsafe or shared session file")
    if agent == "kiro":
        info = json.loads(metadata.read_text(encoding="utf8"))
        if not isinstance(info, dict) or any(info.get(k, sid) != sid for k in ("id", "session_id", "sessionId")):
            raise ValueError("Kiro session ID mismatch")
        if lock is None and (info.get("id") != sid or not re.fullmatch(
                r"sess_[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", sid)):
            raise ValueError("Cannot verify Kiro V3 session identity")
    stat = transcript_path.stat()
    if json.loads(stamp)[:4] != [2, str(transcript_path), stat.st_mtime_ns, stat.st_size]:
        raise ValueError("Session changed. Refresh History first")
    return transcript_path, metadata, lock


def codex_delete_files(root, sid, stamp):
    """Verify the indexed pages against Codex's own thread and rollout metadata."""
    if not stamp or len(sid) != 36 or str(uuid.UUID(sid)) != sid:
        raise ValueError("No verified Codex UUID or local history. Refresh first")
    states = list(root.glob("state_*.sqlite"))
    if len(states) != 1 or states[0].is_symlink() or os.environ.get("CODEX_SQLITE_HOME"):
        raise ValueError("Cannot identify a unique local Codex database")
    state = states[0]
    with reader(state) as src:
        rows = src.execute("SELECT rollout_path, archived, thread_source, source "
                           "FROM threads WHERE id=?", (sid,)).fetchall()
    if len(rows) != 1 or codex_is_internal(*rows[0][2:]):
        raise ValueError("No matching Codex user thread. Refresh first")
    current, archived = rows[0][:2]
    folder = root / ("archived_sessions" if archived else "sessions")
    version, pages, _ = json.loads(stamp)
    if version != 3 or not pages:
        raise ValueError("Refresh History before deleting a Codex session")
    paths = []
    for name, modified, size in pages:
        path = Path(name)
        if (not path.is_relative_to(folder) or path.resolve(strict=True) != path
                or not path.is_file() or not re.fullmatch(
                    rf"rollout-.*{sid}(?:_[0-9a-f-]{{36}})?\.jsonl(?:\.zst)?", path.name)):
            raise ValueError("Codex rollout path mismatch")
        stat = path.stat()
        if (stat.st_uid != os.getuid() or stat.st_nlink != 1
                or (stat.st_mtime_ns, stat.st_size) != (modified, size)):
            raise ValueError("Codex session changed. Refresh History first")
        with contextlib.closing(records(path)) as items:
            first = next(items, {})
        meta = first.get("payload", {})
        if (first.get("type") != "session_meta" or meta.get("id") != sid
                or codex_is_internal(meta.get("thread_source"), meta.get("source"))):
            raise ValueError("Codex rollout identity mismatch")
        paths.append(path)
    # Compression may leave the original .jsonl path in the state database.
    if current not in (str(paths[-1]), str(paths[-1]).removesuffix(".zst")):
        raise ValueError("Codex thread changed. Refresh History first")
    with reader(state) as src:
        for path in paths:
            plain = str(path).removesuffix(".zst")
            compressed = plain + ".zst"
            if ((os.path.lexists(plain) and os.path.lexists(compressed)) or
                    src.execute("SELECT 1 FROM threads WHERE id != ? AND rollout_path IN (?,?)",
                                (sid, plain, compressed)).fetchone()):
                raise ValueError("Ambiguous or shared Codex rollout")
    return state, paths


class DeleteFailure(RuntimeError):
    """A safe failure message without any native CLI output."""


def codex_delete(sid, stamp):
    """Let the local Codex CLI acquire its own writer lock and delete by UUID."""
    from harqin_sessions import lock_owner
    root = Path(os.environ.get("CODEX_HOME") or HOME / ".codex")
    binary = shutil.which("codex")
    if not binary:
        raise ValueError("Codex CLI not found")
    options = dict(cwd=HOME, env=dict(os.environ, CODEX_HOME=str(root)),
                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                   timeout=15)
    try:
        help_text = subprocess.run([binary, "delete", "--help"], **options)
        if help_text.returncode or b"--force" not in help_text.stdout:
            raise ValueError("Update Codex CLI to a version with delete --force")
        state, paths = codex_delete_files(root, sid, stamp)
        lock = root / "thread-writer-locks" / (sid + ".lock")
        if lock.is_symlink() or lock.parent.is_symlink() or lock_owner([lock]):
            raise ValueError("Cannot verify an idle Codex session. Refresh first")
        result = subprocess.run([binary, "delete", "--force", sid], **options)
    except subprocess.TimeoutExpired as exc:
        raise DeleteFailure("Codex timed out. Check the session before retrying") from exc
    if result.returncode:
        raise DeleteFailure("Codex refused deletion. Check for open clients and refresh with g")
    with reader(state) as src:
        if src.execute("SELECT 1 FROM threads WHERE id=?", (sid,)).fetchone():
            raise DeleteFailure("Codex thread still indexed. Harqin entry retained")
    return [Path(str(path).removesuffix(".zst") + suffix)
            for path in paths for suffix in ("", ".zst")]


def agy_file_id(info):
    """Identify a file version without treating reads as content changes."""
    return (info.st_dev, info.st_ino, info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def agy_log_snapshot(logs):
    """Inventory only the generated transcript streams, never uploads or scratch."""
    paths = []
    for stem in ("transcript", "transcript_full"):
        path = logs / (stem + ".jsonl")
        if os.path.lexists(path):
            paths.append(path)
        folder = logs / "chunks" / stem
        if (logs / "chunks").is_symlink() or folder.is_symlink():
            raise ValueError("Unsafe Antigravity log directory")
        if folder.exists():
            for chunk in folder.iterdir():
                if not re.fullmatch(r"[0-9]{8}\.jsonl", chunk.name):
                    raise ValueError("Unrecognized Antigravity transcript chunk")
                paths.append(chunk)
    snapshot = {}
    for path in paths:
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid()
                or path.resolve(strict=True) != path or not os.access(path.parent, os.W_OK)):
            raise ValueError("Unsafe Antigravity transcript")
        snapshot[path] = agy_file_id(info)
    return snapshot


def agy_clean(sid, stamp):
    """Delete exactly one idle CLI conversation, then remove its unchanged logs."""
    from harqin_sessions import lock_owner
    if len(sid) != 36 or str(uuid.UUID(sid)) != sid:
        raise ValueError("Antigravity clean requires a full conversation UUID")
    transcript_path, metadata, lock = delete_sources("agy", sid, stamp)
    root = metadata.parent.parent
    sidecars = [Path(str(metadata) + suffix) for suffix in ("-wal", "-shm", "-journal")]
    sidecars.append(root / "annotations" / (sid + ".pbtxt"))
    for path in sidecars:
        if os.path.lexists(path) and (path.resolve(strict=True) != path or not path.is_file()
                                      or path.stat().st_nlink != 1 or path.stat().st_uid != os.getuid()):
            raise ValueError("Unsafe Antigravity metadata")
    with reader(metadata) as src:
        if src.execute("SELECT DISTINCT cascade_id FROM trajectory_meta").fetchall() != [(sid,)]:
            raise ValueError("Antigravity conversation ID mismatch")
    logs = transcript_path.parent
    files = agy_log_snapshot(logs)
    db_stat = metadata.stat()
    lock_stat = lock.stat()

    def clean(flag):
        try:
            return subprocess.run(["agy", "conversations", "clean", flag, sid], cwd=HOME,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, timeout=15)
        except subprocess.TimeoutExpired as exc:
            raise DeleteFailure("Antigravity timed out. Check native storage") from exc

    def matches(output):
        # Refuse multi-conversation cleanups (including related sessions).
        return (output.startswith("Matched 1 conversation(s) to delete ")
                and re.findall(r"(?m)^[ \t]*([0-9a-f-]{36})[ \t]", output) == [sid])

    preview = clean("--dry-run")
    if (preview.returncode or not matches(preview.stdout)
            or "Dry run only" not in preview.stdout):
        raise ValueError("Antigravity could not preview exactly one idle conversation")
    delete_sources("agy", sid, stamp)
    if (not os.path.samestat(db_stat, metadata.stat()) or not os.path.samestat(lock_stat, lock.stat())
            or agy_log_snapshot(logs) != files or lock_owner([lock])):
        raise ValueError("Antigravity conversation changed or in use. Refresh first")
    # agy takes the presence flock itself. Holding it here would block clean.
    result = clean("--yes")
    if (result.returncode or not matches(result.stdout)
            or not re.search(r"(?m)^Deleted 1 conversation\(s\)", result.stdout)
            or any(os.path.lexists(p) for p in [metadata, lock, *sidecars])):
        raise DeleteFailure("Antigravity cleanup unconfirmed. Logs and Harqin entry retained")
    # Some versions leave the transcript, full transcript and their chunks.
    # Recheck all survivors before unlinking anything, with the indexed file last.
    try:
        remaining = agy_log_snapshot(logs)
        if any(files.get(p) != info for p, info in remaining.items()):
            raise DeleteFailure("Antigravity logs changed. Harqin entry retained")
        for path in sorted(remaining, key=lambda p: p == transcript_path):
            fd = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                if (os.path.lexists(metadata) or os.path.lexists(lock)
                        or agy_file_id(os.stat(path.name, dir_fd=fd, follow_symlinks=False)) != files[path]):
                    raise DeleteFailure("Antigravity session changed. Check native storage")
                os.unlink(path.name, dir_fd=fd)
            finally:
                os.close(fd)
        if agy_log_snapshot(logs):
            raise DeleteFailure("Antigravity logs remain. Harqin entry retained")
    except (OSError, ValueError) as exc:
        raise DeleteFailure("Check remaining Antigravity logs. Harqin entry retained") from exc
    return transcript_path, metadata


def delete_acp_session(agent, sid, stamp):
    from harqin_sessions import NoSessionDelete, acp_delete, kiro_lease, kiro_lease_owner, kiro_owner, owner
    transcript_path, metadata, lock = delete_sources(agent, sid, stamp)
    before = [p.stat() for p in (transcript_path, metadata)]

    @contextlib.contextmanager
    def guard(proc, request, init):
        import fcntl
        # The display snapshot can be stale. Hold both Linux advisory lock
        # types through the RPC, including the interval after initialization.
        if (kiro_owner(sid, strict=True) if agent == "kiro" else owner(agent, sid)):
            raise ValueError("Session in use")
        if agent == "kiro":
            lease = kiro_lease(sid)
            if os.path.lexists(lease) or os.path.lexists(str(lease) + ".lock"):
                raise ValueError("Kiro session lease busy or stale. Check Kiro first")
        if agent == "kiro" and lock is None:
            # ACP delete alone also succeeds on a session open elsewhere.
            # Load without prompting in the untrusted workspace. A successful
            # load can still be read-only, so verify the actual lease owner.
            if init["agentCapabilities"].get("loadSession") is not True:
                raise ValueError("Kiro lacks ACP session loading for lease verification")
            if lease.parent.resolve() != lease.parent:
                raise ValueError("Unsafe Kiro lease directory")
            if (delete_sources(agent, sid, stamp) != (transcript_path, metadata, None)
                    or any(not os.path.samestat(old, p.stat())
                           for old, p in zip(before, (transcript_path, metadata)))):
                raise ValueError("Kiro files changed before loading")
            request(2, "session/load", {"sessionId": sid, "cwd": str(HOME), "mcpServers": []})
            current = delete_sources(agent, sid, stamp)
            if (current != (transcript_path, metadata, None)
                    or any(not os.path.samestat(old, path.stat()) for old, path in zip(before, current))
                    or os.path.lexists(str(lease) + ".lock") or proc.poll() is not None
                    or not kiro_lease_owner(sid, proc.pid)):
                raise ValueError("Kiro exclusive lease not verified. Refresh and check usage")
            yield 3
            return
        with open(lock, "r+b", opener=lambda p, flags: os.open(p, flags | os.O_NOFOLLOW)) as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.lockf(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            current = delete_sources(agent, sid, stamp)
            if (current != (transcript_path, metadata, lock)
                    or not os.path.samestat(os.fstat(handle.fileno()), lock.stat())
                    or (agent == "kiro" and lock.stat().st_size)):
                raise ValueError("Cannot verify session lock")
            yield 2

    try:
        acp_delete(agent, sid, guard)
    except FileNotFoundError as exc:
        if exc.filename in ("kiro-cli", "agy"):
            raise ValueError("Missing CLI: " + exc.filename) from exc
        raise
    except NoSessionDelete:
        if agent != "agy":
            raise
        return agy_clean(sid, stamp)
    if lock is None:
        return transcript_path.parent, kiro_lease(sid)
    return transcript_path, metadata


def desktop_files(sid, stamp):
    """Check the local Desktop store independently of the shared hub catalog."""
    from harqin_sessions import lock_owner
    if len(sid) != 36 or str(uuid.UUID(sid)) != sid or not stamp:
        raise ValueError("Desktop requires an indexed local conversation UUID")
    _, metadata, lock = delete_sources("agy-desktop", sid, stamp)
    root = metadata.parent.parent
    if os.path.lexists(root.parent / "antigravity-cli/conversations" / metadata.name):
        raise ValueError("Ambiguous Antigravity CLI and Desktop conversation ID")
    files = [metadata, lock, root / "annotations" / (sid + ".pbtxt"),
             *[Path(str(metadata) + suffix) for suffix in ("-wal", "-shm", "-journal")]]
    for path in files:
        if os.path.lexists(path) and (path.resolve(strict=True) != path or not path.is_file()
                                      or path.stat().st_nlink != 1 or path.stat().st_uid != os.getuid()):
            raise ValueError("Unsafe Antigravity Desktop metadata")
    with reader(metadata) as src:
        if src.execute("SELECT DISTINCT cascade_id FROM trajectory_meta").fetchall() != [(sid,)]:
            raise ValueError("Antigravity Desktop conversation ID mismatch")
    if lock_owner([lock]):
        raise ValueError("Antigravity Desktop session in use")
    return [*files, root / "brain" / sid]


def desktop_delete(sid, stamp):
    """Only Desktop may remove its own files, including uploads and scratch."""
    import harqin_desktop as desktop
    paths = desktop_files(sid, stamp)
    before = {path: path.stat() for path in (paths[0], paths[1], paths[-1])}
    server = desktop.discover(HOME / ".gemini/antigravity")
    desktop.check_idle(server, sid)
    desktop_files(sid, stamp)
    if any(not os.path.samestat(old, path.stat()) for path, old in before.items()):
        raise ValueError("Desktop conversation changed. Refresh with g")
    if not desktop.delete(server, sid):
        raise DeleteFailure("Desktop deletion unconfirmed. Check Desktop before retrying")
    return paths


def delete_one(db, uid, confirmations):
    from harqin_sessions import owner
    agent, sid = uid.split(":")
    row = db.execute("SELECT stamp,native FROM sessions WHERE uid=? AND agent=? AND sid=?",
                     (uid, agent, sid)).fetchone()
    # Desktop and archived Codex rows cannot be resumed directly.
    if not row or (not row["native"] and agent not in ("codex", "agy-desktop")):
        raise ValueError("No current native session")
    if not sys.platform.startswith("linux"):
        raise ValueError("Cannot verify ownership on this platform")
    if owner(agent, sid):
        raise ValueError("Session in use")
    if agent == "agy-desktop":
        if "desktop-files" not in confirmations:
            raise ValueError("Desktop requires confirmation of uploads and scratch deletion. Reload Harqin")
        paths = desktop_delete(sid, row["stamp"])
    elif agent == "codex":
        paths = codex_delete(sid, row["stamp"])
    elif agent == "claude":
        import harqin_claude
        if "claude-files" not in confirmations:
            raise ValueError("Claude requires confirmation of session files. Reload Harqin")
        try:
            paths = harqin_claude.delete(sid, row["stamp"])
        except RuntimeError as exc:
            raise DeleteFailure("Claude deletion incomplete. Check native files. Harqin entry retained") from exc
    else:
        paths = delete_acp_session(agent, sid, row["stamp"])
    for path in paths:
        try:
            path.lstat()
        except FileNotFoundError:
            continue
        raise DeleteFailure("Native session files remain. Harqin entry retained")
    db.execute("DELETE FROM acp_forks WHERE uid=?", (uid,))
    db.execute("DELETE FROM session_projects WHERE uid=?", (uid,))
    db.execute("DELETE FROM sessions WHERE uid=?", (uid,))


def delete_many(db, uids, confirmation=None):
    if not isinstance(uids, list) or not uids or not all(isinstance(uid, str) for uid in uids):
        raise ValueError("Expected a nonempty list of session IDs")
    for uid in uids:
        check_uid(uid)
    confirmations = confirmation if isinstance(confirmation, list) else [confirmation]
    results = []
    for uid in dict.fromkeys(uids):
        try:
            with db:
                db.execute("BEGIN IMMEDIATE")
                delete_one(db, uid, confirmations)
            status, reason = "deleted", ""
        except FileNotFoundError:
            status, reason = "skipped", "Missing native session file or lock"
        except BlockingIOError:
            status, reason = "skipped", "Session lock busy"
        except (json.JSONDecodeError, UnicodeError):
            status, reason = "failed", "Invalid metadata or CLI response. Check native storage"
        except ValueError as exc:
            status, reason = "skipped", str(exc)
        except DeleteFailure as exc:
            status, reason = "failed", str(exc)
        except (RuntimeError, OSError, sqlite3.Error, TypeError, KeyError, AttributeError):
            status, reason = "failed", "Check native storage and refresh. Harqin entry retained"
        results.append(dict(uid=uid, status=status, reason=reason))
    return results


def run(db, op, args):
    if op == "delete-many":
        return delete_many(db, *args)
    if op == "dashboard":
        data = projects.dashboard(db, ROOT, listing, *args)
        data["pending_aliases"] = [list(row) for row in db.execute(
            "SELECT terminal,alias FROM pending_aliases")]
        return data
    if op == "pending-alias":
        key, title = args
        with db:
            if title:
                db.execute("INSERT OR REPLACE INTO pending_aliases VALUES (?,?)", (key, title))
            else:
                db.execute("DELETE FROM pending_aliases WHERE terminal=?", (key,))
        return True
    if op == "inherit-alias":
        key, uid = args
        with db:
            # Keep the pending name until the session exists. An existing
            # explicit History alias always wins, including concurrent edits.
            db.execute("BEGIN IMMEDIATE")
            pending = db.execute("SELECT alias FROM pending_aliases WHERE terminal=?", (key,)).fetchone()
            if not pending or not db.execute("SELECT 1 FROM sessions WHERE uid=?", (uid,)).fetchone():
                return None
            db.execute("UPDATE sessions SET alias=? WHERE uid=? AND coalesce(alias,'')=''",
                       (pending[0], uid))
            db.execute("DELETE FROM pending_aliases WHERE terminal=?", (key,))
        return True
    if op == "projects":
        return projects.catalog(db, ROOT)
    if op in ("project-assign", "project-inherit"):
        uid, pid = args
        check_uid(uid)
        return projects.assign(db, uid, pid, op == "project-inherit")
    if op.startswith(("project-", "workspace-")):
        return projects.edit(db, ROOT, op, *args)
    if op in ("owner", "codex-writer"):
        from harqin_sessions import owner
        return owner("codex", *args) if op == "codex-writer" else owner(*args)
    if op == "fork":
        from harqin_sessions import acp_fork
        child = acp_fork(*args)
        agent, parent = args[:2]
        with db:
            db.execute("INSERT OR IGNORE INTO acp_forks VALUES (?,?,?)",
                       (agent + ":" + child, agent + ":" + parent, time.time()))
        return child
    if op == "sync":
        return sync(db)
    if op in ("sync-home", "owners"):
        from harqin_sessions import owner
        result = sync(db) if op == "sync-home" else {}
        # Ownership is a snapshot for display only. Never persist a PID in history.
        result["owners"] = [
            [uid, pid] for uid, agent, sid in db.execute(
                "SELECT uid,agent,sid FROM sessions WHERE native=1 OR agent IN ('agy-desktop','codex')")
            if (pid := owner(agent, sid))]
        return result if op == "sync-home" else result["owners"]
    if op == "list":
        return listing(db, *args)
    if op == "question-options":
        return question_options(db, *args)
    if op == "archive-many":
        return archive_many(db, *args)
    if op == "get":
        row = db.execute("SELECT body FROM sessions WHERE uid=?", args).fetchone()
        if not row:
            raise ValueError("Unknown session")
        return json.loads(row[0])
    if op == "migrate":
        from harqin_migrate import prepare
        uid, agent, cwd, binary = args
        return prepare(agent, binary, cwd, run(db, "get", [uid]), ROOT)
    if op in ("alias", "archived"):
        with db:
            if not db.execute("UPDATE sessions SET " + op + "=? WHERE uid=?", args).rowcount:
                raise ValueError("Unknown session")
        return True
    if op == "backup":
        result = sync(db)
        with db:
            db.execute("BEGIN")
            return dict(backup(db, *args), warnings=result["warnings"])
    if op == "restore":
        return restore(db, *args)
    raise ValueError("Unknown action")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        with contextlib.closing(connect()) as db:
            args = json.load(sys.stdin) if sys.argv[2:] == ["--stdin"] else sys.argv[2:]
            result = run(db, sys.argv[1], args)
        print(json.dumps(result, ensure_ascii=False))
    except Exception as exc:
        print(f"{type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(1)
