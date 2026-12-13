# SPDX-License-Identifier: GPL-3.0-or-later
"""Local Antigravity Desktop ConversationService client for Linux."""
import contextlib
import http.client
import json
import os
from pathlib import Path
import stat
import time

PROC = Path("/proc")


def discover(root):
    """Ignore stale hub files and require one same-user Desktop server."""
    directory = root / "daemon"
    unavailable = "Open Antigravity Desktop, then refresh with g and retry"
    if not directory.is_dir():
        raise ValueError(unavailable)
    info = directory.stat()
    if directory.resolve() != directory or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("Unsafe Antigravity Desktop daemon directory")
    servers = []
    for path in directory.glob("hub_*.json"):
        try:
            info = path.lstat()
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                    or info.st_mode & 0o077 or info.st_nlink != 1 or info.st_size > 8192):
                continue
            data = json.loads(path.read_bytes())
            pid, port, token = data["pid"], data["httpPort"], data["csrfToken"]
            if (type(pid) is not int or pid <= 0 or type(port) is not int or not 0 < port < 65536
                    or path.name != f"hub_{port}.json" or not isinstance(token, str)
                    or not token.isascii() or not token.isprintable() or not token.strip()):
                continue
            proc = PROC / str(pid)
            if (proc.stat().st_uid == os.getuid()
                    and (proc / "exe").resolve(strict=True).name == "language_server"):
                servers.append((proc, port, token))
        except (OSError, ValueError, KeyError, TypeError):
            continue
    if not servers:
        raise ValueError(unavailable)
    if len(servers) != 1:
        raise ValueError("Multiple Antigravity Desktop servers. Keep only one open")
    return servers[0]


def owns_connection(proc, port, client_port):
    """Verify the accepted loopback socket before sending any credentials."""
    local, peer = (f"0100007F:{n:04X}" for n in (port, client_port))
    with (PROC / "net/tcp").open() as table:
        for line in table:
            fields = line.split()
            if fields[1:4] == [local, peer, "01"] and fields[9] != "0":
                target = "socket:[" + fields[9] + "]"
                for fd in (proc / "fd").iterdir():
                    with contextlib.suppress(FileNotFoundError):
                        if os.readlink(fd) == target:
                            return True
    return False


def request(server, method, sid):
    """One direct request, without proxies, redirects, retries or raw error text."""
    proc, port, token = server
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=4)) as conn:
        conn.connect()
        # connect() may complete before the server accepts the connection.
        for delay in (0, 0.01, 0.04, 0.1):
            time.sleep(delay)
            if owns_connection(proc, port, conn.sock.getsockname()[1]):
                break
        else:
            raise ValueError("Cannot verify Antigravity Desktop service")
        conn.request("POST", "/product.v1.ConversationService/" + method,
                     json.dumps({"conversationId": sid}),
                     {"Content-Type": "application/json", "Connect-Protocol-Version": "1",
                      "x-antigravity-csrf-token": token})
        response = conn.getresponse()
        body = json.loads(response.read(1024 * 1024))
        if not isinstance(body, dict):
            raise ValueError("Invalid Desktop response")
        return response.status, body


def check_idle(server, sid):
    try:
        status, data = request(server, "GetConversation", sid)
    except (OSError, ValueError, http.client.HTTPException) as exc:
        raise ValueError("Cannot verify Antigravity Desktop. Reopen Desktop and retry") from exc
    if status != 200 or data.get("id") != sid:
        raise ValueError("Antigravity Desktop did not confirm this conversation ID")
    state = data.get("state")
    if not isinstance(state, dict) or state.get("runState") != "RUN_STATE_IDLE":
        raise ValueError("Antigravity Desktop session is not confirmed idle")


def delete(server, sid):
    """An unexpected response after sending Delete must never trigger a retry."""
    try:
        if request(server, "DeleteConversation", sid) != (200, {}):
            return False
        status, data = request(server, "GetConversation", sid)
        return status == 404 and data.get("code") == "not_found"
    except (OSError, ValueError, http.client.HTTPException):
        return False
