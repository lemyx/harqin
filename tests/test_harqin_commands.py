# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise manual Issue dispatch without a network or a real agent."""
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import call, patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/harqin_commands.py"
SPEC = importlib.util.spec_from_file_location("harqin_commands", SCRIPT)
commands = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(commands)
SHA = "a1" * 20


class Grammar(unittest.TestCase):
    def test_commands(self):
        for verb in ("/help", "/review", "/plan", "/implement", "/test", "/pr", "/ci",
                     "/doctor", "/status", "/stop", "/resume", "/retry", "/review-pr", "/fix"):
            self.assertEqual(commands.parse(verb), verb)
        for agent in ("codex", "kiro", "agy", "claude"):
            line = "/implement " + agent
            self.assertEqual(commands.parse("\r\n" + line + " \r\n"), line)
        for verb in ("/pr", "/ci", "/test"):
            self.assertEqual(commands.parse(verb + " " + SHA), verb + " " + SHA)

    def test_ask_canonicalizes_only_the_command(self):
        for body in ("/ask", "/ask 为什么？", "/ask\n为什么？\n第二问", "/ask\r\n/pr"):
            self.assertEqual(commands.parse(body), "/ask")
        for body in ("/asking", "/ask-me", "/ASK text", "/ask\tquestion", "/fix\n/ask"):
            with self.assertRaises(ValueError):
                commands.parse(body)

    def test_review_and_plan_accept_only_delimited_notes(self):
        for verb in ("/review", "/plan"):
            for suffix in (" 重点\n- 验收", "\n/ask", "\r\n/pr", " " + "字" * 8000):
                self.assertEqual(commands.parse(verb + suffix), verb)
            for suffix in ("ing", "-extra", "\ttext", "\n" + "字" * 8001):
                with self.assertRaises(ValueError):
                    commands.parse(verb + suffix)
        for body in ("/review-pr\n正文", "/implement\n正文", "/pr\n正文"):
            with self.assertRaises(ValueError):
                commands.parse(body)

    def test_discussion_is_inert(self):
        for body in ("ok", "@agent /pr", "> /pr", "`/pr`", "    /pr", "\t/pr",
                     "~~~\n/pr\n~~~", "example\n/pr", "／pr", ""):
            self.assertIsNone(commands.parse(body))

    def test_invalid_input_never_echoed(self):
        for body in ("/merge", "/PR", "/pr now", "/pr deadbee", "/pr " + SHA + "a",
                     "/implement unknown", "/test\n/pr", "/test;secret", "/fix $(secret)"):
            with self.assertRaises(ValueError) as error:
                commands.parse(body)
            self.assertNotIn("secret", str(error.exception))


class Source(unittest.TestCase):
    def setUp(self):
        config = patch.object(commands.github, "CONFIG", Path("no-test-config/app.json"))
        config.start()
        self.addCleanup(config.stop)
        self.url = commands.API + "/issues/42"
        self.owner = dict(type="User", id=7)
        self.repo = dict(full_name=commands.REPO, owner=self.owner)
        self.issue = dict(url=self.url, state="open", locked=False, comments=1)
        self.item = dict(user=self.owner, body="/pr", created_at="t", updated_at="t",
                         id=10, issue_url=self.url)

    def read(self, items):
        self.issue["comments"] = len(items)
        with patch.object(commands, "fetch", side_effect=[self.repo, self.issue, items]):
            return list(commands.requests_for(42))

    def test_only_owner_original_comments(self):
        others = [dict(user=None), dict(user=dict(type="Bot", id=7)),
                  dict(user=dict(type="User", id=8), author_association="OWNER"),
                  dict(performed_via_github_app={"id": 1}), dict(updated_at="later"),
                  dict(body="let us discuss /pr"), dict(body=None)]
        items = [dict(self.item, id=i, **change) for i, change in enumerate(others, 1)]
        self.assertEqual(self.read(items + [self.item]), [(10, "/pr")])

    def test_wrong_target(self):
        for change in (dict(state="closed"), dict(locked=True), dict(url="other"),
                       dict(pull_request={})):
            with patch.dict(self.issue, change), self.assertRaises(ValueError):
                self.read([self.item])
        with self.assertRaises(ValueError):
            self.read([dict(self.item, issue_url="other")])
        self.repo["full_name"] = "example/other"
        with self.assertRaises(ValueError):
            self.read([self.item])

    def test_pagination_and_partial_history(self):
        self.issue["comments"] = 101
        page = [dict(self.item, id=i) for i in range(1, 101)]
        for end in ([], [page[-1]], [dict(self.item, id=101, body="/stop")]):
            with patch.object(commands, "fetch", side_effect=[self.repo, self.issue, page, end]) as get:
                if end and end[0]["id"] == 101:
                    self.assertEqual(list(commands.requests_for(42))[-1], (101, "/stop"))
                else:
                    with self.assertRaises(ValueError):
                        list(commands.requests_for(42))
                get.assert_called_with(self.url + "/comments?per_page=100&page=2")


