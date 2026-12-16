# SPDX-License-Identifier: GPL-3.0-or-later
"""Simulated GitHub, agent and service restarts. Never read real credentials."""
from contextlib import contextmanager, nullcontext
import io
import json
import os
import subprocess
from pathlib import Path
import sqlite3
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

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


@contextmanager
def retry_sleep():
    """Mock only the worker clock.  Git subprocess polling also uses time.sleep."""
    clock = SimpleNamespace(monotonic=worker.time.monotonic, sleep=Mock())
    with patch.object(worker, "time", clock):
        yield clock.sleep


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

    def fake_codex(self):
        auth = self.root / ".codex" / "auth.json"
        auth.parent.mkdir(exist_ok=True)
        auth.write_text("fake credential")
        for item in [patch.object(Path, "home", return_value=self.root),
                     patch.object(worker.shutil, "which", return_value="/opt/example/codex")]:
            item.start()
            self.addCleanup(item.stop)
        return patch.object(worker.subprocess, "run", return_value=subprocess.CompletedProcess([], 0))

    def test_test_sandbox_hides_installed_harqin_but_keeps_dependencies(self):
        for name in ("harqin", "harqin-0.2.0", "harqin-extra", "herdrel"):
            (self.root / ".emacs.d/elpa" / name).mkdir(parents=True)
        with patch.object(Path, "home", return_value=self.root):
            args = worker.sandbox(self.root)
        hidden = [arg for flag, arg in zip(args, args[1:]) if flag == "--tmpfs"]
        self.assertEqual(set(hidden), {"/tmp", "/home/agent/.emacs.d/elpa/harqin",
                                       "/home/agent/.emacs.d/elpa/harqin-0.2.0"})

    def test_preflight_failure_blocks_model_and_never_retries_unsandboxed(self):
        self.add(request(42, "/review"))
        with self.fake_codex() as probe, patch.object(worker, "run") as execute:
            probe.return_value.returncode = 1
            self.poll()
            execute.assert_not_called()
            probe.assert_called_once()
        self.assertIn("沙箱自检", self.sent[-1])

    def test_offline_probe_checks_both_modes_without_login_or_model(self):
        with patch.object(worker.shutil, "which", return_value="/opt/example/codex"), patch.object(
                worker.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as probe:
            worker.check_sandbox()
        self.assertEqual([call.args[0][-2] for call in probe.call_args_list], ["read", "write"])
        for call in probe.call_args_list:
            self.assertEqual(call.args[0][1], "sandbox")
            self.assertNotIn("auth.json", str(call))
            self.assertFalse(call.kwargs["cwd"].exists())

    def test_development_is_confined_and_tests_use_a_separate_sandbox(self):
        self.add(request(42, "/implement"))
        work = self.root / "task"
        work.mkdir()
        (work / ".git").write_text("gitdir: placeholder")
        homes = []

        def execute(argv, guard, prompt, *, cwd, env, deadline):
            self.assertEqual(cwd, work)
            self.assertEqual(argv[:2], ["/opt/example/codex", "exec"])
            self.assertNotIn("bwrap", argv)
            self.assertNotIn("GH_TOKEN", env)
            home = Path(env["CODEX_HOME"])
            homes.append(home)
            self.assertEqual((home / "auth.json").read_text(), "fake credential")
            self.assertNotIn("fake credential", str(argv))
            self.assertIn('"."="write"', " ".join(argv))
            self.assertIn('".git"="deny"', " ".join(argv))
            self.assertIn("permissions.harqin.network.enabled=false", argv)
            self.assertIn('approval_policy="never"', argv)
            Path(argv[argv.index("-o") + 1]).write_text('{"summary":"done","done":true}')
            return 0

        with self.fake_codex() as probe, patch.object(worker, "edit_snapshot"), \
                patch.dict(os.environ, GH_TOKEN="dummy"), patch.object(
                worker, "run", execute):
            result = worker.model(work, self.item, [], {"action": "/implement", "instruction": "test"},
                                  lambda: None, writable=True)
            self.assertEqual(result, "done")
            self.assertEqual(probe.call_args.args[0][1], "sandbox")
            self.assertFalse(homes[0].exists())
        args = worker.sandbox(work)
        self.assertEqual(args[0], "bwrap")
        self.assertIn("--unshare-net", args)
        self.assertEqual(args[args.index(str(work)) - 1], "--ro-bind")
        self.assertNotIn("auth.json", str(args))

    def test_ask_multiline_is_read_only_and_never_dispatches_embedded_commands(self):
        self.add(request(1, "旧问题"))
        self.add(request(2, "/ask\r\n命令如何工作？\r\n/pr"))
        def fake(argv, guard, prompt, *, cwd, env, deadline):
            self.assertIn('"."="read"', " ".join(argv))
            self.assertIn("命令如何工作？", prompt)
            self.assertIn('"question"', prompt)
            folder = Path(argv[argv.index("-o") + 1]).parent
            (folder / "message.json").write_text('{"summary":"答复","done":true}')
            return 0
        with self.fake_codex(), patch.object(
                worker, "run", fake), patch.object(worker, "workspace") as workspace:
            self.poll()
            workspace.assert_not_called()
        self.assertIn("issuecomment-2)", self.sent[-1])
        self.assertNotIn("命令如何工作", self.sent[0])

    def test_review_and_plan_deliver_full_notes_only_as_read_only_data(self):
        notes = "确认范围\r\n- " + "说明" * 1200 + "\r\n/pr\r\n/implement\r\n末尾"
        prompts = []

        def fake(argv, guard, prompt, *, cwd, env, deadline):
            self.assertIn('"."="read"', " ".join(argv))
            self.assertNotIn("确认范围", str(argv))
            prompts.append(json.loads(prompt.split("\n", 1)[1]))
            folder = Path(argv[argv.index("-o") + 1]).parent
            (folder / "message.json").write_text('{"summary":"答复","done":true}')
            return 0

        with self.fake_codex(), patch.object(
                worker, "run", fake), patch.object(worker, "workspace") as workspace:
            for cid, verb, sep in [(1, "/review", "\r\n"), (5, "/plan", " ")]:
                self.add(request(cid, verb + sep + notes))
                self.poll()
                self.poll()
                self.assertEqual(prompts[-1]["requirements"], notes)
                self.assertFalse(any(c["body"].startswith(verb) for c in prompts[-1]["discussion"]))
                state = commands.dispatch(42, [], commands.state_path())
                self.assertEqual((state["job"], state["result"]), (verb, "done"))
            workspace.assert_not_called()
        self.assertEqual(len(prompts), 2)
        self.assertNotIn("确认范围", str(self.sent))
        self.assertNotIn("确认范围".encode(), commands.state_path().read_bytes())

    def test_changed_notes_interrupt_pending_review(self):
        self.add(request(1, "/review\n原始要求"))

        def edited(*args):
            self.comments[0]["body"] = "/review\n新要求"
            return "过期评审"

        with patch.object(worker, "model", side_effect=edited):
            self.poll()
        self.assertIn("停止", self.sent[-1])
        self.assertNotIn("过期评审", self.sent[-1])

    def test_oversized_notes_get_one_hint_without_claim(self):
        self.add(request(1, "/plan\n" + "内容" * 4001))
        with patch.object(worker, "execute") as execute:
            self.poll()
            self.poll()
            execute.assert_not_called()
        self.assertEqual(len(self.sent), 1)
        self.assertIn("8000", self.sent[0])
        self.assertNotIn("内容", self.sent[0])
        self.assertFalse(commands.state_path().exists())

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

    def test_doctor_is_private_and_preserves_failed_task(self):
        self.add(request(7, "/plan"))
        with patch.object(worker, "execute", side_effect=worker.Blocked("失败")):
            self.poll()
        self.add(request(10, "/doctor"))
        with self.fake_codex(), patch.object(listener.doctor, "command", return_value="private-output"), \
                patch.object(worker, "invoke", return_value=dict(done=True, summary="OK")) as invoke:
            self.poll()
            self.poll()
        invoke.assert_called_once()
        work, prompt, _, writable, _ = invoke.call_args.args
        self.assertFalse(writable)
        self.assertFalse(work.exists())
        self.assertNotIn(self.item["title"], prompt)
        self.assertNotIn("private-output", self.sent[-1])
        self.assertIn("模型请求 · 通过", self.sent[-1])
        self.assertIn("失败 1", self.sent[-1])
        self.assertIn("尚未创建", self.sent[-1])
        self.assertEqual(len(self.sent), 3)
        state = commands.dispatch(42, [(15, "/retry")], commands.state_path())
        self.assertEqual(state["action"], "/plan")

    def test_doctor_skips_model_on_bad_sandbox_or_login(self):
        with patch.object(worker, "invoke") as invoke, patch.object(
                listener.doctor, "command", return_value=None), patch.object(
                worker, "check_sandbox", side_effect=worker.Blocked("private")):
            self.add(request(7, "/doctor"))
            self.poll()
            invoke.assert_not_called()
        self.assertIn("沙箱 · 未通过", self.sent[-1])
        self.assertIn("登录 · 未确认", self.sent[-1])
        self.assertNotIn("private", self.sent[-1])

    def test_doctor_never_echoes_probe_response_or_retries(self):
        with patch.object(worker, "invoke", side_effect=[
                worker.CodexError(worker.codex.Failure("network"), 1),
                dict(done=True, summary="private")]) as invoke:
            self.assertIn("超时", listener.doctor.probe(lambda: None))
            self.assertEqual(listener.doctor.probe(lambda: None), "回复格式异常")
            self.assertEqual(invoke.call_count, 2)
        with self.assertRaises(ValueError):
            commands.parse("/doctor --run")

    def test_statistics_exclude_old_results_and_no_legacy_state_reset(self):
        self.db.execute("DROP TABLE task_results")
        self.db.execute("INSERT INTO tested VALUES (42, ?)", (SHA,))
        self.assertIn("尚无", listener.doctor.statistics(self.db))
        listener.setup(self.db, False)
        self.assertEqual(self.db.execute("SELECT sha FROM tested").fetchone()[0], SHA)
        self.db.execute("INSERT INTO task_results VALUES (0, 'failed')")
        listener.doctor.record(self.db, "done")
        self.assertEqual(listener.doctor.statistics(self.db), "成功 1，失败 0，停止 0")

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

    def test_edited_notes_prompt_once_without_executing_or_echoing(self):
        later = "2026-01-04T00:00:00Z"
        self.item["updated_at"] = later
        self.add(dict(request(1, "/review\nprivate"), updated_at=later))
        self.add(dict(request(2, "/plan example"), updated_at=later,
                      user=dict(type="User", id=8)))
        self.add(dict(request(3, "/plan example"), updated_at=later,
                      performed_via_github_app={"id": 123}))
        with patch.object(worker, "execute") as execute:
            self.poll()
            self.db.execute("DELETE FROM seen")
            self.poll()
            execute.assert_not_called()
        self.assertEqual(len(self.sent), 1)
        self.assertIn("编辑", self.sent[0])
        self.assertNotIn("private", self.sent[0])
        self.assertFalse(commands.state_path().exists())

    def test_upgrade_does_not_reply_to_old_edits_or_replay_rejected_commands(self):
        self.add(dict(request(1, "/plan\nold", "2026-01-02T12:00:00Z"), updated_at=NOW))
        self.add(request(2, "/review\nold"))
        self.db.execute("INSERT INTO seen VALUES (42, ?)", (NOW + "/2",))
        self.db.execute("INSERT INTO events VALUES (42, 'invalid-2', NULL)")
        self.add(request(3, "普通留言"))
        with patch.object(worker, "execute") as execute:
            self.poll()
            execute.assert_not_called()
        self.assertFalse(self.sent)
        self.add(request(4, "/review\n重新提交"))
        with patch.object(worker, "execute", return_value="已评审") as execute:
            self.poll()
            execute.assert_called_once()
        self.assertIn("已评审", self.sent[-1])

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
        def fake(argv, guard, prompt, *, cwd, env, deadline):
            self.assertNotIn("example-argument", str(argv))
            self.assertIn("example-argument", prompt)
            self.assertIn('"."="read"', " ".join(argv))
            folder = Path(argv[argv.index("-o") + 1]).parent
            (folder / "message.json").write_text('{"summary":"done","done":true}')
            return 0
        self.item["body"] = "example-argument"
        with self.fake_codex(), patch.object(worker, "run", fake):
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

    def local_repo(self):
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
        (repo / "tracked").write_text("base")
        git(repo, "add", "tracked")
        git(repo, "commit", "-m", "Initial")
        git(repo, "push", "origin", "main")
        root = patch.object(worker, "ROOT", repo)
        root.start()
        self.addCleanup(root.stop)
        return repo, remote, git

    def test_reconnect_preserves_notes_and_posts_once(self):
        self.add(request(1, "/review\n原始说明"))
        err = worker.CodexError(worker.codex.Failure("network"), 1)
        with patch.object(worker, "invoke", side_effect=[err, dict(done=True, summary="成功")]) as invoke, \
                retry_sleep() as sleep:
            self.poll()
            self.poll()
        sleep.assert_called_once_with(15)
        self.assertEqual(len(self.sent), 2)
        self.assertIn("成功", self.sent[-1])
        self.assertEqual(invoke.call_count, 2)
        self.assertEqual(invoke.call_args_list[0].args, invoke.call_args_list[1].args)
        self.assertIn("原始说明", invoke.call_args.args[1])

    def test_retry_limits_and_cancellation(self):
        err = worker.CodexError(worker.codex.Failure("server"), 1)
        with patch.object(worker, "invoke", side_effect=err) as invoke, \
                retry_sleep() as sleep:
            with self.assertRaisesRegex(worker.Blocked, "重试 3 次"):
                worker.request_model(self.root, 42, "/ask", "", lambda: None, False)
            self.assertEqual(invoke.call_count, 4)
            self.assertEqual(sum(c.args[0] for c in sleep.call_args_list), 180)
            invoke.reset_mock()
            self.add(request(1, "/plan"))
            sleep.side_effect = lambda _: self.add(request(10, "/stop"))
            self.poll()
            invoke.assert_called_once()
            self.assertIn("已停止", self.sent[-1])

    def test_retry_after_and_permanent_errors(self):
        for reason in ("auth", "forbidden", "quota", "sandbox", "unknown", "format", "timeout", "rate"):
            error = worker.CodexError(worker.codex.Failure(reason, 600 if reason == "rate" else 0), 1)
            with patch.object(worker, "invoke", side_effect=error) as invoke, \
                    patch.object(worker, "wait_for_retry") as wait, self.assertRaises(worker.Blocked):
                worker.request_model(self.root, 42, "/ask", "", lambda: None, False)
            invoke.assert_called_once()
            wait.assert_not_called()
        error = worker.CodexError(worker.codex.Failure("rate", 60), 1)
        with patch.object(worker, "invoke", side_effect=[error, {}]), \
                patch.object(worker, "wait_for_retry") as wait:
            worker.request_model(self.root, 42, "/ask", "", lambda: None, False)
            self.assertEqual(wait.call_args.args[0], 60)

    def test_write_retry_runs_tests_and_commit_stage_once(self):
        self.local_repo()
        self.add(request(7, "/implement"))
        failure = worker.CodexError(worker.codex.Failure("routing"), 1)
        with patch.object(worker, "invoke", side_effect=[failure, dict(done=True, summary="完成")]) as invoke, \
                patch.object(worker, "test_and_record", return_value="通过") as tests, \
                retry_sleep():
            self.poll()
            self.poll()
        self.assertEqual(invoke.call_count, 2)
        tests.assert_called_once()
        self.assertEqual(listener.doctor.statistics(self.db), "成功 1，失败 0，停止 0")

    def test_retry_never_replays_edits_or_publication(self):
        self.local_repo()
        self.add(request(7, "/implement"))
        def attempt(path, *args):
            (path / "tracked").write_text("preserve")
            raise worker.CodexError(worker.codex.Failure("network"), 1)
        with patch.object(worker, "invoke", side_effect=attempt) as invoke, \
                patch.object(worker, "test_and_record") as tests, patch.object(worker, "publish") as publish:
            self.poll()
            invoke.assert_called_once()
            tests.assert_not_called()
            publish.assert_not_called()
        self.assertIn("保留现场", self.sent[-1])
        self.assertEqual((worker.workspace(42) / "tracked").read_text(), "preserve")

    def test_edit_retry_checks_again_after_wait(self):
        repo, _, _ = self.local_repo()
        error = worker.CodexError(worker.codex.Failure("network"), 1)
        def change(_):
            (repo / "tracked").write_text("changed while waiting")
        with patch.object(worker, "invoke", side_effect=error) as invoke, \
                retry_sleep() as sleep, self.assertRaisesRegex(worker.Blocked, "保留现场"):
            sleep.side_effect = change
            # A subprocess wait must never perform the simulated edit.
            time.sleep(0)
            sleep.assert_not_called()
            worker.request_model(repo, 42, "/fix", "", lambda: None, True)
        sleep.assert_called_once_with(15)
        invoke.assert_called_once()

    def test_codex_nonzero_exit_redacts_both_streams(self):
        self.add(request(7, "/review"))
        program = """import sys
print('{"type":"turn.failed","error":{"message":"HTTP 403 private-value"}}')
print("private-stderr", file=sys.stderr)
sys.exit(1)
"""
        with patch.object(worker, "agent_command", return_value=([sys.executable, "-c", program], {})), \
                patch("sys.stderr", new_callable=io.StringIO) as log:
            self.poll()
        self.assertIn("403", self.sent[-1])
        self.assertIn("codex=forbidden exit=1", log.getvalue())
        self.assertNotIn("private-", log.getvalue() + str(self.sent))

    def test_failed_test_retry_resumes_only_the_saved_edit(self):
        self.local_repo()
        paths = []

        def edit(path, issue, comments, task, guard, writable, extra):
            paths.append(path)
            self.assertTrue(writable)
            if len(paths) == 1:
                (path / "tracked").write_text("initial implementation")
                (path / "new file").write_text("test")
            else:
                self.assertIn("make test", extra)
                self.assertEqual((path / "new file").read_text(), "test")
                (path / "tracked").write_text("corrected")
            return "修改完成"

        with patch.object(worker, "model", side_effect=edit), patch.object(
                worker, "run", side_effect=[1, 0]):
            self.add(request(7, "/implement"))
            self.poll()
            self.assertIn("/retry", self.sent[-1])
            self.assertFalse(worker.git(paths[0], "diff", "--cached", "--name-only"))
            listener.setup(self.db, False)
            self.add(request(20, "/retry"))
            self.poll()
        self.assertEqual(paths, [paths[0], paths[0]])
        self.assertEqual(worker.git(paths[0], "show", "HEAD:tracked"), "corrected")
        self.assertEqual(worker.git(paths[0], "status", "--porcelain"), "")
        self.assertFalse(self.db.execute("SELECT * FROM failed_edits").fetchall())

    def test_review_uses_existing_worktree_but_never_creates_one(self):
        repo, _, _ = self.local_repo()
        with patch.object(worker, "model", return_value="ok") as model:
            self.add(request(1, "/review"))
            self.poll()
            self.assertEqual(model.call_args.args[0], repo)
            path = worker.workspace(42, create=True)
            (path / "tracked").write_text("unfinished")
            self.add(request(9, "/plan"))
            self.poll()
            self.assertEqual(model.call_args.args[0], path)
            self.assertEqual((path / "tracked").read_text(), "unfinished")

    def test_recovery_rejects_manual_changes_and_staging(self):
        self.local_repo()
        path = worker.workspace(42, create=True)
        new = path / "new"
        def edit(*args):
            new.write_text("from worker")
            return "ok"
        with patch.object(worker, "model", side_effect=edit) as model, patch.object(
                worker, "run", return_value=1):
            self.add(request(1, "/implement"))
            self.poll()
            new.write_text("manual edit")
            self.add(request(10, "/retry"))
            self.poll()
            self.assertIn("人工", self.sent[-1])
            self.assertEqual(new.read_text(), "manual edit")
            new.write_text("from worker")
            worker.git(path, "add", "new")
            self.add(request(20, "/implement"))
            self.poll()
            self.assertEqual(worker.git(path, "diff", "--cached", "--name-only"), "new")
            model.assert_called_once()

    def test_changes_during_tests_are_not_adopted(self):
        self.local_repo()
        path = worker.workspace(42, create=True)
        def race(*args):
            (path / "tracked").write_text("manual")
            return 1
        with patch.object(worker, "model", return_value="ok") as model, patch.object(
                worker, "run", side_effect=race):
            self.add(request(1, "/implement"))
            self.poll()
            self.add(request(10, "/retry"))
            self.poll()
            model.assert_called_once()
        self.assertFalse(self.db.execute("SELECT * FROM failed_edits").fetchall())

    def test_new_head_invalidates_even_an_identical_patch(self):
        self.local_repo()
        path = worker.workspace(42, create=True)
        def edit(*args):
            (path / "tracked").write_text("patch")
            return "ok"
        with patch.object(worker, "model", side_effect=edit) as model, patch.object(
                worker, "run", return_value=1):
            self.add(request(1, "/implement"))
            self.poll()
            worker.git(path, "commit", "--allow-empty", "-m", "Manual commit")
            self.add(request(10, "/implement"))
            self.poll()
            model.assert_called_once()
        self.assertIn("人工", self.sent[-1])

    def test_local_git_worktree_commit_and_draft_push(self):
        repo, remote, git = self.local_repo()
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
