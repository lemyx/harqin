# SPDX-License-Identifier: GPL-3.0-or-later
"""User-owned topics and workspace rules, independent of agent transcripts."""
import os
import re
import unicodedata
import uuid


def setup(db):
    db.executescript("""
        PRAGMA foreign_keys=ON;
        CREATE TABLE IF NOT EXISTS projects (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, name_key TEXT UNIQUE NOT NULL,
            pinned INTEGER NOT NULL, archived INTEGER NOT NULL, default_path TEXT);
        CREATE TABLE IF NOT EXISTS project_workspaces (
            path TEXT PRIMARY KEY, project TEXT NOT NULL REFERENCES projects(id));
        -- A native thread can inherit a project before its first transcript arrives.
        -- A NULL project is an explicit Inbox choice, distinct from no assignment.
        CREATE TABLE IF NOT EXISTS session_projects (
            uid TEXT PRIMARY KEY, project TEXT REFERENCES projects(id),
            source TEXT NOT NULL CHECK (source IN ('manual','inherited')));
    """)


def check_project_id(pid):
    if not isinstance(pid, str) or not re.fullmatch("[0-9a-f]{32}", pid):
        raise ValueError("Invalid project ID")


def catalog(db, root):
    entries = {}
    for row in db.execute("SELECT id,name,pinned,archived,default_path FROM projects ORDER BY name_key"):
        pid, name, pinned, archived, default = row
        check_project_id(pid)
        entries[pid] = dict(id=pid, name=name, pinned=pinned, archived=archived,
                            default=default, scratch=str(root / "workspaces" / pid), workspaces=[])
    for path, pid in db.execute("SELECT path,project FROM project_workspaces ORDER BY path"):
        entries[pid]["workspaces"].append(path)
    return list(entries.values())


def assignments(db):
    return db.execute("SELECT uid,coalesce(project,'inbox'),source FROM session_projects ORDER BY uid")


def dashboard(db, root, listing, query=""):
    """Resolve both the sidebar and the session list from the same snapshot."""
    with db:
        db.execute("BEGIN")
        projects = catalog(db, root)
        names = {p["id"]: p["name"] for p in projects}
        names["inbox"] = "Inbox"
        explicit = {uid: (pid, source) for uid, pid, source in assignments(db)}
        roots = {path: p["id"] for p in projects for path in [*p["workspaces"], p["scratch"]]}

        # Resolve against all parents, including those excluded by search.
        forks = {uid: (parent, cwd, title, created)
                 for uid, parent, cwd, title, created in db.execute(
            """SELECT f.uid,f.parent,s.cwd,coalesce(nullif(s.alias,''),s.title),f.created
               FROM session_forks f LEFT JOIN sessions s ON s.uid=f.parent""")}

        def workspace(cwd):
            if cwd and os.path.isabs(cwd):
                # Compare whole ancestors. /work/demo must not absorb /work/demo-2.
                path = os.path.normpath(cwd)
                while True:
                    if path in roots:
                        return roots[path], "workspace"
                    parent = os.path.dirname(path)
                    if parent == path:
                        break
                    path = parent
            return "inbox", "inbox"

        def resolve(uid, cwd):
            # Follow native forks dynamically. Direct assignments, including an
            # explicit Inbox selection or a launch label, always take priority.
            if uid in explicit:
                return explicit[uid]
            if not uid.startswith("codex:") or uid not in forks:
                return workspace(cwd)
            seen = {uid}
            fallback = workspace(cwd)
            while uid in forks:
                parent, parent_cwd, title, _ = forks[uid]
                if parent in seen:
                    return workspace(cwd)
                if title is None:
                    break
                if parent in explicit:
                    return explicit[parent][0], "fork"
                project, source = workspace(parent_cwd)
                if source == "workspace":
                    fallback = project, "fork"
                seen.add(parent)
                uid = parent
            return fallback

        needle = query.casefold()
        rows = listing(db, query, lambda uid, cwd: needle in names[resolve(uid, cwd)[0]].casefold())
        for row in rows:
            row["project"], row["project_source"] = resolve(row["uid"], row["cwd"])
            if row["uid"] in forks:
                row["fork_parent"], _, row["fork_title"], row["created"] = forks[row["uid"]]
        # An indexed thread excluded by a search must not reappear under a
        # live terminal ID. Active also needs its actual project while filtered.
        filtered, filtered_titles = [], []
        if query:
            visible = {row["uid"] for row in rows}
            # Active and managed buffer names must not depend on the History search.
            for uid, cwd, alias, title in db.execute("SELECT uid,cwd,alias,title FROM sessions"):
                if uid not in visible:
                    filtered.append([uid, resolve(uid, cwd)[0]])
                    filtered_titles.append([uid, alias, title])
        return dict(projects=projects, rows=rows, filtered=filtered,
                    filtered_titles=filtered_titles,
                    assignments=[[uid, pid] for uid, (pid, _) in explicit.items()])


