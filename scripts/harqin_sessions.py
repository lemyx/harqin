# SPDX-License-Identifier: GPL-3.0-or-later
"""Local session ownership and native Agent Client Protocol forks."""
import contextlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading

HOME = Path.home()
PROC = Path("/proc")
SESSION_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}")


def lock_owner(paths):
    """Match held locks by device and inode. Never open or acquire the lock."""
    keys = set()
    for path in paths:
        with contextlib.suppress(OSError):
            st = path.stat()
            keys.add(f"{os.major(st.st_dev):02x}:{os.minor(st.st_dev):02x}:{st.st_ino}")
    if keys:
        with (PROC / "locks").open(encoding="ascii") as locks:
            for line in locks:
                fields = line.split()
                if (len(fields) >= 6 and fields[1] in ("FLOCK", "POSIX")
                        and fields[2:4] == ["ADVISORY", "WRITE"] and fields[5] in keys):
                    return int(fields[4])


def registered_owner(path, agent, sid):
    """Verify a live same-user process, including Claude's PID reuse check."""
    with contextlib.suppress(OSError, ValueError, TypeError, IndexError, AttributeError):
        info = json.loads(path.read_text(encoding="utf8"))
        pid = info.get("pid")
        if not isinstance(pid, int) or pid <= 0:
            return
        proc = PROC / str(pid)
        if proc.stat().st_uid != os.getuid():
            return
        stat = (proc / "stat").read_text().rsplit(")", 1)[1].split()
        if stat[0] in ("Z", "X") or str(info.get("procStart", stat[19])) != stat[19]:
            return
        if agent == "claude":
            if info.get("sessionId") != sid or path.stem != str(pid):
                return
            if not info.get("procStart") and (proc / "comm").read_text().strip() != "claude":
                return
        elif not (proc / "comm").read_text().strip().startswith(("kiro", "kas")):
            return
        return pid


def kiro_lease(sid):
    return HOME / ".kiro/session-leases" / (sid + ".lease")


def kiro_lease_owner(sid, parent=None):
    """Verify Kiro V3's local Node worker and its live CLI parent."""
    path = kiro_lease(sid)
    if not os.path.lexists(path):
        return
    if (path.resolve(strict=True) != path or not path.is_file()
            or path.stat().st_uid != os.getuid() or path.stat().st_nlink != 1):
        raise ValueError("Unsafe Kiro session lease")
    info = json.loads(path.read_text(encoding="utf8"))
    if not isinstance(info, dict):
        return
    pid, ppid = info.get("pid"), info.get("parentPid")
    if (info.get("v") != 1 or info.get("hostId") != os.uname().nodename
            or type(pid) is not int or pid <= 0 or type(ppid) is not int or ppid <= 0
            or (parent is not None and ppid != parent)):
        return
    worker, cli = PROC / str(pid), PROC / str(ppid)
    if (worker.stat().st_uid == cli.stat().st_uid == os.getuid()
            and (worker / "stat").read_text().rsplit(")", 1)[1].split()[1] == str(ppid)
            and (parent is not None or (cli / "comm").read_bytes().strip().startswith(b"kiro-cli"))):
        return pid


def kiro_owner(sid, strict=False):
    """Handle per-session files, directory sessions and explicit CLI resumes."""
    root = HOME / ".kiro/sessions"
    with contextlib.suppress(FileNotFoundError, ProcessLookupError):
        pid = kiro_lease_owner(sid)
        if pid:
            return pid
    paths = []
    for path in root.rglob(sid + "*"):
        if path.name == sid and path.is_dir():
            paths.extend(path / name for name in (".lock", "session.lock", "session.json.lock",
                                                    "messages.jsonl.lock", "messages.jsonl"))
        elif path.name in (sid + ".lock", sid + ".json.lock", sid + ".jsonl.lock", sid + ".jsonl"):
            paths.append(path)
    with (contextlib.nullcontext() if strict else contextlib.suppress(OSError)):
        pid = lock_owner(paths)
        if pid:
            return pid
    for path in paths:
        if path.name.endswith(".lock"):
            pid = registered_owner(path, "kiro", sid)
            if pid:
                return pid
    # Older CLI sessions can be stored together in one SQLite database.
    # A database lock or matching working directory cannot identify a session.
    ignored = (FileNotFoundError, ProcessLookupError) if strict else (OSError, UnicodeError)
    for proc in PROC.iterdir():
        with contextlib.suppress(*ignored):
            if not proc.name.isdigit() or proc.stat().st_uid != os.getuid():
                continue
            if not (proc / "comm").read_bytes().startswith(b"kiro-cli"):
                continue
            args = (proc / "cmdline").read_bytes().decode().split("\0")[1:]
            if "--" in args:
                args = args[:args.index("--")]
            if ("--resume-id=" + sid in args or
                    any(a == "--resume-id" and b == sid for a, b in zip(args, args[1:]))):
                return int(proc.name)


