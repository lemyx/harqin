# SPDX-License-Identifier: GPL-3.0-or-later
"""Delete one verified local Claude transcript and its private sidecars."""
import contextlib
import fcntl
import json
import os
from pathlib import Path
import signal
import stat
import uuid

from harqin_sessions import owner


def snapshot(path):
    info = path.lstat()
    if (path.resolve(strict=True) != path or info.st_uid != os.getuid()
            or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1):
        raise ValueError("Unsafe or shared Claude file")
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def inventory(root, sid):
    """Match the SDK's single-session scope. Never follow an index path."""
    projects = root / "projects"
    matches = []
    for project in projects.iterdir():
        if not stat.S_ISDIR(project.stat().st_mode):
            continue
        path = project / (sid + ".jsonl")
        for candidate in (path, project / sid):
            try:
                candidate.lstat()
            except FileNotFoundError:
                continue
            matches.append(path)
            break
    if len(matches) != 1:
        raise ValueError("Missing or ambiguous Claude session")
    main = matches[0]
    files = {main: snapshot(main)}
    dirs = {}

    def visit(directory):
        info = directory.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
                or directory.resolve(strict=True) != directory or info.st_dev != files[main][0]
                or os.path.ismount(directory)):
            raise ValueError("Unsafe Claude session directory")
        for child in directory.iterdir():
            if directory == sibling and (child.name not in ("subagents", "tool-results") or not child.is_dir()):
                raise ValueError("Unexpected Claude session files. Inspect the session directory")
            if child.is_dir():
                visit(child)
            else:
                files[child] = snapshot(child)
        dirs[directory] = info.st_dev, info.st_ino

    sibling = main.with_suffix("")
    try:
        sibling.lstat()
    except FileNotFoundError:
        pass
    else:
        visit(sibling)
    return main, files, dirs


def verify_session(stream, sid):
    found = False
    for line in stream:
        if not line.strip():
            continue
        item = json.loads(line)
        if not isinstance(item, dict) or item.get("sessionId", sid) != sid:
            raise ValueError("Claude transcript session ID mismatch")
        if item.get("sessionId") == sid and item.get("type") in ("user", "assistant"):
            found = True
    if not found:
        raise ValueError("No matching Claude messages")


def delete(sid, stamp):
    """Hold Linux write leases against competing opens through the final unlink."""
    if len(sid) != 36 or str(uuid.UUID(sid)) != sid:
        raise ValueError("Claude deletion requires a session UUID")
    root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude")
    main, files, dirs = inventory(root, sid)
    if json.loads(stamp)[:4] != [2, str(main), files[main][3], files[main][2]]:
        raise ValueError("Claude transcript changed. Refresh History first")
    if not hasattr(fcntl, "F_SETLEASE"):
        raise ValueError("Claude deletion requires Linux file leases")
    with contextlib.ExitStack() as stack:
        # A concurrent open asks Linux to break our lease. Do not let SIGIO
        # terminate a mixed batch. F_GETLEASE reports the requested downgrade.
        previous = signal.signal(signal.SIGIO, signal.SIG_IGN)
        stack.callback(signal.signal, signal.SIGIO, previous)
        handles = {}
        for path, expected in files.items():
            fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
            stack.callback(os.close, fd)
            if not os.path.samestat(path.lstat(), os.fstat(fd)) or snapshot(path) != expected:
                raise ValueError("Claude file replaced. Refresh History first")
            try:
                fcntl.fcntl(fd, fcntl.F_SETLEASE, fcntl.F_WRLCK)
            except OSError as exc:
                raise ValueError("Claude file in use or exclusive lease unavailable") from exc
            handles[path] = fd
        with os.fdopen(handles[main], "rb", closefd=False) as stream:
            verify_session(stream, sid)
        if (inventory(root, sid) != (main, files, dirs) or owner("claude", sid)
                or any(fcntl.fcntl(fd, fcntl.F_GETLEASE) != fcntl.F_WRLCK for fd in handles.values())):
            raise ValueError("Claude session changed or in use")
        # Remove only inventoried files. Unknown new entries prevent rmdir.
        # Keep the primary transcript until every sidecar has been removed.
        try:
            for path in [p for p in files if p != main] + list(dirs) + [main]:
                if path in files:
                    if (snapshot(path) != files[path]
                            or fcntl.fcntl(handles[path], fcntl.F_GETLEASE) != fcntl.F_WRLCK):
                        raise RuntimeError("Claude file changed")
                    path.unlink()
                else:
                    info = path.lstat()
                    if (info.st_dev, info.st_ino) != dirs[path]:
                        raise RuntimeError("Claude directory changed")
                    path.rmdir()
        except (OSError, ValueError, RuntimeError) as exc:
            raise RuntimeError("Claude deletion incomplete") from exc
    return main, main.with_suffix("")