def project_name(db, pid, value):
    name = value.strip()
    key = unicodedata.normalize("NFKC", name).casefold()
    if not name or not name.isprintable() or key in ("inbox", "all sessions", "all projects", "auto"):
        raise ValueError("Empty, invalid or reserved project name")
    if db.execute("SELECT 1 FROM projects WHERE name_key=? AND id!=?", (key, pid)).fetchone():
        raise ValueError(f"Project name already in use: {name}")
    return name, key


def workspace_path(root, path):
    if not isinstance(path, str) or not os.path.isabs(path) or "\0" in path:
        raise ValueError("Expected an absolute workspace path")
    path = os.path.normpath(path)
    if path == str(root / "workspaces") or path.startswith(str(root / "workspaces") + "/"):
        raise ValueError("Private project directories are automatically assigned")
    return path


def add_workspace(db, pid, path):
    other = db.execute("SELECT project FROM project_workspaces WHERE path=?", (path,)).fetchone()
    if other and other[0] != pid:
        raise ValueError(f"Workspace belongs to another project: {path}")
    db.execute("INSERT OR IGNORE INTO project_workspaces VALUES (?,?)", (path, pid))


def edit(db, root, op, *args):
    with db:
        db.execute("BEGIN IMMEDIATE")
        if op == "project-create":
            pid = uuid.uuid4().hex
            name, key = project_name(db, pid, *args)
            db.execute("INSERT INTO projects VALUES (?,?,?,0,0,NULL)", (pid, name, key))
            return next(p for p in catalog(db, root) if p["id"] == pid)
        pid, value = args
        if not db.execute("SELECT 1 FROM projects WHERE id=?", (pid,)).fetchone():
            raise ValueError("Unknown project")
        if op == "project-rename":
            name, key = project_name(db, pid, value)
            db.execute("UPDATE projects SET name=?, name_key=? WHERE id=?", (name, key, pid))
        elif op in ("project-pin", "project-archive"):
            if value not in (0, 1, "0", "1"):
                raise ValueError("Expected 0 or 1")
            column = "pinned" if op == "project-pin" else "archived"
            db.execute(f"UPDATE projects SET {column}=? WHERE id=?", (int(value), pid))
        elif op in ("workspace-add", "workspace-remove", "workspace-default"):
            path = workspace_path(root, value)
            if op == "workspace-add":
                if not os.path.isdir(path):
                    raise ValueError(f"Missing workspace directory: {path}")
                add_workspace(db, pid, path)
                db.execute("UPDATE projects SET default_path=coalesce(default_path,?) WHERE id=?",
                           (path, pid))
            elif not db.execute("SELECT 1 FROM project_workspaces WHERE project=? AND path=?",
                                (pid, path)).fetchone():
                raise ValueError("Unknown workspace in this project")
            elif op == "workspace-default":
                db.execute("UPDATE projects SET default_path=? WHERE id=?", (path, pid))
            else:
                db.execute("DELETE FROM project_workspaces WHERE path=?", (path,))
                db.execute("""UPDATE projects SET default_path=(
                    SELECT min(path) FROM project_workspaces WHERE project=?)
                    WHERE id=? AND default_path=?""", (pid, pid, path))
        else:
            raise ValueError("Unknown project action")
        return True