def owner(agent, sid):
    """Return a local PID if supported. Do not infer ownership from stale files."""
    if not sys.platform.startswith("linux") or not SESSION_ID.fullmatch(sid):
        return
    with contextlib.suppress(OSError, ValueError):
        if agent == "codex":
            root = Path(os.environ.get("CODEX_HOME") or HOME / ".codex")
            return lock_owner([root / "thread-writer-locks" / (sid + ".lock")])
        if agent in ("agy", "agy-desktop"):
            folder = "antigravity-cli" if agent == "agy" else "antigravity"
            return lock_owner([HOME / ".gemini" / folder / "presence" / (sid + ".lock")])
        if agent == "claude":
            root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or HOME / ".claude")
            for path in (root / "sessions").glob("[0-9]*.json"):
                pid = registered_owner(path, agent, sid)
                if pid:
                    return pid
        if agent == "kiro":
            return kiro_owner(sid)


def acp_fork(agent, sid, cwd, binary):
    """Fork via ACP without loading the original or sending a model prompt."""
    return _acp_session(agent, sid, cwd, binary)


class NoSessionDelete(ValueError):
    """The ACP handshake succeeded without a session/delete capability."""


def acp_delete(agent, sid, guard):
    """Use only an advertised native delete operation under GUARD."""
    binary = {"agy": "agy", "kiro": "kiro-cli"}[agent]
    return _acp_session(agent, sid, HOME, binary, guard)


def _acp_session(agent, sid, cwd, binary, delete_guard=None):
    flags = {"agy": ["--disable-telemetry"],
             "kiro": ["--agent-engine", "v3", "--workspace-trust", "untrusted"]}
    if agent not in flags or not SESSION_ID.fullmatch(sid):
        raise ValueError("Unsupported agent or session ID")
    proc = subprocess.Popen([binary, "acp", *flags[agent]], cwd=cwd,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, encoding="utf8")

    def request(n, method, params):
        packet = {"jsonrpc": "2.0", "id": n, "method": method, "params": params}
        proc.stdin.write(json.dumps(packet) + "\n")
        proc.stdin.flush()
        for line in proc.stdout:
            reply = json.loads(line)
            if "method" in reply:
                if "id" in reply:
                    raise RuntimeError("Agent requested interactive access")
                continue
            if reply.get("id") == n:
                if "error" in reply:
                    raise RuntimeError(f"{method} rejected by {agent}")
                return reply["result"]
        raise RuntimeError("ACP exited or timed out")

    # Offline V3 startup plus native lease acquisition can exceed 15s.
    timer = threading.Timer(35 if agent == "kiro" and delete_guard else 15, proc.kill)
    timer.start()
    try:
        init = request(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {},
                        "clientInfo": {"name": "harqin", "version": "1"}})
        caps = init.get("agentCapabilities", {}).get("sessionCapabilities", {})
        if delete_guard is not None:
            if not isinstance(caps.get("delete"), dict):
                raise NoSessionDelete("CLI lacks ACP session deletion. Check login and version")
            with delete_guard(proc, request, init) as request_id:
                result = request(request_id, "session/delete", {"sessionId": sid})
                if not isinstance(result, dict) or result.get("deleted") is False:
                    raise RuntimeError("Unconfirmed deletion")
            return
        if not isinstance(caps.get("fork"), dict):
            raise RuntimeError("Native fork unavailable. Check CLI login and version")
        result = request(2, "session/fork", {"sessionId": sid, "cwd": os.path.abspath(cwd),
                                             "mcpServers": []})
        new = result.get("sessionId")
        if not isinstance(new, str) or not SESSION_ID.fullmatch(new) or new == sid:
            raise RuntimeError("Fork returned no distinct session ID")
        return new
    finally:
        # Release the new session before the interactive CLI takes ownership.
        timer.cancel()
        with contextlib.suppress(OSError):
            proc.stdin.close()
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        proc.stdout.close()
