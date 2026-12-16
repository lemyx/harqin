# SPDX-License-Identifier: GPL-3.0-or-later
"""One Harqin polling cycle. Run with a user timer, never from a task checkout."""
import argparse
from contextlib import closing
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import harqin_commands as commands
import harqin_github as github
import harqin_doctor as doctor
import harqin_worker as worker


def open_issues(get):
    repo = get("")
    if repo["full_name"] != github.REPO or repo["owner"]["type"] != "User":
        raise ValueError("Wrong repository")
    issues = []
    page = 1
    while True:
        batch = get(f"/issues?state=open&sort=created&direction=asc&per_page=100&page={page}")
        for item in batch:
            author = item.get("user") or {}
            if ("pull_request" not in item and not item["locked"] and item["state"] == "open"
                    and author.get("type") == "User" and author.get("id") == repo["owner"]["id"]
                    and not item.get("performed_via_github_app")):
                issues.append(item)
        if len(batch) < 100:
            return issues
        page += 1


def post(number, body, marker):
    with github.access(comment=True) as token:
        path = f"{github.ROOT}/issues/{number}"
        issue = github.api(path, token)
        if issue["state"] != "open" or issue["locked"] or "pull_request" in issue:
            return
        bot = github.SLUG + "[bot]"
        for page in range(1, (issue["comments"] + 99) // 100 + 1):
            for item in github.api(f"{path}/comments?per_page=100&page={page}", token):
                if ((item.get("user") or {}).get("login") == bot
                        and marker in (item.get("body") or "")):
                    return
        result = github.api(path + "/comments", token, {"body": body + "\n\n" + marker})
        if result["user"]["login"] != bot or marker not in result["body"]:
            raise ValueError("Unexpected comment identity")


def setup(db, initialize):
    db.executescript("""
        CREATE TABLE IF NOT EXISTS task_results (finished INTEGER NOT NULL, result TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS activation (id INTEGER PRIMARY KEY, since TEXT);
        CREATE TABLE IF NOT EXISTS seen (issue INTEGER PRIMARY KEY, version TEXT);
        CREATE TABLE IF NOT EXISTS events (
            issue INTEGER, event TEXT, body TEXT, PRIMARY KEY(issue, event));
        CREATE TABLE IF NOT EXISTS tested (issue INTEGER PRIMARY KEY, sha TEXT);
        CREATE TABLE IF NOT EXISTS failed_edits (
            issue INTEGER PRIMARY KEY, action TEXT NOT NULL, fingerprint TEXT NOT NULL);
    """)
    if initialize:
        start = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        db.execute("INSERT OR IGNORE INTO activation VALUES (1, ?)", (start,))
    row = db.execute("SELECT since FROM activation WHERE id=1").fetchone()
    if not row:
        raise ValueError("Initialize the listener before running it")
    return row[0]


def queue(db, number, event, body):
    db.execute("INSERT OR IGNORE INTO events VALUES (?, ?, ?)", (number, event, body))


def flush(db):
    for number, event, body in db.execute("SELECT * FROM events WHERE body IS NOT NULL ORDER BY rowid"):
        post(number, body, f"<!-- harqin:{number}:{event} -->")
        db.execute("UPDATE events SET body=NULL WHERE issue=? AND event=?", (number, event))


def read(number, token):
    return commands.discussion(number, lambda path: github.api(github.ROOT + path, token))


def action_for(db, number, issue, requests, since):
    """An initial review is independent of the manual command cursor."""
    state = commands.dispatch(number, [], commands.state_path())
    pending = [(cid, body) for cid, body in requests if cid > state["last_id"]]
    if pending:
        # An older parser may already have rejected what is now valid input.
        # Never fall back to earlier commands or supersede a pending stop.
        if (not any(body.strip() == "/stop" for _, body in pending)
                and db.execute("SELECT 1 FROM events WHERE issue=? AND event=?",
                               (number, f"invalid-{pending[-1][0]}")).fetchone()):
            return None
        return commands.dispatch(number, requests, commands.state_path())
    if (not requests and issue["created_at"] > since and not state["last_id"]
            and not db.execute("SELECT 1 FROM events WHERE issue=? AND event='new'",
                               (number,)).fetchone()):
        return {"action": "/review", "instruction": "评审新 Issue，说明验收条件和待确认项"}
    return None


def handle(db, item, token, since):
    number = item["number"]
    version = f'{item["updated_at"]}/{item["comments"]}'
    seen = db.execute("SELECT version FROM seen WHERE issue=?", (number,)).fetchone()
    if seen and seen[0] == version:
        return
    if item["updated_at"] < since:
        return
    issue, originals, history = read(number, token)
    # Only advise on fresh edits. Edited text never enters the command list.
    last_update = seen[0].split("/", 1)[0] if seen else since
    for comment in history:
        created, updated = comment.get("created_at"), comment.get("updated_at")
        if (created and updated and since < created < updated and updated > last_update
                and commands.owner_comment(comment, item["user"])
                and commands.NOTES.match((comment.get("body") or "").lstrip("\r\n"))):
            queue(db, number, f"edited-{comment['id']}",
                  "已编辑的评论不会触发新任务。请另发一条评论，第一行写 "
                  "`/review` 或 `/plan`，从第二行开始填写正文。")
    requests = commands.candidates([c for c in originals if c["created_at"] > since])
    try:
        task = action_for(db, number, issue, requests, since)
    except ValueError as exc:
        if requests:
            queue(db, number, f"invalid-{requests[-1][0]}", f"未执行。{exc}。请另发一条命令。")
        task = None
    if task:
        if task.get("job_id") and task.get("result") == "running" and task["action"] == "/stop":
            # A running manual task belongs to its executor. Do not claim it stopped.
            queue(db, number, f"manual-{task['comment_id']}", "请当前执行者确认任务已停妥。")
            return
        cid = task.get("comment_id")
        if cid:
            issue, originals, history = read(number, token)
            fresh = commands.candidates([c for c in originals if c["created_at"] > since])
            task = commands.dispatch(number, fresh, commands.state_path(), claim=cid)
            if task["command"] in ("/review", "/plan"):
                notes = commands.requirements(dict(fresh)[cid], task["command"])
                if notes:
                    task["requirements"] = notes
                    history = [c for c in history if c["id"] != cid]
        if task["action"] == "/ask":
            source = commands.question_for(originals, cid)
            if not source or len(source[1]) > 8000:
                queue(db, number, str(cid), "请另发 `/ask 你的问题`，问题最多 8000 字符。")
                db.execute("INSERT OR REPLACE INTO seen VALUES (?, ?)", (number, version))
                return
            task["source_id"], task["question"] = source
            history = [c for c in history if c["id"] < cid and c["id"] != task["source_id"]]
        trusted = {c["id"] for c in originals}
        context = [c for c in history if c["id"] in trusted or
                   (c.get("user") or {}).get("login") == worker.BOT]
        run_task(db, issue, context, task, token)
    db.execute("INSERT OR REPLACE INTO seen VALUES (?, ?)", (number, version))


def run_task(db, issue, comments, task, token):
    number = issue["number"]
    cid = task.get("comment_id")
    event = str(cid) if cid else "new"
    # Reserve before invoking a model. Never replay a job after an interrupted process.
    queue(db, number, event, "处理被中断。请核对任务状态后再发新指令。")
    active = cid and task.get("job_id") == cid
    action = task["action"]
    verb = action.split()[0]

    def guard():
        current, latest, _ = read(number, token)
        if current["body"] != issue["body"] or current["title"] != issue["title"]:
            raise InterruptedError("Issue changed")
        if cid:
            body = next((c["body"] for c in latest if c["id"] == cid), "")
            if commands.parse(body or "") != task["command"]:
                raise InterruptedError("Command withdrawn")
            if (task["command"] in ("/review", "/plan")
                    and commands.requirements(body, task["command"]) != task.get("requirements", "")):
                raise InterruptedError("Requirements changed")
        if verb == "/ask" and commands.question_for(latest, cid) != (task["source_id"], task["question"]):
            raise InterruptedError("Question changed")
        for item_id, body in commands.candidates(latest):
            if item_id > (cid or 0) and commands.parse(body).split()[0] not in commands.QUERIES:
                raise InterruptedError("New command")

    result = "done"
    try:
        if verb == "/help":
            body = "### Harqin 命令\n\n" + "\n".join(
                f"- `{name}`　{hint}" for name, hint in commands.COMMANDS.items())
        elif verb == "/doctor":
            guard()
            body = doctor.report(db, number, guard)
            guard()
        elif verb == "/status":
            tested = db.execute("SELECT sha FROM tested WHERE issue=?", (number,)).fetchone()
            body = (f"最近任务 `{task['job'] or '无'}`，状态 `{task['result'] or '空闲'}`。"
                    f"暂停 {'是' if task['paused'] else '否'}。"
                    f"最近通过本机测试的提交 `{tested[0] if tested else '无'}`。")
        elif verb in ("/stop", "/resume"):
            body = task["instruction"] + "。"
        else:
            post(number, f"已接手 `{action}`。{task['instruction']}。",
                 f"<!-- harqin:{number}:{event}-start -->")
            guard()
            body = worker.execute(db, issue, comments, task, guard)
            if verb in ("/review", "/plan", "/review-pr", "/ask"):
                guard()
            if verb == "/ask":
                link = f"https://github.com/{github.REPO}/issues/{number}#issuecomment-{task['source_id']}"
                body = f"回复[你的问题]({link})\n\n{body}"
    except InterruptedError:
        result, body = "stopped", "任务已停止。请核对最新需求和分支状态，已有改动保留。"
    except Exception as exc:
        result = "failed"
        print(f"#{number}: {type(exc).__name__}", file=sys.stderr)
        body = ("处理受阻。请检查本机服务和工作目录。" if not isinstance(exc, worker.Blocked)
                else str(exc))
    if verb in doctor.MODEL_TASKS:
        doctor.record(db, result)
    if active:
        commands.dispatch(number, [], commands.state_path(), finish=(cid, result))
    db.execute("UPDATE events SET body=? WHERE issue=? AND event=?", (body, number, event))


def cycle(db, since):
    flush(db)
    errors = 0
    with github.access() as token:
        for item in open_issues(lambda path: github.api(github.ROOT + path, token)):
            try:
                handle(db, item, token, since)
                flush(db)
            except Exception as exc:
                print(f"Issue #{item['number']}: {type(exc).__name__}", file=sys.stderr)
                errors += 1
    if errors:
        raise ValueError("Some issues require another poll")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--doctor", action="store_true", help="check health with a minimal live model request")
    mode.add_argument("--check", action="store_true", help="list eligible issues without acting")
    mode.add_argument("--check-sandbox", action="store_true", help="test local Codex isolation offline")
    mode.add_argument("--init", action="store_true", help="ignore existing history on first use")
    mode.add_argument("--once", action="store_true", help="run one live cycle")
    args = parser.parse_args()
    os.umask(0o077)
    if args.doctor:
        print(doctor.local_report())
        return
    if args.check_sandbox:
        try:
            worker.check_sandbox()
        except worker.Blocked as exc:
            sys.exit(str(exc))
        print("Codex sandbox OK (read-only, workspace write, private files, network denied)")
        return
    if args.check:
        with github.access() as token:
            items = open_issues(lambda path: github.api(github.ROOT + path, token))
            print(json.dumps({"eligible_issues": [item["number"] for item in items]}))
        return
    root = commands.state_path().parent
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (root / "listener.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with closing(sqlite3.connect(root / "listener.sqlite3", isolation_level=None)) as db:
            since = setup(db, args.init)
            if args.once:
                cycle(db, since)
            else:
                print("Listening for events after", since)


if __name__ == "__main__":
    main()
