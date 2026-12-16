# SPDX-License-Identifier: GPL-3.0-or-later
"""Owner-requested health checks. Return only fixed labels, counts and a CLI version."""
from contextlib import closing
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time

import harqin_commands as commands
import harqin_github as github
import harqin_worker as worker

MODEL_TASKS = {"/ask", "/review", "/plan", "/review-pr", "/implement", "/fix"}
DAY = 24 * 60 * 60


def record(db, result):
    now = int(time.time())
    db.execute("DELETE FROM task_results WHERE finished < ?", (now - DAY,))
    db.execute("INSERT INTO task_results VALUES (?, ?)", (now, result))


def statistics(db):
    if not db or not db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='task_results'").fetchone():
        return "尚无统计"
    counts = dict(db.execute("SELECT result, count(*) FROM task_results WHERE finished >= ? GROUP BY result",
                             (int(time.time()) - DAY,)))
    return "，".join(f"{label} {counts.get(key, 0)}" for key, label in
                    (("done", "成功"), ("failed", "失败"), ("stopped", "停止")))


def command(argv):
    try:
        return subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=8, check=True).stdout.decode().strip()
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return None


def workspace_status(number):
    if number is None:
        return "可用" if (worker.ROOT / ".git").exists() else "请检查监听器目录"
    root = commands.state_path().parent / "worktrees"
    if not (root / str(number)).exists() and not (root / f"{number}.path").exists():
        return "尚未创建"
    try:
        path = worker.workspace(number)
        return "有未提交改动" if worker.git(path, "status", "--porcelain", timeout=8) else "干净"
    except (worker.Blocked, OSError, subprocess.SubprocessError, ValueError):
        return "请在主机核对"


def probe(guard):
    """Exercise the real exec profile once in an empty, read-only workspace."""
    prompt = "Connectivity check. Use no tools. Return done true and summary OK."
    with worker.agent_temp() as tmp:
        work = Path(tmp) / "work"
        work.mkdir()
        (work / ".git").write_text("gitdir: placeholder\n")
        try:
            result = worker.invoke(work, prompt, guard, False, time.monotonic() + 60)
        except worker.CodexError as exc:
            print(f"/doctor codex={exc.failure.category} exit={exc.status}", file=sys.stderr)
            return exc.failure.message
        except worker.Blocked:
            return "启动失败，请在主机检查隔离环境"
        return "通过" if result == {"done": True, "summary": "OK"} else "回复格式异常"


def report(db, number, guard, *, github_ok=True):
    version = command(["codex", "--version"])
    cli = version if version and re.fullmatch(r"codex-cli \d+\.\d+\.\d+", version) else "无法确认版本"
    timer = command(["systemctl", "--user", "is-active", "harqin-listener.timer"]) == "active"
    login = command(["codex", "login", "status"]) is not None and (Path.home() / ".codex/auth.json").is_file()
    try:
        worker.check_sandbox()
        sandbox = True
    except (worker.Blocked, OSError):
        sandbox = False
    guard()
    network = probe(guard) if login and sandbox else "跳过，请先检查登录和沙箱"
    return "\n".join([
        "### Harqin Agent 健康检查",
        f"- Codex CLI · {cli}",
        "- 本机登录 · " + ("已登录" if login else "未确认"),
        "- GitHub App · " + ("读取正常" if github_ok else "无法读取仓库"),
        "- 只读与可写沙箱 · " + ("通过" if sandbox else "未通过"),
        f"- OpenAI 模型请求 · {network}",
        "- 轮询定时器 · " + ("运行中" if timer else "未确认"),
        f"- {'任务' if number else '监听器'}目录 · {workspace_status(number)}",
        f"- 近 24 小时模型任务（自升级起） · {statistics(db)}",
    ])


def local_report():
    """Never claim a task or initialize state during a manual check."""
    try:
        with github.access() as token:
            github_ok = github.api(github.ROOT, token)["full_name"] == github.REPO
    except (OSError, ValueError, KeyError, TypeError):
        github_ok = False
    path = commands.state_path().parent / "listener.sqlite3"
    if not path.exists():
        return report(None, None, lambda: None, github_ok=github_ok)
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        return report(db, None, lambda: None, github_ok=github_ok)
