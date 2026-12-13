# SPDX-License-Identifier: GPL-3.0-or-later
"""Simulated GitHub, agent and service restarts. Never read real credentials."""
from contextlib import nullcontext
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import harqin_listener as listener

worker = listener.worker
commands = listener.commands
START = "2026-01-02T00:00:00Z"
NOW = "2026-01-03T00:00:00Z"
OLD = "2026-01-01T00:00:00Z"
OWNER = dict(type="User", id=7)
SHA = "a" * 40


def request(cid, body, date=NOW):
    return dict(id=cid, body=body, created_at=date, updated_at=date, user=OWNER,
                issue_url=commands.API + "/issues/42")


class Listener(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.db = sqlite3.connect(self.root / "listener.sqlite3", isolation_level=None)
        self.addCleanup(self.db.close)
        listener.setup(self.db, True)
        self.item = dict(number=42, state="open", locked=False, user=OWNER,
                         created_at=OLD, updated_at=NOW, comments=0,
                         url=commands.API + "/issues/42", title="示例项目", body="修复虚构会话")
        self.comments = []
        self.sent = []
        for target, attr, value in [
                (commands, "state_path", lambda: self.root / "commands.sqlite3"),
                (listener.github, "access", lambda *a, **kw: nullcontext("test")),
                (listener.github, "api", self.api)]:
            item = patch.object(target, attr, value)
            item.start()
            self.addCleanup(item.stop)

    def api(self, path, token, data=None):
        self.assertEqual(token, "test")
        name = path[len(listener.github.ROOT):]
        if name == "":
            return dict(owner=OWNER, full_name=listener.github.REPO)
        if name.startswith("/issues?"):
            return [self.item]
        if name == "/issues/42":
            return self.item
        if name.startswith("/issues/42/comments?"):
            return self.comments
        if name == "/issues/42/comments" and data:
            self.sent.append(data["body"])
            self.add(dict(request(self.comments[-1]["id"] + 1 if self.comments else 1, data["body"]),
                          user=dict(type="Bot", login=worker.BOT)))
            return self.comments[-1]
        self.fail("Unexpected GitHub request")

    def add(self, item):
        self.comments.append(item)
        self.item["comments"] = len(self.comments)

    def poll(self):
        listener.cycle(self.db, START)

    def test_idle_and_pre_activation_history_never_invoke_agent(self):
        self.add(request(3, "/pr", OLD))
        self.add(request(4, "普通讨论"))
        self.add(dict(request(5, "/implement"), user=dict(type="User", id=8)))
        self.add(dict(request(6, "/pr"), updated_at="later"))
        with patch.object(worker, "execute") as execute:
            self.poll()
            self.poll()
            execute.assert_not_called()
        self.assertFalse(self.sent)
        self.assertEqual(listener.setup(self.db, True), listener.setup(self.db, False))

    def test_filter_pulls_locked_bots_and_other_users_and_paginate(self):
        invalid = [dict(pull_request={}), dict(locked=True), dict(state="closed"),
                   dict(user=None), dict(user=dict(type="User", id=9)),
                   dict(user=dict(type="Bot", id=7)), dict(performed_via_github_app={"id": 9})]
        pages = [[dict(self.item, **invalid[i % len(invalid)]) for i in range(100)], [self.item]]
        def get(path):
            if not path:
                return dict(owner=OWNER, full_name=listener.github.REPO)
            return pages.pop(0)
        self.assertEqual(listener.open_issues(get), [self.item])

    def test_new_issue_reviews_once_even_after_restart_or_bot_reply(self):
        self.item["created_at"] = NOW
        with patch.object(worker, "model", return_value="建议验收") as model:
            self.poll()
            self.db.execute("DELETE FROM seen")
            self.poll()
            self.assertEqual(model.call_count, 1)
            self.assertEqual(model.call_args.args[3]["action"], "/review")
            self.assertIn("建议验收", self.sent[-1])

    def test_ask_uses_only_previous_original_owner_discussion(self):
        self.add(request(1, "如何恢复会话？", OLD))
        self.add(request(2, "/help"))
        self.add(dict(request(3, "他人留言"), user=dict(type="User", id=8)))
        self.add(dict(request(4, "编辑过的留言"), updated_at="later"))
        self.add(dict(request(5, "机器人回复"), user=dict(type="Bot", login=worker.BOT)))
        self.add(request(6, "/ask"))
        self.add(request(7, "之后的留言"))
        with patch.object(worker, "model", return_value="答复") as model:
            self.poll()
            self.poll()
            model.assert_called_once()
            self.assertEqual(model.call_args.args[3]["question"], "如何恢复会话？")
        self.assertIn("issuecomment-1)", self.sent[-1])
        self.assertIn("答复", self.sent[-1])

    def test_ask_multiline_is_read_only_and_never_dispatches_embedded_commands(self):
        self.add(request(1, "旧问题"))
        self.add(request(2, "/ask\r\n命令如何工作？\r\n/pr"))
        def fake(argv, guard, prompt):
            self.assertIn("read-only", argv)
            self.assertIn("命令如何工作？", prompt)
            self.assertIn('"question"', prompt)
            folder = Path(argv[argv.index("/result") - 1])
            (folder / "message.json").write_text('{"summary":"答复","done":true}')
            return 0
        with patch.object(worker, "sandbox", return_value=[]), patch.object(
                worker, "run", fake), patch.object(worker, "workspace") as workspace:
            self.poll()
            workspace.assert_not_called()
        self.assertIn("issuecomment-2)", self.sent[-1])
        self.assertNotIn("命令如何工作", self.sent[0])

    def test_bare_ask_without_a_question_and_paused_ask_skip_the_model(self):
        with patch.object(worker, "model") as model:
            self.add(request(1, "/ask"))
            self.poll()
            self.assertIn("/ask ", self.sent[-1])
            self.add(request(10, "/stop"))
            self.poll()
            self.add(request(20, "/ask 能恢复吗？"))
            self.poll()
            model.assert_not_called()

    def test_ask_cancels_if_question_is_edited(self):
        self.add(request(1, "原问题"))
        self.add(request(2, "/ask"))
        def edited(*args):
            self.comments[0]["updated_at"] = "later"
            return "过期答复"
        with patch.object(worker, "model", side_effect=edited):
            self.poll()
        self.assertIn("停止", self.sent[-1])
        self.assertNotIn("过期答复", self.sent[-1])

    def test_control_commands_without_model(self):
        with patch.object(worker, "execute") as execute:
            for cid, command in enumerate(("/help", "/stop", "/status", "/resume"), 600):
                self.add(request(cid * 2, command))
                self.poll()
                self.poll()
            execute.assert_not_called()
        self.assertEqual(len(self.sent), 4)
        self.assertIn("/implement", self.sent[0])
        self.assertIn("暂停 是", self.sent[2])

    def test_command_claimed_once_and_result_recorded(self):
        self.add(request(7, "/implement"))
        with patch.object(worker, "execute", return_value="已完成") as execute:
            self.poll()
            self.poll()
            self.assertEqual(execute.call_count, 1)
        self.assertEqual(commands.dispatch(42, [], commands.state_path())["result"], "done")
        self.assertEqual(len(self.sent), 2)

    def test_malformed_command_gets_one_safe_reply(self):
        self.add(request(7, "/pr ; private-text"))
        self.poll()
        self.poll()
        self.assertEqual(len(self.sent), 1)
        self.assertNotIn("private-text", self.sent[0])

    def test_stop_interrupts_work_and_preserves_pending_stop(self):
        def job(db, issue, comments, task, guard):
            self.add(request(610, "/stop"))
            guard()
            self.fail("guard ignored /stop")
        self.add(request(7, "/implement"))
        with patch.object(worker, "execute", side_effect=job):
            self.poll()
            self.poll()
        state = commands.dispatch(42, [], commands.state_path())
        self.assertTrue(state["paused"])
        self.assertEqual(state["result"], "stopped")

    def test_reply_recovery_does_not_repeat_agent_or_comment(self):
        self.add(request(7, "/plan"))
        with patch.object(worker, "execute", return_value="方案") as execute:
            self.poll()
            self.db.execute("UPDATE events SET body='方案' WHERE event='7'")
            self.poll()
            self.assertEqual(execute.call_count, 1)
        self.assertEqual(len(self.sent), 2)

    def test_worker_failure_does_not_publish_raw_errors(self):
        self.add(request(7, "/plan"))
        with patch.object(worker, "execute", side_effect=OSError("private-path")):
            self.poll()
        self.assertNotIn("private-path", self.sent[-1])
        self.assertEqual(commands.dispatch(42, [], commands.state_path())["result"], "failed")

    def test_codex_only_receives_input_on_stdin(self):
        def fake(argv, guard, prompt):
            self.assertNotIn("example-argument", str(argv))
            self.assertIn("example-argument", prompt)
            self.assertIn("read-only", argv)
            folder = Path(argv[argv.index("/result") - 1])
            (folder / "message.json").write_text('{"summary":"done","done":true}')
            return 0
        self.item["body"] = "example-argument"
        with patch.object(worker, "sandbox", return_value=[]), patch.object(worker, "run", fake):
            self.add(request(7, "/review"))
            self.poll()
        self.assertIn("done", self.sent[-1])

    def test_publish_requires_the_tested_clean_head(self):
        with patch.object(worker, "git", return_value="feat/42-example"), self.assertRaises(worker.Blocked):
            worker.publish(self.db, 42, {}, self.root, SHA, lambda: None)

    def test_draft_push_and_ready_have_different_effects(self):
        self.db.execute("INSERT INTO tested VALUES (42, ?)", (SHA,))
        for push, mode in ((True, "draft"), (False, "after-ci"), (True, "after-ci")):
            task = dict(job_id=8, push=push, review=mode)
            def response(path, verb, *args):
                return "git@github.com:lemyx/harqin.git" if verb == "remote" else ""
            with patch.object(worker, "git", side_effect=response) as git, patch.object(
                    worker, "pull", return_value=dict(number=17, draft=True)), patch.object(
                    worker.github, "inspect_pr", return_value={"draft": True}), patch.object(
                    commands, "review") as promote:
                worker.publish(self.db, 42, task, self.root, SHA, lambda: None)
                self.assertEqual(any(c.args[1] == "push" for c in git.call_args_list), push)
                self.assertEqual(promote.called, mode != "draft")

    def test_local_git_worktree_commit_and_draft_push(self):
        import subprocess
        repo = self.root / "project"
        remote = self.root / "remote.git"
        def git(path, *args):
            return subprocess.check_output(["git", "-C", str(path), *args],
                                           stderr=subprocess.DEVNULL, text=True).strip()
        git(self.root, "init", "--bare", "--initial-branch=main", str(remote))
        git(self.root, "init", "--initial-branch=main", str(repo))
        git(repo, "config", "user.name", "Example")
        git(repo, "config", "user.email", "agent@example.invalid")
        git(repo, "remote", "add", "origin", str(remote))
        git(repo, "commit", "--allow-empty", "-m", "Initial")
        git(repo, "push", "origin", "main")
        def model(path, *args):
            (path / "example.txt").write_text("Fictional session\\n")
            return "已实现"
        original = worker.git
        def local_git(path, *args):
            if args[0] == "remote":
                return "git@github.com:lemyx/harqin.git"
            return original(path, *args)
        with patch.object(worker, "ROOT", repo), patch.object(worker, "model", model), patch.object(
                worker, "git", local_git), patch.object(worker, "run", return_value=0):
            self.add(request(7, "/implement"))
            self.poll()
            sha, = self.db.execute("SELECT sha FROM tested WHERE issue=42").fetchone()
            self.assertFalse(git(remote, "branch", "--list", "feat/*"))
            self.assertEqual(git(repo, "branch", "--show-current"), "main")
            self.assertEqual(git(repo, "status", "--porcelain"), "")
            self.add(request(20, "/pr --draft"))
            with patch.object(worker, "pull", return_value=dict(number=17, draft=True)), patch.object(
                    worker.github, "inspect_pr", return_value={"draft": True}):
                self.poll()
            self.assertEqual(git(remote, "rev-parse", "feat/42-issue"), sha)

    def test_non_codex_selection_does_not_fall_back(self):
        self.add(request(7, "/implement claude"))
        with patch.object(worker, "model") as model:
            self.poll()
            model.assert_not_called()
        self.assertIn("Codex", self.sent[-1])
