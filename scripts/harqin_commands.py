# SPDX-License-Identifier: GPL-3.0-or-later
"""Preview or claim a Harqin Issue command for a manually invoked local agent."""
import argparse
from contextlib import closing
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
from urllib.request import Request, urlopen

# Also support python -I when running this trusted checkout.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import harqin_github as github

REPO = github.REPO
API = "https://api.github.com/repos/" + REPO
COMMANDS = {
    "/help": "列出命令和权限",
    "/ask [问题]": "只读回答问题，省略问题时回答维护者上一条普通留言",
    "/review [正文]": "评审需求，列出风险和待确认项，可附多行正文",
    "/plan [正文]": "整理方案和验收清单，可附多行正文",
    "/implement [codex|claude|kiro|agy]": "按确认的方案在本机开发、测试和提交",
    "/test [SHA]": "在任务提交上运行本机测试",
    "/doctor": "检查本机监听器、登录和沙箱，发起一次最小模型请求",
    "/status": "报告本机进度和阻塞项",
    "/stop": "在安全检查点暂停任务，保留改动",
    "/resume": "解除暂停，等待下一条命令",
    "/retry": "重试上次失败的非发布任务",
    "/pr [--draft] [SHA]": "推送已验收的任务提交，CI 通过后转为待审，--draft 保留草稿",
    "/ready [SHA]": "核对现有草稿 PR 和 CI，转为待审，不推送",
    "/ci [SHA]": "查看 GitHub 检查结果",
    "/review-pr": "评审关联 PR，不修改代码",
    "/fix": "在原分支本地修复已确认的评审意见并测试",
}
USAGE = {key.split()[0]: key for key in COMMANDS}
QUERIES = {"/doctor", "/help", "/status", "/ci", "/ask"}
NOTES = re.compile(r"(/review|/plan)(?:$| |\r?\n)")


def requirements(body, verb):
    """Read notes from the same verified comment, never as another command."""
    return body.lstrip("\r\n")[len(verb):].strip()


def parse(body):
    """Return a canonical command without any free-form comment text."""
    line = body.strip("\r\n").rstrip(" \t")
    if not line.startswith("/"):
        return None
    if re.match(r"/ask(?:$| |\r?\n)", line):
        return "/ask"
    match = NOTES.match(line)
    if match:
        verb = match[1]
        if len(requirements(line, verb)) > 8000:
            raise ValueError(f"{verb} 正文最多 8000 字符")
        return verb
    command, _, arg = line.partition(" ")
    if command in USAGE:
        if not arg:
            return command
        if command == "/implement" and arg in ("codex", "claude", "kiro", "agy"):
            return line
        if command == "/pr" and arg == "--draft":
            return line
        if command == "/pr" and arg.startswith("--draft "):
            arg = arg[len("--draft "):]
        if command in ("/test", "/pr", "/ci", "/ready") and re.fullmatch("[0-9a-f]{40}", arg):
            return line
    # Do not echo potentially sensitive or executable comment text.
    name = line.split()[0]
    raise ValueError("命令格式有误，用法为 " + USAGE.get(name, "/help"))


def fetch(url):
    request = Request(url, headers={"Accept": "application/vnd.github+json",
                                    "User-Agent": "harqin-commands"})
    with urlopen(request, timeout=15) as response:
        return json.load(response)


def requests_for(number):
    """Prefer the local GitHub App. Only use anonymous reads when unconfigured."""
    if github.CONFIG.exists() or github.CONFIG.is_symlink():
        with github.access() as token:
            return snapshot(number, lambda path: github.api(github.ROOT + path, token))
    return snapshot(number, lambda path: fetch(API + path))


def owner_comment(item, owner):
    user = item.get("user") or {}
    return (user.get("type") == "User" and user.get("id") == owner["id"]
            and not item.get("performed_via_github_app"))


