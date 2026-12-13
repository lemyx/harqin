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
def access(pulls=None, *, comment=False):
    """Scope writes to explicit comment or PR operations."""
    permissions = {"issues": "write" if comment else "read"}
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


PULL = """
query($number: Int!) {
  repository(owner: "lemyx", name: "harqin") {
    pullRequest(number: $number) {
      id state isDraft author { __typename login } baseRefName headRefName headRefOid
      headRepository { nameWithOwner } autoMergeRequest { enabledAt }
      commits(last: 1) { nodes { commit {
        oid statusCheckRollup {
          state contexts(first: 100) {
            pageInfo { hasNextPage }
            nodes {
              __typename
              ... on StatusContext { state }
              ... on CheckRun {
                name status conclusion
                checkSuite { app { slug } workflowRun { event workflow { name } } }
              }
            }
          }
        }
      } } }
    }
  }
}
"""
READY = """
mutation($id: ID!) {
  markPullRequestReadyForReview(input: {pullRequestId: $id}) {
    pullRequest { id isDraft headRefOid }
  }
}
"""


def graphql(token, query, **variables):
    response = api("/graphql", token, {"query": query, "variables": variables})
    if response.get("errors") or not response.get("data"):
        raise ValueError("GitHub GraphQL request failed. Recheck PR state and permissions")
    return response["data"]


def ci_state(rollup):
    """Require both workflow events and both Herdrel variants for this exact head."""
    if not rollup:
        return "pending"
    contexts = rollup["contexts"]
    if contexts["pageInfo"]["hasNextPage"]:
        raise ValueError("Incomplete CI results")
    needed = {(event, variant) for event in ("push", "pull_request")
              for variant in ("pinned", "upstream")}
    pending = rollup["state"] != "SUCCESS"
    if rollup["state"] in ("FAILURE", "ERROR"):
        return "failed"
    for item in contexts["nodes"]:
        if item["__typename"] == "StatusContext":
            if item["state"] in ("FAILURE", "ERROR"):
                return "failed"
            pending |= item["state"] != "SUCCESS"
            continue
        if item["__typename"] != "CheckRun":
            raise ValueError("Unknown CI check type")
        if item["status"] != "COMPLETED":
            pending = True
            continue
        if item["conclusion"] != "SUCCESS":
            return "failed"
        suite = item["checkSuite"]
        run = suite.get("workflowRun")
        if (run and suite["app"]["slug"] == "github-actions"
                and run["workflow"]["name"] == "Harqin compatibility"):
            variant = item["name"].split(" / Herdrel ")[-1]
            needed.discard((run["event"], variant))
    return "pending" if pending or needed else "success"


def inspect_pr(token, issue, number, sha):
    data = graphql(token, PULL, number=number)
    pr = data["repository"]["pullRequest"]
    if (not pr or pr["state"] != "OPEN" or pr["baseRefName"] != "main"
            or pr["headRepository"]["nameWithOwner"] != REPO
            or not pr["headRefName"].partition("/")[2].startswith(f"{issue}-")
            or pr["author"] != {"__typename": "Bot", "login": SLUG}
            or pr["autoMergeRequest"] is not None):
        raise ValueError("Expected the open Harqin Agent task PR without auto-merge")
    commit, = pr["commits"]["nodes"]
    if pr["headRefOid"] != sha or commit["commit"]["oid"] != sha:
        raise ValueError("PR head changed. Review the new commit first")
    return dict(pr=number, id=pr["id"], sha=sha, draft=pr["isDraft"],
                ci=ci_state(commit["commit"]["statusCheckRollup"]))


def promote(issue, number, sha, guard):
    """Wait with read access, then recheck authorization and CI before one mutation."""
    with access("read") as token:
        deadline = time.monotonic() + 900
        while True:
            guard(token)
            status = inspect_pr(token, issue, number, sha)
            if status["ci"] == "failed":
                raise ValueError("CI did not pass. Review the failed checks")
            if time.monotonic() >= deadline:
                raise ValueError("Timed out waiting for complete CI results")
            if status["ci"] == "success":
                break
            time.sleep(15)
    if not status["draft"]:
        return status
    with access("write") as token:
        guard(token)
        current = inspect_pr(token, issue, number, sha)
        if current != status:
            raise ValueError("PR or CI changed. Check the PR before proceeding")
        data = graphql(token, READY, id=current["id"])
        result = data["markPullRequestReadyForReview"]["pullRequest"]
        if result != dict(id=current["id"], headRefOid=sha, isDraft=False):
            raise ValueError("Unexpected mutation result. Check the PR before retrying")
        return dict(current, draft=False)