def assign(db, uid, pid, inherit):
    with db:
        db.execute("BEGIN IMMEDIATE")
        if uid.startswith("codex:") and db.execute(
                "SELECT 1 FROM codex_internal WHERE sid=?", (uid[6:],)).fetchone():
            raise ValueError("Internal Codex thread")
        if not inherit and not db.execute("SELECT 1 FROM sessions WHERE uid=?", (uid,)).fetchone():
            raise ValueError("Unknown session")
        if not inherit and pid == "auto":
            db.execute("DELETE FROM session_projects WHERE uid=?", (uid,))
            return True
        if pid == "inbox":
            pid = None
        else:
            project = db.execute("SELECT archived FROM projects WHERE id=?", (pid,)).fetchone()
            if project is None:
                raise ValueError("Unknown project")
            if project[0] and not inherit:
                raise ValueError("Unarchive the project before assigning a session")
        if inherit:
            return bool(db.execute("INSERT OR IGNORE INTO session_projects VALUES (?,?,'inherited')",
                                   (uid, pid)).rowcount)
        db.execute("INSERT OR REPLACE INTO session_projects VALUES (?,?,'manual')", (uid, pid))
        return True


def merge_session(db, old, new):
    """Keep explicit assignments when retiring a misindexed continuation."""
    db.execute("""INSERT INTO session_projects SELECT ?,project,source FROM session_projects
        WHERE uid=? ON CONFLICT(uid) DO UPDATE SET project=excluded.project,source=excluded.source
        WHERE excluded.source='manual' AND session_projects.source='inherited'""", (new, old))
    db.execute("DELETE FROM session_projects WHERE uid=?", (old,))


def snapshot(db, root):
    projects = catalog(db, root)
    for project in projects:
        del project["scratch"]  # always derived from the local data directory
    return dict(projects=projects, assignments=[list(row) for row in assignments(db)])


def restore(db, root, data, check_uid, internal):
    """Merge by ID, never take a name or path from an unrelated project."""
    if "projects" not in data and "assignments" not in data:
        return  # legacy backup
    if not isinstance(data["projects"], list) or not isinstance(data["assignments"], list):
        raise ValueError("Invalid project backup")
    # Release only the IDs being restored, inside the caller's transaction.
    # This allows even two projects which exchanged names or paths to revert.
    ids = set()
    for project in data["projects"]:
        pid = project["id"]
        check_project_id(pid)
        if pid in ids:
            raise ValueError("Duplicate project in backup")
        ids.add(pid)
        db.execute("UPDATE projects SET name_key=? WHERE id=?", ("\0" + pid, pid))
        db.execute("DELETE FROM project_workspaces WHERE project=?", (pid,))
    for project in data["projects"]:
        pid = project["id"]
        name, key = project_name(db, pid, project["name"])
        pinned, archived = project["pinned"], project["archived"]
        if (pinned not in (0, 1) or archived not in (0, 1)
                or not isinstance(project["workspaces"], list)):
            raise ValueError("Invalid project in backup")
        paths = [workspace_path(root, path) for path in project["workspaces"]]
        default = project["default"]
        if len(set(paths)) != len(paths) or default not in (paths or [None]):
            raise ValueError("Invalid workspaces in backup")
        db.execute("""INSERT INTO projects VALUES (?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
            name=excluded.name,name_key=excluded.name_key,pinned=excluded.pinned,
            archived=excluded.archived,default_path=excluded.default_path""",
                   (pid, name, key, pinned, archived, default))
        for path in paths:
            add_workspace(db, pid, path)
    sessions = {r["agent"] + ":" + r["sid"] for r in data["sessions"]}
    db.executemany("DELETE FROM session_projects WHERE uid=?", ((uid,) for uid in sessions))
    seen = set()
    for uid, pid, source in data["assignments"]:
        check_uid(uid)
        if (uid in seen or (pid != "inbox" and pid not in ids)
                or source not in ("manual", "inherited") or (source == "manual" and uid not in sessions)):
            raise ValueError("Invalid project assignment in backup")
        seen.add(uid)
        if uid.startswith("codex:") and uid[6:] in internal:
            continue
        db.execute("INSERT OR IGNORE INTO session_projects VALUES (?,?,?)",
                   (uid, None if pid == "inbox" else pid, source))