def discussion(number, get):
    """Read a complete, ordered snapshot from the public repository."""
    repo = get("")
    owner = repo["owner"]
    if repo["full_name"] != REPO or owner["type"] != "User":
        raise ValueError("Unexpected repository or owner")
    url = f"{API}/issues/{number}"
    issue = get(f"/issues/{number}")
    if (issue["url"] != url or "pull_request" in issue or issue["state"] != "open"
            or issue["locked"]):
        raise ValueError("Expected an open, unlocked Harqin issue")
    comments = []
    for page in range(1, (issue["comments"] + 99) // 100 + 1):
        comments.extend(get(f"/issues/{number}/comments?per_page=100&page={page}"))
    ids = [item["id"] for item in comments]
    if (len(ids) != issue["comments"] or ids != sorted(set(ids))
            or any(item["issue_url"] != url for item in comments)):
        raise ValueError("Comment history changed or incomplete. Read the issue again")
    original = []
    for item in comments:
        if (not owner_comment(item, owner)
                or not item.get("created_at") or item["created_at"] != item["updated_at"]):
            continue
        original.append(item)
    return issue, original, comments


def candidates(original):
    return [(item["id"], item["body"]) for item in original
            if (item.get("body") or "").lstrip("\r\n").startswith("/")]


def question_for(original, cid):
    """Resolve an /ask against previously verified owner comments only."""
    previous = None
    for item in original:
        text = (item.get("body") or "").strip()
        if item["id"] == cid:
            question = text[len("/ask"):].strip()
            return (cid, question) if question else previous
        if item["id"] < cid and text and not text.startswith("/"):
            previous = (item["id"], text)
    return None


def snapshot(number, get):
    return candidates(discussion(number, get)[1])


def state_path():
    root = os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state"
    return Path(root) / "harqin-agent" / "commands.sqlite3"


def dispatch(number, requests, path, claim=None, finish=None):
    """Serialize claims across worktrees. Never execute or persist comment text."""
    write = claim is not None or finish is not None
    if write:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    database = path if path.exists() or write else ":memory:"
    with closing(sqlite3.connect(database)) as db, db:
        db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
        db.execute("""CREATE TABLE IF NOT EXISTS tasks (
            issue INTEGER PRIMARY KEY, last_id INTEGER, paused INTEGER,
            job_id INTEGER, job TEXT, result TEXT)""")
        row = db.execute("SELECT last_id, paused, job_id, job, result FROM tasks WHERE issue=?",
                         (number,)).fetchone()
        last, paused, job_id, job, result = row or (0, False, None, None, None)
        report = dict(repo=REPO, issue=number, paused=bool(paused), job_id=job_id,
                      job=job, result=result, last_id=last)
        if finish:
            if job_id != finish[0] or result != "running":
                raise ValueError("No matching running job")
            db.execute("UPDATE tasks SET result=? WHERE issue=?", (finish[1], number))
            return dict(report, result=finish[1])

        pending = [(cid, body) for cid, body in requests if cid > last]
        if not pending:
            if claim is not None:
                raise ValueError("No new command to claim")
            return dict(report, state="waiting" if paused or result == "running" else "idle")
        # A later request cannot silently replace an unacknowledged stop.
        cid, body = next((pair for pair in pending if pair[1].strip() == "/stop"), pending[-1])
        if claim is not None and claim != cid:
            raise ValueError("Stale comment ID. Preview the issue again")
        command = parse(body)
        verb = command.split()[0]
        action = command
        if verb == "/retry":
            if result != "failed" or job.split()[0] in ("/pr", "/ready"):
                raise ValueError("No retryable job. Publishing requires a new /pr or /ready")
            action = job
        if verb == "/resume" and not paused:
            raise ValueError("Issue is not paused")
        if verb == "/ask" and paused:
            raise ValueError("任务已暂停，请先用 /resume 解除暂停")
        if verb not in QUERIES | {"/stop", "/resume"} and (paused or result == "running"):
            raise ValueError("Issue paused or busy. Check /status")
        report.update(comment_id=cid, command=command, action=action,
                      instruction=COMMANDS[USAGE[action.split()[0]]])
        if verb in ("/pr", "/ready"):
            report["push"] = verb == "/pr"
            report["review"] = "draft" if "--draft" in command.split() else "after-ci"
        if verb == "/help":
            report["help"] = COMMANDS
        if claim is None:
            return dict(report, state="preview")

        if verb == "/stop":
            paused = True
            if result == "running":
                result = "stopped"
        elif verb == "/resume":
            paused = False
        elif verb not in QUERIES:
            job_id, job, result = cid, action, "running"
        db.execute("INSERT OR REPLACE INTO tasks VALUES (?, ?, ?, ?, ?, ?)",
                   (number, cid, paused, job_id, job, result))
        return dict(report, state="claimed", last_id=cid, paused=bool(paused),
                    job_id=job_id, job=job, result=result)


def check_authorization(issue, job_id, sha, token):
    requests = snapshot(issue, lambda path: github.api(github.ROOT + path, token))
    state = dispatch(issue, [], state_path())
    job = state["job"]
    if (state["paused"] or state["job_id"] != job_id or state["result"] != "running"
            or job not in ("/pr", "/ready", "/pr " + sha, "/ready " + sha)):
        raise ValueError("Expected a running /pr or /ready job for this commit")
    comments = dict(requests)
    if parse(comments.get(job_id, "")) != job:
        raise ValueError("Publishing command changed or disappeared")
    for cid, body in requests:
        if cid > job_id and parse(body).split()[0] not in QUERIES:
            raise ValueError("New command received. Stop and recheck the issue")


def review(issue, args):
    pr, sha = args[-2:]
    number = positive(pr)
    if not re.fullmatch("[0-9a-f]{40}", sha):
        raise ValueError("Expected full lowercase commit SHA")
    if len(args) == 2:
        with github.access("read") as token:
            return github.inspect_pr(token, issue, number, sha)
    job_id = positive(args[0])
    return github.promote(issue, number, sha,
                          lambda token: check_authorization(issue, job_id, sha, token))


def positive(value):
    number = int(value)
    if not 0 < number < 2**63:
        raise ValueError("Expected a positive ID")
    return number


def main():
    usage = "\n".join(f"{name}  {hint}" for name, hint in COMMANDS.items())
    parser = argparse.ArgumentParser(description=__doc__, epilog=usage,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("issue", type=positive)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--claim", type=positive, metavar="COMMENT_ID",
                      help="recheck and reserve the previewed command without executing it")
    mode.add_argument("--finish", nargs=2, metavar=("COMMENT_ID", "RESULT"),
                      help="record done, failed or stopped for the running job")
    mode.add_argument("--check-pr", nargs=2, metavar=("PR", "SHA"),
                      help="inspect the task PR and CI without changing it")
    mode.add_argument("--promote", nargs=3, metavar=("JOB_ID", "PR", "SHA"),
                      help="wait for CI and mark a claimed /pr or /ready job ready for review")
    args = parser.parse_args()
    try:
        if args.check_pr or args.promote:
            print(json.dumps(review(args.issue, args.check_pr or args.promote), indent=2))
            return
        finish = None
        if args.finish:
            if args.finish[1] not in ("done", "failed", "stopped"):
                parser.error("expected done, failed or stopped")
            finish = positive(args.finish[0]), args.finish[1]
        requests = [] if finish else list(requests_for(args.issue))
        output = dispatch(args.issue, requests, state_path(), args.claim, finish)
    except (ValueError, OSError, KeyError, TypeError, sqlite3.Error) as exc:
        sys.exit(f"Cannot dispatch: {exc}")
    print(json.dumps(output, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
