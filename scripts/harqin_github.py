# SPDX-License-Identifier: GPL-3.0-or-later
"""Short-lived, single-repository GitHub App access for the Harqin maintainer."""
from contextlib import contextmanager
from http.client import HTTPSConnection, HTTPException
import json
import os
from pathlib import Path
import stat
import time

REPO = "lemyx/harqin"
ROOT = "/repos/" + REPO
SLUG = "harqin-agent"
CONFIG = Path.home() / ".config/harqin-agent/app.json"


def api(path, token, data=None, method=None):
    """Never follow redirects, log a response body or send credentials to another host."""
    connection = HTTPSConnection("api.github.com", timeout=20)
    headers = {"Authorization": "Bearer " + token, "User-Agent": SLUG,
               "Content-Type": "application/json", "Accept": "application/vnd.github+json"}
    try:
        body = json.dumps(data) if data is not None else None
        connection.request(method or ("POST" if body else "GET"), path, body, headers)
        response = connection.getresponse()
        if response.status not in (200, 201, 204):
            raise ValueError(f"GitHub HTTP {response.status} for {path}")
        if response.status != 204:
            return json.load(response)
    except HTTPException:
        raise ValueError("Incomplete GitHub response") from None
    finally:
        connection.close()


def sign():
    try:
        import jwt
    except ImportError:
        raise ValueError("GitHub App access requires PyJWT[crypto]") from None
    with os.fdopen(os.open(CONFIG, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)) as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("Expected a private, owner-only App config")
        config = json.load(stream)
    if config["slug"] != SLUG:
        raise ValueError("Unexpected App configuration")
    now = int(time.time())
    try:
        return jwt.encode({"iss": config["client_id"], "iat": now - 60, "exp": now + 450},
                          config["pem"], algorithm="RS256")
    except Exception:
        raise ValueError("Cannot sign GitHub App request. Check PyJWT[crypto] and config") from None


@contextmanager
def access(pulls=None):
    """Always request Issues read. Request PR access only when inspecting or promoting."""
    permissions = {"issues": "read"}
    if pulls in ("read", "write"):
        permissions["pull_requests"] = pulls
    signed = sign()
    installation = api(ROOT + "/installation", signed)
    if (installation["app_slug"] != SLUG or installation["account"]["login"] != REPO.split("/")[0]
            or installation.get("suspended_at")):
        raise ValueError("Unexpected or suspended GitHub App installation")
    grant = api(f"/app/installations/{installation['id']}/access_tokens", signed,
                {"repositories": [REPO.split("/")[1]], "permissions": permissions})
    token = grant["token"]
    try:
        actual = dict(grant["permissions"])
        if (actual.pop("metadata", "read") != "read" or actual != permissions
                or [repo["full_name"] for repo in grant["repositories"]] != [REPO]):
            raise ValueError("Unexpected GitHub App token scope")
        yield token
    finally:
        api("/installation/token", token, method="DELETE")