class AppAccess(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.config = Path(tmp.name) / "app.json"
        self.config.touch(mode=0o600)
        config = patch.object(commands.github, "CONFIG", self.config)
        config.start()
        self.addCleanup(config.stop)
        self.install = dict(app_slug=commands.github.SLUG, id=13, account={"login": "lemyx"})
        self.grant = dict(token="temporary", repositories=[{"full_name": commands.REPO}],
                          permissions={"issues": "read", "metadata": "read"})

    def test_scoped_read_and_revoke(self):
        repo = dict(full_name=commands.REPO, owner=dict(type="User", id=7))
        issue = dict(url=commands.API + "/issues/42", state="open", locked=False, comments=0)
        responses = [self.install, self.grant, repo, issue, None]
        with patch.object(commands.github, "sign", return_value="signed"), patch.object(
                commands.github, "api", side_effect=responses) as api:
            self.assertEqual(commands.requests_for(42), [])
            self.assertEqual(api.call_args_list[1], call("/app/installations/13/access_tokens",
                             "signed", {"repositories": ["harqin"], "permissions": {"issues": "read"}}))
            api.assert_called_with("/installation/token", "temporary", method="DELETE")

    def test_broad_grant_revoked_without_anonymous_fallback(self):
        for change in (dict(permissions={"issues": "write"}), dict(repositories=[])):
            responses = [self.install, dict(self.grant, **change), None]
            with patch.object(commands.github, "sign", return_value="signed"), patch.object(
                    commands.github, "api", side_effect=responses) as api, patch.object(
                    commands, "fetch") as anonymous:
                with self.assertRaisesRegex(ValueError, "scope"):
                    commands.requests_for(42)
                api.assert_called_with("/installation/token", "temporary", method="DELETE")
                anonymous.assert_not_called()

    def test_private_key_permissions_and_missing_dependency(self):
        self.config.chmod(0o644)
        with patch.dict(sys.modules, jwt=object()), self.assertRaisesRegex(ValueError, "owner"):
            commands.github.sign()
        with patch.dict(sys.modules, jwt=None), self.assertRaisesRegex(ValueError, "PyJWT"):
            commands.github.sign()


class Dispatch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "state" / "commands.sqlite3"

    def run_command(self, requests=(), claim=None, finish=None, issue=42):
        return commands.dispatch(issue, requests, self.path, claim, finish)

    def test_preview_then_claim_latest_once(self):
        items = [(1, "/pr"), (2, "/implement kiro")]
        self.assertEqual(self.run_command(items)["state"], "preview")
        self.assertFalse(self.path.exists())
        with self.assertRaises(ValueError):
            self.run_command(items, 1)
        job = self.run_command(items, 2)
        self.assertEqual((job["job"], job["result"]), ("/implement kiro", "running"))
        self.assertEqual(self.run_command(items)["state"], "waiting")
        with self.assertRaises(ValueError):
            self.run_command(items, 2)
        with self.assertRaises(ValueError):
            self.run_command([(3, "/fix")], 3)
        with self.assertRaises(ValueError):
            self.run_command(finish=(1, "done"))
        self.run_command(finish=(2, "done"))
        self.assertEqual(self.run_command(items[:1])["state"], "idle")
        self.assertEqual(self.run_command(issue=43)["last_id"], 0)

    def test_ask_keeps_the_previous_job_and_never_stores_question_text(self):
        self.run_command([(1, "/plan")], 1)
        self.run_command(finish=(1, "failed"))
        task = self.run_command([(2, "/ask example-question")], 2)
        self.assertEqual((task["action"], task["job"], task["result"]), ("/ask", "/plan", "failed"))
        self.assertNotIn("example-question", str(task))
        self.assertNotIn(b"example-question", self.path.read_bytes())
        self.assertEqual(self.run_command([(3, "/retry")], 3)["action"], "/plan")

    def test_racing_claims(self):
        def claim(_):
            try:
                return self.run_command([(1, "/plan")], 1)["state"]
            except ValueError:
                return "rejected"
        with ThreadPoolExecutor(2) as pool:
            self.assertCountEqual(pool.map(claim, range(2)), ["claimed", "rejected"])

    def test_stop_precedes_work_and_resume_never_publishes(self):
        self.run_command([(1, "/implement")], 1)
        items = [(2, "/stop"), (3, "/pr")]
        self.assertEqual(self.run_command(items)["command"], "/stop")
        with self.assertRaises(ValueError):
            self.run_command(items, 3)
        stopped = self.run_command(items, 2)
        self.assertTrue(stopped["paused"])
        self.assertEqual(stopped["result"], "stopped")
        with self.assertRaises(ValueError):
            self.run_command(items, 3)
        resumed = self.run_command(items + [(4, "/resume")], 4)
        self.assertFalse(resumed["paused"])
        self.assertEqual(self.run_command(items)["state"], "idle")

    def test_queries_preserve_failed_job_and_retry_scope(self):
        self.run_command([(1, "/test " + SHA)], 1)
        self.run_command(finish=(1, "failed"))
        for cid, query in enumerate(("/status", "/ci", "/help"), 2):
            report = self.run_command([(cid, query)], cid)
            self.assertEqual(report["job_id"], 1)
        self.assertIn("/implement [codex|claude|kiro|agy]", report["help"])
        retry = self.run_command([(5, "/retry")], 5)
        self.assertEqual(retry["action"], "/test " + SHA)
        self.run_command(finish=(5, "done"))
        with self.assertRaises(ValueError):
            self.run_command([(6, "/retry")], 6)

    def test_publish_requires_a_fresh_request(self):
        self.run_command([(1, "/pr")], 1)
        self.run_command(finish=(1, "failed"))
        with self.assertRaises(ValueError):
            self.run_command([(2, "/retry")], 2)
        with self.assertRaises(ValueError):
            self.run_command([(3, "/pr"), (4, "/unknown")], 3)
        self.assertEqual(self.run_command([(5, "/pr " + SHA)], 5)["job_id"], 5)

    def test_cli_rechecks_before_claim_and_finishes_offline(self):
        def invoke(*args):
            with patch.object(sys, "argv", [str(SCRIPT), "42", *args]), patch(
                    "sys.stdout", new_callable=io.StringIO) as output:
                commands.main()
                return json.loads(output.getvalue())

        snapshots = [[(1, "/pr")], [(1, "/pr"), (2, "/stop")], [(3, "/plan")]]
        with patch.object(commands, "state_path", return_value=self.path), patch.object(
                commands, "requests_for", side_effect=snapshots) as read:
            self.assertEqual(invoke()["comment_id"], 1)
            with self.assertRaisesRegex(SystemExit, "Stale"):
                invoke("--claim", "1")
            self.assertEqual(self.run_command()["last_id"], 0)
            self.assertEqual(invoke("--claim", "3")["action"], "/plan")
            self.assertEqual(invoke("--finish", "3", "done")["result"], "done")
            self.assertEqual(read.call_count, 3)

    def test_review_commands_and_draft_option(self):
        for body in ("/pr --draft", "/pr --draft " + SHA, "/ready", "/ready " + SHA, "/pr"):
            preview = self.run_command([(1, body)])
            self.assertEqual(preview["push"], body.startswith("/pr"))
            self.assertEqual(preview["review"], "draft" if "--draft" in body else "after-ci")
        for body in ("/pr --draft  " + SHA, "/ready --draft", "/pr " + SHA + " --draft",
                     "/pr --draft --draft", "/ready abc", "/pr --force"):
            with self.assertRaises(ValueError):
                self.run_command([(1, body)])
        self.run_command([(1, "/ready")], 1)
        self.run_command(finish=(1, "failed"))
        with self.assertRaises(ValueError):
            self.run_command([(2, "/retry")], 2)

    def test_only_live_authorization_can_promote(self):
        body = "/pr " + SHA
        self.run_command([(1, body)], 1)
        with patch.object(commands, "state_path", return_value=self.path), patch.object(
                commands, "snapshot") as snapshot:
            snapshot.return_value = [(1, body), (2, "/status")]
            commands.check_authorization(42, 1, SHA, "token")
            with self.assertRaises(ValueError):
                commands.check_authorization(42, 1, "b" * 40, "token")
            for items in ([], [(1, "/ready")], [(1, body), (2, "/stop")]):
                snapshot.return_value = items
                with self.assertRaises(ValueError):
                    commands.check_authorization(42, 1, SHA, "token")
            self.run_command(finish=(1, "done"))
            snapshot.return_value = [(1, body)]
            with self.assertRaises(ValueError):
                commands.check_authorization(42, 1, SHA, "token")
            snapshot.return_value = [(2, "/pr --draft")]
            self.run_command(snapshot.return_value, 2)
            with self.assertRaises(ValueError):
                commands.check_authorization(42, 2, SHA, "token")


class ReadyForReview(unittest.TestCase):
    def setUp(self):
        self.github = commands.github
        self.checks = []
        for event in ("push", "pull_request"):
            for variant in ("pinned", "upstream"):
                run = dict(event=event, workflow={"name": "Harqin compatibility"})
                suite = dict(app={"slug": "github-actions"}, workflowRun=run)
                self.checks.append({"__typename": "CheckRun", "checkSuite": suite,
                                    "name": "Emacs / Herdrel " + variant,
                                    "status": "COMPLETED", "conclusion": "SUCCESS"})
        contexts = dict(pageInfo={"hasNextPage": False}, nodes=self.checks)
        self.rollup = dict(state="SUCCESS", contexts=contexts)
        self.pr = dict(id="node", state="OPEN", isDraft=True, headRefOid=SHA, baseRefName="main",
                       headRefName="fix/42-example", autoMergeRequest=None,
                       headRepository={"nameWithOwner": commands.REPO},
                       author={"__typename": "Bot", "login": self.github.SLUG},
                       commits={"nodes": [{"commit": {"oid": SHA, "statusCheckRollup": self.rollup}}]})

    def test_incomplete_or_failed_checks(self):
        check = self.github.ci_state
        self.assertEqual(check(self.rollup), "success")
        self.assertEqual(check(None), "pending")
        with patch.dict(self.rollup, state="PENDING"):
            self.assertEqual(check(self.rollup), "pending")
        with patch.dict(self.checks[0], status="IN_PROGRESS"):
            self.assertEqual(check(self.rollup), "pending")
        for result in ("FAILURE", "CANCELLED", "SKIPPED", "TIMED_OUT"):
            with patch.dict(self.checks[0], conclusion=result):
                self.assertEqual(check(self.rollup), "failed")
        self.checks.pop()
        self.assertEqual(check(self.rollup), "pending")
        self.rollup["contexts"]["pageInfo"]["hasNextPage"] = True
        with self.assertRaises(ValueError):
            check(self.rollup)

    def test_wrong_target_or_changed_head(self):
        data = {"repository": {"pullRequest": self.pr}}
        with patch.object(self.github, "graphql", return_value=data):
            for change in (dict(headRefOid="b" * 40), dict(headRefName="fix/420-other"),
                           dict(author={"__typename": "User", "login": self.github.SLUG}),
                           dict(headRepository={"nameWithOwner": "sample/other"}),
                           dict(state="CLOSED"), dict(baseRefName="other"),
                           dict(autoMergeRequest={"enabledAt": "t"})):
                with patch.dict(self.pr, change), self.assertRaises(ValueError):
                    self.github.inspect_pr("token", 42, 77, SHA)

    def test_wait_recheck_then_mark_ready_once(self):
        pending = {"repository": {"pullRequest": dict(self.pr, commits={
            "nodes": [{"commit": {"oid": SHA, "statusCheckRollup": None}}]})}}
        passed = {"repository": {"pullRequest": self.pr}}
        updated = {"pullRequest": dict(id="node", isDraft=False, headRefOid=SHA)}
        ready = {"markPullRequestReadyForReview": updated}
        with patch.object(self.github, "access") as access, patch.object(
                self.github, "graphql", side_effect=[pending, passed, passed, ready]) as query, patch.object(
                self.github.time, "sleep") as sleep:
            guards = []
            result = self.github.promote(42, 77, SHA, guards.append)
            self.assertFalse(result["draft"])
            self.assertEqual(len(guards), 3)
            self.assertEqual(access.call_args_list, [call("read"), call("write")])
            sleep.assert_called_once_with(15)
            self.assertEqual(query.call_args.args[1], self.github.READY)

    def test_failure_timeout_or_new_head_never_marks_ready(self):
        success = dict(ci="success", draft=True, id="node", sha=SHA)
        for results in ([dict(success, ci="failed")], [success, dict(success, ci="pending")],
                        [success, dict(success, sha="different")], [dict(success, ci="pending")]):
            times = [0, 901] if results[0]["ci"] == "pending" else [0, 1]
            with patch.object(self.github, "access"), patch.object(
                    self.github, "inspect_pr", side_effect=results), patch.object(
                    self.github.time, "monotonic", side_effect=times), patch.object(
                    self.github, "graphql") as query:
                with self.assertRaises(ValueError):
                    self.github.promote(42, 77, SHA, lambda token: None)
                query.assert_not_called()
