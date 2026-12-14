# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the real indexer against a private throwaway home directory."""
from contextlib import closing
from datetime import datetime
import gzip
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/harqin_history.py"
SID = "12345678-1234-1234-1234-123456789abc"


class History(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = dict(HOME=str(self.root), PATH=os.environ["PATH"], PYTHONUTF8="1")
        self.codex = self.write(f".codex/sessions/2026/01/02/rollout-{SID}.jsonl", [
            {"type": "session_meta", "payload": {"cwd": str(self.root)}},
            {"type": "response_item", "payload": {"type": "message", "role": "user",
              "content": [{"type": "input_text", "text": "修复测试"}]}},
            {"type": "response_item", "payload": {"type": "function_call", "arguments": "private"}},
            {"type": "response_item", "payload": {"type": "message", "role": "assistant",
              "content": [{"type": "output_text", "text": "验证结束"}]}}])

    def test_pending_alias(self):
        uid = "codex:" + SID
        self.call("pending-alias", "first", "本地名称")
        self.call("pending-alias", "second", "Other")
        self.call("pending-alias", "second", "")
        self.assertIsNone(self.call("inherit-alias", "first", uid))
        self.assertEqual(self.call("dashboard")["pending_aliases"], [["first", "本地名称"]])
        self.assertEqual(self.call("list"), [])
        self.call("sync")
        self.assertTrue(self.call("inherit-alias", "first", uid))
        self.call("sync")
        self.assertEqual(self.call("list")[0]["alias"], "本地名称")
        self.call("pending-alias", "second", "Later")
        self.call("inherit-alias", "second", uid)
        self.assertEqual(self.call("list")[0]["alias"], "本地名称")
        self.assertEqual(self.call("dashboard")["pending_aliases"], [])

    def write(self, name, rows):
        f = self.root / name
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("".join(json.dumps(row) + "\n" for row in rows))
        return f

    def call(self, op, *args):
        return json.loads(subprocess.run([sys.executable, "-B", str(SCRIPT), op, "--stdin"],
                          env=self.env, capture_output=True, input=json.dumps(args),
                          text=True, check=True).stdout)

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux lock table")
    def test_codex_writer(self):
        import fcntl
        self.env["CODEX_HOME"] = str(self.root / "custom")
        path = self.write(f"custom/thread-writer-locks/{SID}.lock", [])
        self.assertIsNone(self.call("codex-writer", SID))
        with path.open("r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(self.call("codex-writer", SID), os.getpid())
            self.assertIsNone(self.call("codex-writer", "other"))
        self.assertIsNone(self.call("codex-writer", SID))
        self.assertTrue(path.exists())

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux lock table")
    def test_home_owner_snapshot(self):
        import fcntl
        path = self.write(f".codex/thread-writer-locks/{SID}.lock", [])
        with path.open("r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(self.call("sync-home")["owners"], [["codex:" + SID, os.getpid()]])
            self.assertEqual(self.call("owners"), [["codex:" + SID, os.getpid()]])
        self.assertEqual(self.call("owners"), [])
        self.assertEqual(self.call("sync-home")["owners"], [])
        self.assertNotIn("pid", self.call("list")[0])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux lock table")
    def test_presence_locks(self):
        import fcntl
        for folder, agent in (("antigravity-cli", "agy"), ("antigravity", "agy-desktop")):
            path = self.write(f".gemini/{folder}/presence/{SID}.lock", [])
            with path.open("r+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                self.assertEqual(self.call("owner", agent, SID), os.getpid())
                other = "agy" if agent == "agy-desktop" else "agy-desktop"
                self.assertIsNone(self.call("owner", other, SID))
            self.assertIsNone(self.call("owner", agent, SID))
        path = self.write(".kiro/sessions/work/sess_demo/session.lock", [])
        with path.open("r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(self.call("owner", "kiro", "sess_demo"), os.getpid())
            self.assertIsNone(self.call("owner", "kiro", "sess_dem"))
        self.assertIsNone(self.call("owner", "kiro", "sess_demo"))

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux process registry")
    def test_registered_owner(self):
        from unittest.mock import patch
        import importlib.util
        spec = importlib.util.spec_from_file_location("sessions", SCRIPT.with_name("harqin_sessions.py"))
        sessions = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(sessions)
        sessions.HOME = self.root
        sessions.PROC = self.root / "proc"
        proc = sessions.PROC / "888"
        proc.mkdir(parents=True)
        (proc / "stat").write_text("888 (cli) S " + "0 " * 18 + "123")
        (proc / "comm").write_text("claude\n")
        with patch.dict(os.environ, CLAUDE_CONFIG_DIR=str(self.root / "config")):
            record = {"sessionId": SID, "pid": 888, "procStart": "123"}
            path = self.write("config/sessions/888.json", [record])
            self.assertEqual(sessions.owner("claude", SID), 888)
            self.assertIsNone(sessions.owner("claude", "different"))
            path.write_text(json.dumps(dict(record, procStart="122")))
            self.assertIsNone(sessions.owner("claude", SID))
            path.write_text("{")
            self.assertIsNone(sessions.owner("claude", SID))
        (proc / "comm").write_text("kiro-cli\n")
        lock = self.write(".kiro/sessions/work/sess_demo/.lock", [{"pid": 888}])
        self.assertEqual(sessions.owner("kiro", "sess_demo"), 888)
        lock.write_text('{"pid": 999}')
        self.assertIsNone(sessions.owner("kiro", "sess_demo"))
        for cmd in ("kiro-cli chat --resume-id sess_demo", "kiro-cli --resume-id=sess_demo"):
            (proc / "cmdline").write_bytes(cmd.replace(" ", "\0").encode() + b"\0")
            self.assertEqual(sessions.owner("kiro", "sess_demo"), 888)
            self.assertIsNone(sessions.owner("kiro", "sess_dem"))

    @unittest.skipUnless(sys.platform.startswith("linux"), "Kiro V3 worker lease")
    def test_kiro_native_lease(self):
        sid = "sess_" + SID
        uid = "kiro:" + sid
        folder = ".kiro/sessions/test/" + sid
        log = self.write(folder + "/messages.jsonl", [{"kind": "user", "data": {"content": "sample"}}])
        meta = self.write(folder + "/session.json", [{"id": sid}])
        cli = self.root / "kiro-cli"
        cli.write_text("""#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
def reply(n, result):
    print(json.dumps(dict(id=n, result=result)), flush=True)
assert sys.argv[-2:] == ['--workspace-trust','untrusted']
assert json.loads(input())['method'] == 'initialize'
reply(1, {'agentCapabilities': {'loadSession':True, 'sessionCapabilities':{'delete':{}}}})
req = sys.stdin.readline()
if not req:
    sys.exit()
op = json.loads(req)
assert op['method'] == 'session/load'
sid = op['params']['sessionId']
root = Path.home()/'.kiro'
lease = root/'session-leases'/(sid+'.lease')
lease.parent.mkdir(exist_ok=True)
target = root/'sessions/test'/sid
case = os.getenv('CASE')
worker = subprocess.Popen([sys.executable,'-c','import time;time.sleep(10)'],stdin=subprocess.DEVNULL)
try:
    if case != 'absent':
        lease.write_text(json.dumps(dict(v=1, pid=worker.pid, hostId=os.uname().nodename,
                          parentPid=os.getpid() if case != 'race' else os.getppid())))
    if case == 'changed':
        (target/'messages.jsonl').write_text('changed')
    reply(2,{})
    req = sys.stdin.readline()
    if req:
        (root/'requested').touch()
        assert json.loads(req) == dict(id=3, jsonrpc='2.0', method='session/delete', params={'sessionId':sid})
        for path in target.iterdir():
            path.unlink()
        target.rmdir()
        reply(3,{})
finally:
    lease.unlink(missing_ok=True)
    worker.terminate()
    worker.wait()
""")
        cli.chmod(0o700)
        self.env["PATH"] = str(self.root) + os.pathsep + self.env["PATH"]
        self.call("sync")
        self.call("archived", 1, uid)
        for case in ("absent", "race", "changed"):
            self.env["CASE"] = case
            self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
            self.assertFalse((self.root / ".kiro/requested").exists())
            self.assertTrue(log.exists() and meta.exists())
        self.env.pop("CASE")
        self.write(folder + "/messages.jsonl", [{"kind": "user", "data": {"content": "sample"}}])
        self.call("sync")
        lease = self.write(".kiro/session-leases/" + sid + ".lease", [{"v": 1}])
        self.assertIn("lease", self.call("delete-many", [uid])[0]["reason"])
        lease.unlink()
        meta.write_text(json.dumps({"id": "other"}))
        self.assertIn("mismatch", self.call("delete-many", [uid])[0]["reason"])
        meta.write_text(json.dumps({"id": sid}))
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "deleted")
        self.assertFalse(log.parent.exists())
        self.call("sync")
        self.assertNotIn(uid, [r["uid"] for r in self.call("list")])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux exclusive file leases")
    def test_delete_claude(self):
        self.env["CLAUDE_CONFIG_DIR"] = str(self.root / "custom")
        base = "custom/projects/example/"
        uid = "claude:" + SID
        msg = {"sessionId": SID, "type": "user", "message": {"content": "test"}}
        main = self.write(base + SID + ".jsonl", [msg])
        child = self.write(base + SID + "/subagents/agent-one.jsonl", [msg])
        tool = self.write(base + SID + "/tool-results/one.txt", [msg])
        other = self.write(base + "unrelated.jsonl", [msg])
        backup = self.write("backup/" + SID + ".jsonl", [msg])
        shared = self.write("custom/history.jsonl", [msg])
        self.call("sync")
        self.call("archived", 1, uid)
        self.call("project-assign", uid, "inbox")
        self.assertIn("confirmation", self.call("delete-many", [uid])[0]["reason"])
        for path in (main, child, tool):
            with path.open("rb"):
                result = self.call("delete-many", [uid], ["claude-files"])[0]
                self.assertEqual(result["status"], "skipped", result)
                self.assertIn("lease", result["reason"])
                self.assertTrue(main.exists() and child.exists())
        result = self.call("delete-many", ["kiro:missing", uid, uid], ["claude-files"])
        self.assertEqual([r["status"] for r in result], ["skipped", "deleted"], result)
        self.assertFalse(main.exists() or child.parent.parent.exists())
        self.assertTrue(all(p.exists() for p in (backup, other, shared)))
        self.call("sync")
        self.assertNotIn(uid, [r["uid"] for r in self.call("list")])
        self.assertFalse(self.call("dashboard", "")["assignments"])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux exclusive file leases")
    def test_claude_unsafe_storage(self):
        base = ".claude/projects/example/" + SID
        row = {"sessionId": SID, "type": "user", "message": {"content": "test"}}
        main = self.write(base + ".jsonl", [row])
        uid = "claude:" + SID
        self.call("sync")

        def skipped():
            result = self.call("delete-many", [uid], ["claude-files"])[0]
            self.assertEqual(result["status"], "skipped", result)
            self.assertTrue(main.exists())
            self.assertTrue(self.call("get", uid))

        conflict = self.write(".claude/projects/duplicate/" + main.name, [row])
        skipped()
        conflict.unlink()
        child = self.root / base
        child.symlink_to(self.root, target_is_directory=True)
        skipped()
        child.unlink()
        child.mkdir()
        link = child / "unknown"
        link.touch()
        skipped()
        link.unlink()
        (child / "subagents").mkdir()
        link = child / "subagents" / "agent-one.jsonl"
        os.link(self.codex, link)
        skipped()
        link.unlink()
        link.symlink_to(self.codex)
        skipped()
        self.assertTrue(self.codex.exists())
        link.unlink()
        main.write_text(json.dumps(dict(row, sessionId="foreign")))
        skipped()
        self.call("sync")
        skipped()
        main.write_text(json.dumps(row))
        self.call("sync")
        proc_start = Path("/proc/self/stat").read_text().rsplit(")", 1)[1].split()[19]
        self.write(f".claude/sessions/{os.getpid()}.json",
                   [{"pid": os.getpid(), "sessionId": SID, "procStart": proc_start}])
        skipped()

    def test_acp_fork(self):
        cli = self.root / "fake-acp"
        cli.write_text("""#!/usr/bin/env python3
import json, os, sys
assert sys.argv[1] == 'acp'
initialize = json.loads(input())
assert initialize['method'] == 'initialize'
case = os.getenv('CASE')
caps = {} if case == 'unsupported' else {'fork': {}}
print(json.dumps({'id':1,'result':{'agentCapabilities':{'sessionCapabilities':caps}}}),flush=True)
if case == 'unsupported':
    assert not sys.stdin.read()
    sys.exit()
op = json.loads(input())
assert op['method'] == 'session/fork'
assert op['params'] == {'sessionId':'original', 'cwd':os.getcwd(), 'mcpServers':[]}
print(json.dumps({'method':'session/update', 'params':{}}))
print(json.dumps({'id':2,'result':{'sessionId':case or 'new-id'}}),flush=True)
assert not sys.stdin.read()
""")
        cli.chmod(0o700)
        for agent in ("agy", "kiro"):
            args = ("fork", agent, "original", str(self.root), str(cli))
            self.env.pop("CASE", None)
            self.assertEqual(self.call(*args), "new-id")
            for case in ("original", "unsupported", "../unsafe"):
                self.env["CASE"] = case
                with self.assertRaises(subprocess.CalledProcessError):
                    self.call(*args)

        self.write(".gemini/antigravity-cli/brain/new-id/.system_generated/logs/transcript.jsonl",
                   [{"type": "USER_INPUT", "content": "branch"}])
        self.write(".kiro/sessions/new-id.jsonl", [{"kind": "user", "data": {"content": "branch"}}])
        self.write(".kiro/sessions/new-id.json", [{}])
        self.call("sync")
        rows = self.call("dashboard", "branch")["rows"]
        self.assertEqual(len(rows), 2)
        for row in rows:
            self.assertEqual(row["fork_parent"], row["agent"] + ":original")
            self.assertGreater(row["created"], 0)

    def test_sources(self):
        self.write(".claude/projects/test/chat.jsonl", [
            {"type": "user", "message": {"content": "hello"}, "cwd": "/work"},
            {"type": "user", "message": {"content": [{"type": "tool_result", "text": "private"}]}}])
        self.write(".kiro/sessions/abc/sess_demo/messages.jsonl",
                   [{"payload": {"type": "user", "content": "test"}}])
        self.write(".kiro/sessions/abc/sess_demo/session.json",
                   [{"workspacePaths": ["/work"], "title": "Kiro test"}])
        kiro = self.root / ".local/share/kiro-cli/data.sqlite3"
        kiro.parent.mkdir(parents=True)
        with closing(sqlite3.connect(kiro)) as db, db:
            db.execute("CREATE TABLE conversations_v2 (key, conversation_id, value, updated_at)")
            db.execute("INSERT INTO conversations_v2 VALUES (?, ?, ?, ?)",
                       ("/work", "old", json.dumps({"history": [
                        {"user": {"content": {"Prompt": {"prompt": "legacy"}}}}]}), 10000))
        for kind in ("antigravity", "antigravity-cli"):
            self.write(f".gemini/{kind}/brain/abc/.system_generated/logs/transcript.jsonl", [
                {"type": "USER_INPUT", "content": "<USER_REQUEST>hi</USER_REQUEST>private"},
                {"type": "PLANNER_RESPONSE", "content": "ok"}])
        if shutil.which("zstd"):
            subprocess.run(["zstd", "-q", str(self.codex)], check=True)
            self.codex.unlink()
        self.assertFalse(self.call("sync")["warnings"])
        self.assertEqual(self.call("sync")["changed"], 0)
        rows = self.call("list")
        self.assertEqual(len(rows), 6)
        self.assertFalse(any("fork_parent" in r for r in self.call("dashboard")["rows"]))
        self.assertEqual(set(r["agent"] for r in rows),
                         {"codex", "kiro", "claude", "agy", "agy-desktop"})
        self.assertFalse(self.call("list", "private"))
        self.assertEqual(self.call("list", "验证")[0]["turns"], 2)
        self.assertEqual(self.call("get", "agy:abc"), [["user", "hi"], ["assistant", "ok"]])

    def test_search_modified_local_time(self):
        self.env["TZ"] = "Asia/Shanghai"
        midnight = datetime.fromisoformat("2026-08-11T00:00:00+08:00").timestamp()
        os.utime(self.codex, (midnight, midnight))
        for name, offset in (("before", -1), ("late", 86399), ("after", 86400)):
            message = "Mention 2026-08-11 00:00" if name == "before" else "other"
            path = self.write(f".claude/projects/test/{name}.jsonl", [
                {"type": "user", "message": {"content": message}}])
            os.utime(path, (midnight + offset, midnight + offset))
        self.call("sync")
        self.call("archived", 1, "claude:late")

        def matches(query):
            return [row["sid"] for row in self.call("list", query)]

        self.assertEqual(matches("2026-08-11"), ["late", SID])
        self.assertEqual(matches("2026-08-11 00:00"), [SID])
        self.assertEqual(matches("2026-08-12"), ["after"])
        self.assertEqual(matches("23:59"), ["late", "before"])
        self.assertEqual(matches("2026-08"), matches(""))
        self.assertEqual(matches("mention"), ["before"])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_delete_many(self):
        import fcntl
        folder = ".gemini/antigravity-cli"
        transcript = self.write(f"{folder}/brain/demo/.system_generated/logs/transcript.jsonl",
                                [{"type": "USER_INPUT", "content": "<USER_REQUEST>test</USER_REQUEST>"}])
        database = self.write(f"{folder}/conversations/demo.db", [])
        lock = self.write(f"{folder}/presence/demo.lock", [])
        kiro = ".kiro/sessions/example/sess_sample"
        self.write(f"{kiro}/messages.jsonl", [{"payload": {"type": "user", "content": "sample"}}])
        self.write(f"{kiro}/session.json", [{"sessionId": "sess_sample"}])
        self.write(f"{kiro}/session.lock", [])
        cli = self.root / "agy"
        cli.write_text("""#!/usr/bin/env python3
import fcntl, json, os, sys
from pathlib import Path
assert json.loads(input())['method'] == 'initialize'
case = os.getenv('CASE')
base = Path.home() / '.gemini/antigravity-cli'
if case == 'race':
    lock = (base / 'presence/demo.lock').open('r+')
    fcntl.flock(lock, fcntl.LOCK_EX)
caps = {} if case == 'unsupported' else {'delete': {}}
print(json.dumps({'id':1,'result':{'agentCapabilities':{'sessionCapabilities':caps}}}), flush=True)
line = sys.stdin.readline()
if not line:
    sys.exit()
op = json.loads(line)
assert op['method'] == 'session/delete'
if case != 'residual':
    if op['params'] == {'sessionId':'demo'}:
        (base / 'brain/demo/.system_generated/logs/transcript.jsonl').unlink()
        (base / 'conversations/demo.db').unlink()
    else:
        assert op['params'] == {'sessionId':'sess_sample'}
        directory = Path.home() / '.kiro/sessions/example/sess_sample'
        (directory / 'messages.jsonl').unlink()
        (directory / 'session.json').unlink()
print(json.dumps({'id':2,'result':{}}), flush=True)
""")
        cli.chmod(0o700)
        shutil.copy(cli, self.root / "kiro-cli")
        self.env["PATH"] = str(self.root) + os.pathsep + self.env["PATH"]
        self.call("sync")
        uid = "agy:demo"
        self.call("archived", 1, uid)
        self.call("project-assign", uid, "inbox")
        for case, status in (("unsupported", "skipped"), ("race", "skipped"), ("residual", "failed")):
            self.env["CASE"] = case
            self.assertEqual(self.call("delete-many", [uid])[0]["status"], status)
            self.assertTrue(transcript.exists() and database.exists())
            self.assertTrue(self.call("get", uid))
        self.env.pop("CASE")
        with lock.open("r+") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        result = self.call("delete-many", [uid, "claude:missing", uid, "kiro:sess_sample"])
        self.assertEqual([r["status"] for r in result], ["deleted", "skipped", "deleted"])
        self.assertFalse(transcript.exists() or database.exists())
        self.call("sync")
        self.assertEqual([r["uid"] for r in self.call("list")], ["codex:" + SID])
        self.assertFalse(self.call("dashboard", "")["assignments"])

    def agy_fixture(self):
        root = self.root / ".gemini/antigravity-cli"
        logs = root / "brain" / SID / ".system_generated/logs"
        self.transcripts = []
        for name in ("transcript", "transcript_full"):
            for path in (logs / (name + ".jsonl"), logs / "chunks" / name / "00000000.jsonl"):
                self.transcripts.append(self.write(path, [{"type": "USER_INPUT", "content": "example"}]))
        self.lock = self.write(root / "presence" / (SID + ".lock"), [])
        self.meta = root / "conversations" / (SID + ".db")
        self.meta.parent.mkdir()
        with sqlite3.connect(self.meta) as src:
            src.execute("CREATE TABLE trajectory_meta(cascade_id TEXT)")
            src.execute("INSERT INTO trajectory_meta VALUES(?)", (SID,))
        cli = self.root / "agy"
        cli.write_text("""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
root = Path.home() / '.gemini/antigravity-cli'
case = os.getenv('CASE')
if sys.argv[1] == 'acp':
    assert json.loads(input())['method'] == 'initialize'
    caps = {'delete': {}} if case == 'acp-rejected' else {}
    print(json.dumps({'id':1,'result':{'agentCapabilities':{'sessionCapabilities':caps}}}), flush=True)
    if caps:
        assert json.loads(input())['method'] == 'session/delete'
        print(json.dumps({'id':2,'error':{'code':-1}}))
    sys.exit()
assert sys.argv[1:3] == ['conversations', 'clean']
flag, sid = sys.argv[3:]
assert sid == '12345678-1234-1234-1234-123456789abc'
log = root / 'brain' / sid / '.system_generated/logs/transcript_full.jsonl'
meta = root / 'conversations' / (sid + '.db')
if flag == '--dry-run' and case == 'changed':
    log.write_text('newer')
print('Matched ' + ('2' if case == 'many' else '1') + ' conversation(s) to delete (8 KB on disk):')
print('  ID     SIZE    MODIFIED    ROLE   TITLE')
print('  ' + ('other' if case == 'wrong' else sid) + '  8 KB  2026-01-01   main  (untitled)')
if flag == '--dry-run':
    print('Dry run only; no changes made.')
    sys.exit()
assert flag == '--yes'
(root / 'called').touch()
if case == 'refuse':
    sys.exit(1)
if case != 'residual':
    meta.unlink()
    (root / 'presence' / (sid + '.lock')).unlink()
if case == 'race':
    log.write_text('replaced')
print('Deleted 1 conversation(s), reclaimed 8 KB.')
""")
        cli.chmod(0o700)
        self.env["PATH"] = str(self.root) + os.pathsep + self.env["PATH"]
        self.call("sync")
        return root

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_agy_native_cleanup(self):
        import fcntl
        root = self.agy_fixture()
        uid = "agy:" + SID
        self.call("archived", 1, uid)
        self.call("project-assign", uid, "inbox")
        keep = [self.write(root / "brain" / SID / ".user_uploaded/sample.txt", ["keep"]),
                self.write(root / "brain/other/.system_generated/logs/transcript.jsonl", ["keep"]),
                self.write(self.transcripts[0].parent / "notes.txt", ["keep"])]
        with self.lock.open("r+") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        self.assertFalse((root / "called").exists())
        result = self.call("delete-many", [uid, uid, "agy-desktop:" + SID])
        self.assertEqual([item["status"] for item in result], ["deleted", "skipped"])
        self.assertFalse(any(p.exists() for p in [self.meta, *self.transcripts]))
        self.assertTrue(all(p.is_file() for p in keep))
        self.call("sync")
        self.assertNotIn(uid, [r["uid"] for r in self.call("list")])
        self.assertFalse(self.call("dashboard", "")["assignments"])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_agy_native_preflight(self):
        root = self.agy_fixture()
        uid = "agy:" + SID
        for case in ("many", "wrong", "acp-rejected", "changed"):
            with self.subTest(case=case):
                self.env["CASE"] = case
                self.assertNotEqual(self.call("delete-many", [uid])[0]["status"], "deleted")
                self.assertFalse((root / "called").exists())
        del self.env["CASE"]
        self.transcripts[-1].unlink()
        self.transcripts[-1].symlink_to(self.codex)
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        self.assertFalse((root / "called").exists())
        self.assertTrue(self.meta.exists() and self.codex.exists())

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_agy_native_unconfirmed(self):
        root = self.agy_fixture()
        uid = "agy:" + SID
        for case in ("refuse", "residual", "race"):
            with self.subTest(case=case):
                self.env["CASE"] = case
                self.assertEqual(self.call("delete-many", [uid])[0]["status"], "failed")
                self.assertTrue((root / "called").exists())
                self.assertTrue(all(p.is_file() for p in self.transcripts))
                self.assertTrue(self.call("get", uid))

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_agy_native_wrong_database(self):
        root = self.agy_fixture()
        with sqlite3.connect(self.meta) as src:
            src.execute("UPDATE trajectory_meta SET cascade_id='other'")
        result = self.call("delete-many", ["agy:" + SID])
        self.assertEqual(result[0]["status"], "skipped")
        self.assertFalse((root / "called").exists())
        self.assertTrue(self.meta.exists() and all(p.exists() for p in self.transcripts))

    def codex_delete_fixture(self, archived=False):
        # A test must never resolve the user's real Codex executable.
        cli = self.root / "codex"
        cli.write_text("""#!/usr/bin/env python3
import os, sqlite3, sys
from pathlib import Path
root = Path(os.environ['CODEX_HOME'])
case = os.getenv('CASE')
if sys.argv[1:] == ['delete', '--help']:
    print('unsupported' if case == 'old' else 'codex delete --force')
    sys.exit()
assert sys.argv[1:3] == ['delete', '--force'] and len(sys.argv) == 4
sid = sys.argv[3]
(root / 'called').write_text(sid)
if case == 'reject':
    sys.exit(1)
with sqlite3.connect(root / 'state_5.sqlite') as db:
    path, = db.execute('SELECT rollout_path FROM threads WHERE id=?', (sid,)).fetchone()
    if case != 'residual':
        Path(path).unlink()
    if case != 'indexed':
        db.execute('DELETE FROM threads WHERE id=?', (sid,))
""")
        cli.chmod(0o700)
        self.env["PATH"] = str(self.root) + os.pathsep + self.env["PATH"]
        self.native = self.root / ".codex"
        if archived:
            target = self.native / "archived_sessions" / self.codex.name
            target.parent.mkdir()
            self.codex = self.codex.rename(target)
        rows = [json.loads(line) for line in self.codex.read_text().splitlines()]
        rows[0]["payload"].update(id=SID, thread_source="user")
        self.write(self.codex, rows)
        with sqlite3.connect(self.native / "state_5.sqlite") as src:
            src.execute("CREATE TABLE threads(id,rollout_path,thread_source,source,archived)")
            src.execute("INSERT INTO threads VALUES(?,?,'user','cli',?)",
                        (SID, str(self.codex), int(archived)))
        self.call("sync")
        return "codex:" + SID

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_codex_native_delete(self):
        uid = self.codex_delete_fixture()
        self.call("project-assign", uid, "inbox")
        result = self.call("delete-many", [uid, "codex:missing", uid])
        self.assertEqual([r["status"] for r in result], ["deleted", "skipped"])
        self.assertEqual((self.native / "called").read_text(), SID)
        self.assertFalse(self.codex.exists())
        self.call("sync")
        self.assertFalse(self.call("list"))
        self.assertFalse(self.call("dashboard", "")["assignments"])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_codex_delete_archived_and_locked(self):
        import fcntl
        uid = self.codex_delete_fixture(archived=True)
        lock = self.write(f".codex/thread-writer-locks/{SID}.lock", [])
        with lock.open("r+") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
            self.assertFalse((self.native / "called").exists())
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "deleted")

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_codex_delete_validation(self):
        uid = self.codex_delete_fixture()
        self.env["CASE"] = "old"
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        del self.env["CASE"]
        with self.codex.open("a") as out:
            out.write("{}\n")
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        self.call("sync")
        with sqlite3.connect(self.native / "state_5.sqlite") as src:
            src.execute("UPDATE threads SET rollout_path='elsewhere'")
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        self.assertTrue(self.codex.exists())
        self.assertFalse((self.native / "called").exists())

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_codex_delete_rejects_shared_and_unverified_rollouts(self):
        uid = self.codex_delete_fixture()
        with sqlite3.connect(self.native / "state_5.sqlite") as src:
            src.execute("INSERT INTO threads VALUES('other',?,'user','cli',0)", (str(self.codex),))
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        with sqlite3.connect(self.native / "state_5.sqlite") as src:
            src.execute("DELETE FROM threads WHERE id='other'")
        self.codex.write_text(self.codex.read_text().replace(SID, "different"))
        self.call("sync")
        self.assertEqual(self.call("delete-many", [uid])[0]["status"], "skipped")
        self.assertFalse((self.native / "called").exists())

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux session locks")
    def test_codex_delete_requires_native_confirmation(self):
        uid = self.codex_delete_fixture()
        original = self.codex.read_bytes()
        for case in ("reject", "indexed", "residual"):
            with self.subTest(case=case):
                self.env["CASE"] = case
                self.assertEqual(self.call("delete-many", [uid])[0]["status"], "failed")
                self.assertTrue(self.call("get", uid))
                if case == "indexed":
                    self.codex.write_bytes(original)
                    self.call("sync")

    def test_archive_many(self):
        self.write(".claude/projects/test/project.jsonl", [
            {"type": "user", "message": {"content": "question"}}])
        self.call("sync")
        first, second = "codex:" + SID, "claude:project"

        def flags():
            return {row["uid"]: row["archived"] for row in self.call("list")}

        before = self.codex.read_bytes()
        self.assertEqual(self.call("archive-many", 1, [first, second, first]), 2)
        self.assertEqual(flags(), {first: 1, second: 1})
        self.assertEqual(self.call("archive-many", 0, [first]), 1)
        self.assertEqual(flags(), {first: 0, second: 1})
        for invalid in [(1, [first, "kiro:removed"]), (0, [second, "live:t1"]),
                        (0, [second, None]), (2, [first]), (False, [second]),
                        ("1", [first]), (1, first), (0, [])]:
            with self.assertRaises(subprocess.CalledProcessError):
                self.call("archive-many", *invalid)
        self.assertEqual(flags(), {first: 0, second: 1})
        self.assertEqual(self.call("archive-many", 0, [second, first]), 2)
        self.assertEqual(flags(), {first: 0, second: 0})
        self.assertEqual(before, self.codex.read_bytes())

    def test_project_workspaces(self):
        project = self.call("project-create", "  Emacs 配置  ")
        pid = project["id"]
        self.assertEqual(project["name"], "Emacs 配置")
        self.assertIsNone(project["default"])
        self.assertFalse(Path(project["scratch"]).exists())
        self.assertEqual(self.call("dashboard")["projects"], [project])
        for name in ("", "INBOX", "All sessions", "other\nname", "emacs 配置"):
            with self.assertRaises(subprocess.CalledProcessError):
                self.call("project-create", name)
        other = self.call("project-create", "Harqin")["id"]
        repos = [self.root / name for name in ("editor", "plugins", "editor/nested")]
        for repo in repos:
            repo.mkdir()
        editor, plugins, nested = map(str, repos)
        self.call("workspace-add", pid, editor + "/")
        self.call("workspace-add", pid, plugins)
        self.call("workspace-add", other, nested)
        for op, value in (("workspace-add", editor + "/./"), ("workspace-default", editor),
                          ("workspace-remove", editor), ("workspace-add", "relative")):
            with self.assertRaises(subprocess.CalledProcessError):
                self.call(op, other, value)
        for index, cwd in enumerate([editor + "/lisp", editor + "-old", plugins, nested + "/test", ""]):
            self.write(f".claude/projects/sample/s{index}.jsonl",
                       [{"type": "user", "cwd": cwd, "message": {"content": "work"}}])
        self.call("sync")
        self.assertEqual({r["sid"]: r["project"] for r in self.call("dashboard")["rows"]},
                         {"s0": pid, "s1": "inbox", "s2": pid, "s3": other, "s4": "inbox", SID: "inbox"})
        self.assertEqual(self.call("projects")[0]["default"], editor)
        self.call("workspace-default", pid, plugins)
        self.assertEqual(self.call("projects")[0]["default"], plugins)
        self.call("workspace-remove", pid, plugins)
        self.assertEqual(self.call("projects")[0]["default"], editor)
        self.call("alias", "Hidden session", "claude:s3")
        filtered = self.call("dashboard", "eMaCs 配置")
        self.assertIn(["claude:s3", "Hidden session", "work"], filtered["filtered_titles"])
        self.assertFalse(self.call("dashboard")["filtered_titles"])
        self.assertEqual([r["sid"] for r in filtered["rows"]], ["s0"])
        self.assertEqual(dict(filtered["filtered"])["claude:s3"], other)
        self.assertNotIn("claude:s0", dict(filtered["filtered"]))
        self.call("workspace-remove", pid, editor)
        self.assertIsNone(self.call("projects")[0]["default"])
        self.assertTrue(all(r.is_dir() for r in repos))

    def test_project_membership_and_search(self):
        uid = "codex:" + SID
        topic = self.call("project-create", "Planning")
        pid = topic["id"]
        other = self.call("project-create", "Other")["id"]
        self.call("workspace-add", other, str(self.root))
        self.write(".claude/projects/example/note.jsonl", [
            {"type": "user", "cwd": topic["scratch"] + "/notes", "message": {"content": "notes"}}])
        for op, args in (("project-inherit", ("unknown:1", pid)), ("project-inherit", ("codex:../bad", pid)),
                         ("project-assign", (uid, pid)), ("project-inherit", (uid, "missing"))):
            with self.assertRaises(subprocess.CalledProcessError):
                self.call(op, *args)
        self.assertTrue(self.call("project-inherit", uid, pid))
        self.assertFalse(self.call("project-inherit", uid, other))
        self.call("sync")
        self.call("project-rename", pid, "个人计划")
        self.call("project-pin", pid, 1)
        self.call("project-archive", pid, 1)
        self.call("workspace-add", pid, str(self.codex.parent))
        result = self.call("dashboard", "个人计划")
        restored = next(p for p in result["projects"] if p["id"] == pid)
        self.assertEqual((restored["pinned"], restored["archived"], restored["scratch"]),
                         (1, 1, topic["scratch"]))
        self.assertEqual({r["sid"]: r["project_source"] for r in result["rows"]},
                         {"note": "workspace", SID: "inherited"})
        self.call("project-assign", uid, "inbox")
        self.assertFalse(self.call("project-inherit", uid, other))
        self.call("sync")
        row, = self.call("dashboard", "Inbox")["rows"]
        self.assertEqual((row["project"], row["project_source"], row["cwd"]),
                         ("inbox", "manual", str(self.root)))
        self.assertEqual(self.call("dashboard", "nothing")["assignments"], [[uid, "inbox"]])
        with self.assertRaises(subprocess.CalledProcessError):
            self.call("project-assign", uid, pid)
        self.call("project-archive", pid, 0)
        self.call("project-assign", uid, pid)
        self.assertEqual(len(self.call("dashboard", "个人计划")["rows"]), 2)
        self.call("project-assign", uid, "auto")
        row, = self.call("dashboard", "Other")["rows"]
        self.assertEqual((row["project"], row["project_source"]), (other, "workspace"))
        self.call("project-rename", other, "2001-01-01")
        self.assertEqual(self.call("dashboard", "2001-01-01")["rows"], [])
        self.assertEqual(self.call("dashboard")["assignments"], [])

    def test_project_backup(self):
        uid = "codex:" + SID
        a = self.call("project-create", "First")["id"]
        b = self.call("project-create", "Second")["id"]
        self.call("sync")
        self.call("workspace-add", a, str(self.root))
        self.call("project-assign", uid, b)
        self.call("project-inherit", "kiro:pending", a)
        self.call("project-archive", b, 1)
        self.call("project-pin", a, 1)
        snapshot = self.call("backup")["path"]
        original = self.call("dashboard")
        self.call("project-rename", a, "temp")
        self.call("project-rename", b, "First")
        self.call("project-rename", a, "Second")
        self.call("workspace-remove", a, str(self.root))
        self.call("workspace-add", b, str(self.root))
        self.call("project-assign", uid, "auto")
        self.call("restore", snapshot)
        self.assertEqual(self.call("dashboard"), original)
        (self.root / ".local/share/herdrel-home/history.sqlite3").unlink()
        extra = self.call("project-create", "Third")
        self.call("restore", snapshot)
        self.call("sync")
        original["projects"].append(extra)
        self.assertEqual(self.call("dashboard"), original)
        with gzip.open(snapshot, "rt") as src:
            data = json.load(src)
        legacy = self.root / "old.gz"
        with gzip.open(legacy, "wt") as out:
            json.dump({k: data[k] for k in ("format", "sessions")}, out)
        self.call("restore", str(legacy))
        self.assertEqual(self.call("dashboard"), original)
        bad = self.root / "bad.gz"
        for overrides in ({"id": "../bad"}, {"name": "Third"}, {"default": "/tmp/unregistered"}):
            with gzip.open(bad, "wt") as out:
                projects = [data["projects"][0], dict(data["projects"][1], **overrides)]
                json.dump(dict(data, projects=projects), out)
            with self.assertRaises(subprocess.CalledProcessError):
                self.call("restore", str(bad))
            self.assertEqual(self.call("dashboard"), original)

    def test_migration(self):
        self.call("sync")
        uid = "codex:" + SID
        cli = self.root / "fake-cli"
        cli.write_text("#!/bin/sh\necho --fork-session\n")
        cli.chmod(0o700)
        def migrate(target):
            return self.call("migrate", uid, target, str(self.root), str(cli))
        args = migrate("claude")["args"]
        self.assertEqual((args[0], args[2]), ("--resume", "--fork-session"))
        file = Path(args[1])
        self.assertEqual(file.stat().st_mode & 0o077, 0)
        first, last = map(json.loads, file.read_text().splitlines())
        self.assertEqual(first["message"]["role"], "user")
        self.assertEqual(last["message"]["role"], "assistant")
        self.assertEqual(last["message"]["content"][0]["text"], "验证结束")
        self.assertIsNone(first["parentUuid"])
        self.assertEqual(first["uuid"], last["parentUuid"])
        self.assertNotEqual(first["sessionId"], SID)
        self.assertNotEqual(migrate("claude")["args"][1], args[1])
        for target in ("kiro", "agy", "codex"):
            plan = migrate(target)
            self.assertNotIn("args", plan)
            self.assertIn("修复测试", plan["task"])
            self.assertIn("验证结束", plan["task"])
            self.assertNotIn("private", plan["task"])
            self.assertEqual("fallback" in plan, target == "codex")
        cli.write_text("#!/bin/sh\nexit 1\n")
        self.assertIn("task", migrate("claude"))

    def test_auto_context_limit(self):
        self.write(".claude/projects/test/long.jsonl", [
            {"type": "user", "message": {"content": "first\x1b[201~" + "x" * 20000}},
            {"type": "assistant", "message": {"content": "last"}}])
        self.call("sync")
        task = self.call("migrate", "claude:long", "kiro", str(self.root), "kiro-cli")["task"]
        self.assertLess(len(task), 16500)
        self.assertIn("first", task)
        self.assertIn("last", task)
        self.assertIn("已省略", task)
        self.assertNotIn("\x1b", task)

    def test_codex_continuation_preserves_thread_and_settings(self):
        page_id = "bbbbbbbb-1234-1234-1234-123456789abc"
        uid, old = "codex:" + SID, "codex:" + page_id
        # Simulate the old index, with both the first file and a page of the
        # same thread stored as independent sessions.
        self.call("sync")
        rows = [json.loads(line) for line in self.codex.read_text().splitlines()]
        rows[0]["payload"]["id"] = SID
        self.write(self.codex, rows)
        page = self.write(self.codex.with_name(f"rollout-{SID}_{page_id}.jsonl"), [
            {"type": "session_meta", "payload": {"session_id": SID, "cwd": str(self.root),
             "history_base": {"thread_id": SID, "end_ordinal_exclusive": 3}}},
            {"type": "response_item", "payload": {"type": "message", "role": "assistant",
              "content": "第二段回复"}}])
        database = self.root / ".local/share/herdrel-home/history.sqlite3"
        with closing(sqlite3.connect(database)) as db, db:
            db.execute("""INSERT INTO sessions SELECT ?,agent,?,cwd,updated,title,turns,preview,
                          body,?,native,1,'保留标题' FROM sessions WHERE uid=?""",
                       (old, page_id, json.dumps([2, str(page)]), uid))
        topic = self.call("project-create", "Design")["id"]
        self.call("project-assign", old, topic)
        self.assertFalse(self.call("sync")["warnings"])
        self.assertEqual(self.call("dashboard")["assignments"], [[uid, topic]])
        self.assertNotIn("fork_parent", self.call("dashboard")["rows"][0])
        row, = self.call("list")
        self.assertEqual((row["uid"], row["sid"], row["native"]), (uid, SID, 1))
        self.assertEqual((row["alias"], row["archived"]), ("保留标题", 1))
        self.assertEqual(self.call("get", uid), [["user", "修复测试"], ["assistant", "第二段回复"]])
        self.assertEqual(self.call("sync")["changed"], 0)
        self.assertFalse(self.call("list", page_id))
        # Restoring a pre-fix backup must not recreate the spurious session.
        with gzip.open(self.root / "prior.gz", "wt") as out:
            json.dump({"format": "herdrel-history-v1", "sessions": [
                dict(row, sid=page_id, body=[["assistant", "分段"]])]}, out)
        self.call("restore", str(self.root / "prior.gz"))
        self.assertEqual([r["uid"] for r in self.call("list")], [uid])
        database.unlink()
        self.call("restore", str(self.root / "prior.gz"))
        restored, = self.call("list")
        self.assertEqual((restored["sid"], restored["alias"], restored["archived"]),
                         (SID, "保留标题", 1))
        self.assertEqual(self.call("get", uid)[0][1], "修复测试")

    def test_codex_first_id_fallback_and_multiple_pages(self):
        pages = ["aaaa0000-1234-1234-1234-123456789abc", "bbbb0000-1234-1234-1234-123456789abc"]
        for i, page_id in enumerate(pages):
            self.write(self.codex.with_name(f"rollout-2026-01-02T12-30-0{i}-{SID}_{page_id}.jsonl"), [
                {"type": "session_meta", "payload": {
                 "history_base": {"thread_id": SID, "end_ordinal_exclusive": 4 + i * 2}}},
                {"type": "event_msg", "payload": {"type": "agent_message", "message": f"page{i}"}}])
        self.codex = self.codex.rename(self.codex.with_name(f"rollout-2026-01-02T12-29-59-{SID}.jsonl"))
        self.call("sync")
        self.assertEqual([row["sid"] for row in self.call("list")], [SID])
        self.assertEqual([msg for _, msg in self.call("get", "codex:" + SID)],
                         ["修复测试", "验证结束", "page0", "page1"])

    @unittest.skipUnless(shutil.which("zstd"), "zstd CLI needed to create fixture")
    def test_codex_compressed_continuation(self):
        other = "bbbbbbbb-1234-1234-1234-123456789abc"
        page = self.write(self.codex.with_name(f"rollout-{SID}_{other}.jsonl"), [
            {"type": "session_meta", "payload": {"id": SID,
             "history_base": {"thread_id": SID, "end_ordinal_exclusive": 4}}},
            {"type": "event_msg", "payload": {"type": "user_message", "message": "继续"}}])
        subprocess.run(["zstd", "-q", str(page)], check=True)
        for keep_raw in (True, False):
            if not keep_raw:
                page.unlink()
            self.assertFalse(self.call("sync")["warnings"])
            row, = self.call("list")
            self.assertEqual((row["sid"], row["turns"]), (SID, 3))
            self.assertEqual(self.call("get", "codex:" + SID)[-1][1], "继续")
        rows = [json.loads(line) for line in self.codex.read_text().splitlines()]
        rows[1]["payload"]["content"][0]["text"] = "补充测试"
        self.write(self.codex, rows)
        self.assertEqual(self.call("sync")["changed"], 1)
        self.assertEqual(self.call("get", "codex:" + SID)[0][1], "补充测试")

    def test_codex_native_fork_stays_separate(self):
        child = "dddddddd-1234-1234-1234-123456789abc"
        part = "eeeeeeee-1234-1234-1234-123456789abc"
        self.write(self.codex.with_name(f"rollout-{child}_{part}.jsonl"), [
            {"type": "session_meta", "payload": {"id": child, "forked_from_id": SID,
             "history_base": {"thread_id": SID, "end_ordinal_exclusive": 4}}},
            {"type": "event_msg", "payload": {"type": "user_message", "message": "独立分支"}}])
        self.call("sync")
        self.assertEqual({r["sid"] for r in self.call("list")}, {SID, child})
        self.assertEqual(self.call("list", "独立分支")[0]["sid"], child)
        self.assertEqual(self.call("get", "codex:" + SID)[-1][1], "验证结束")

    def test_codex_fork_project(self):
        child = "dddddddd-1234-1234-1234-123456789abc"
        grandchild = "eeeeeeee-1234-1234-1234-123456789abc"
        parent = "codex:" + SID
        uid = "codex:" + child
        topic = self.call("project-create", "Topic")["id"]
        self.call("sync")
        self.call("project-assign", parent, topic)
        self.call("alias", "Parent title", parent)
        for sid, origin in [(child, SID), (grandchild, child)]:
            self.write(self.codex.with_name(f"rollout-{sid}.jsonl"), [
                {"type": "session_meta", "payload": {"id": sid, "forked_from_id": origin,
                                                     "timestamp": "2026-01-01T00:00:00.123Z"}},
                {"type": "event_msg", "payload": {"type": "user_message", "message": "branch"}}])
        self.call("sync")

        def rows(query=""):
            return {r["sid"]: r for r in self.call("dashboard", query)["rows"]}

        result = rows("Topic")
        self.assertEqual(set(result), {SID, child, grandchild})
        self.assertEqual(result[child]["fork_parent"], parent)
        self.assertEqual(result[child]["fork_title"], "Parent title")
        self.assertEqual(result[child]["project_source"], "fork")
        self.assertEqual(result[grandchild]["project"], topic)
        self.assertEqual(rows("branch")[child]["fork_title"], "Parent title")
        self.call("project-assign", uid, "inbox")
        self.assertEqual(rows()[child]["project"], "inbox")
        self.call("project-assign", uid, "auto")
        self.assertEqual(rows()[child]["project"], topic)
        other = self.call("project-create", "Other")["id"]
        self.call("project-assign", parent, other)
        self.assertEqual(rows()[grandchild]["project"], other)
        self.call("project-assign", uid, topic)
        self.call("sync")
        self.assertEqual(rows()[child]["project"], topic)
        self.assertEqual(rows()[grandchild]["project"], topic)

        # Clearing the relation cache emulates an upgrade with unchanged stamps.
        database = self.root / ".local/share/herdrel-home/history.sqlite3"
        with closing(sqlite3.connect(database)) as db, db:
            db.execute("DROP TABLE codex_forks")
            db.execute("CREATE TABLE codex_forks (uid TEXT PRIMARY KEY, parent TEXT NOT NULL)")
        self.assertEqual(self.call("sync")["changed"], 0)
        self.assertEqual(rows()[child]["fork_parent"], parent)
        self.assertEqual(rows()[child]["created"], 1767225600.123)

    def test_fork_backup_and_missing_parent(self):
        child = "dddddddd-1234-1234-1234-123456789abc"
        parent = "codex:" + SID
        fork = self.write(self.codex.with_name(f"rollout-{child}.jsonl"), [
            {"type": "session_meta", "payload": {"id": child, "forked_from_id": SID}},
            {"type": "event_msg", "payload": {"type": "user_message", "message": "fork text"}}])
        self.codex.unlink()
        self.call("sync")
        row, = self.call("dashboard")["rows"]
        self.assertEqual((row["fork_parent"], row["fork_title"], row["project"]),
                         (parent, None, "inbox"))
        backup = self.call("backup")["path"]
        fork.unlink()
        (self.root / ".local/share/herdrel-home/history.sqlite3").unlink()
        self.call("restore", backup)
        row, = self.call("dashboard")["rows"]
        self.assertEqual(row["fork_parent"], parent)

    def test_codex_internal_threads_and_old_index(self):
        child = "aaaaaaaa-1234-1234-1234-123456789abc"
        review = "bbbbbbbb-1234-1234-1234-123456789abc"
        fork = "cccccccc-1234-1234-1234-123456789abc"
        for sid in (child, review, fork):
            self.write(self.codex.with_name(f"rollout-{sid}.jsonl"), [
                {"type": "session_meta", "payload": {"id": sid, "cwd": str(self.root),
                 "forked_from_id": SID, "parent_thread_id": SID}},
                {"type": "event_msg", "payload": {"type": "user_message",
                 "message": "user branch" if sid == fork else "background only"}}])
        self.call("sync")
        self.call("alias", "Guardian review", "codex:" + fork)
        self.call("archived", 1, "codex:" + fork)
        old = self.call("backup")
        self.assertEqual(old["count"], 4)

        # These IDs were cached before the source was known. The rollout
        # files (and thus the cache stamps) do not need to change.
        state = self.root / ".codex/state_5.sqlite"
        with closing(sqlite3.connect(state)) as db, db:
            db.execute("CREATE TABLE threads (id TEXT, thread_source TEXT)")
            db.executemany("INSERT INTO threads VALUES (?,?)", [
                (child, "subagent"), (review, "guardian_review"), (fork, "user")])
        self.codex.with_name(f"rollout-{review}.jsonl").unlink()
        self.assertFalse(self.call("sync-home")["warnings"])
        self.assertEqual({r["sid"] for r in self.call("list")}, {SID, fork})
        self.assertFalse(self.call("list", "background only"))
        branch, = self.call("list", "Guardian review")
        self.assertEqual((branch["sid"], branch["archived"], branch["native"]), (fork, 1, 1))
        self.assertEqual(self.call("backup")["count"], 2)
        self.assertEqual(self.call("sync")["changed"], 0)

        # A local restore must not bring the old child IDs back, even
        # after the state database is gone.
        state.unlink()
        self.assertEqual(self.call("restore", old["path"])["count"], 2)
        self.assertEqual({r["sid"] for r in self.call("list")}, {SID, fork})

    def test_codex_internal_rollout_sources(self):
        ids = [str(i) * 8 + SID[8:] for i in range(2, 7)]
        for sid, meta in zip(ids, [
                {"thread_source": "subagent", "forked_from_id": SID},
                {"thread_source": "guardian_review"},
                {"source": {"subagent": {"thread_spawn": {"parent_thread_id": SID}}}},
                {"source": {"subagent": {"other": "guardian"}}},
                {"source": "cli"}]):
            # A child can share session_id with the parent and lack id.
            if sid != ids[2]:
                meta["id"] = sid
            self.write(self.codex.with_name(f"rollout-{sid}.jsonl"), [
                {"type": "session_meta", "payload": dict(meta, session_id=SID)},
                {"type": "event_msg", "payload": {"type": "user_message", "message": "修复测试"}}])
        # Older state databases have only the serialized source field.
        with closing(sqlite3.connect(self.root / ".codex/state_4.sqlite")) as db, db:
            db.execute("CREATE TABLE threads (id TEXT, source TEXT)")
            db.execute("INSERT INTO threads VALUES (?,?)",
                       (ids[-1], json.dumps({"subagent": {"other": "guardian"}})))
        part = "eeeeeeee-1234-1234-1234-123456789abc"
        self.write(self.codex.with_name(f"rollout-{ids[0]}_{part}.jsonl"), [
            {"type": "session_meta", "payload": {"id": ids[0]}},
            {"type": "event_msg", "payload": {"type": "user_message", "message": "page"}}])
        # Simulate a pre-fix backup restored into a fresh library.
        old = self.root / "old.gz"
        with gzip.open(old, "wt") as out:
            json.dump({"format": "herdrel-history-v1", "sessions": [
                dict(agent="codex", sid=sid, cwd="", title="page", alias="", archived=0,
                     updated=1, body=[["user", "old"]]) for sid in [*ids, part]]}, out)
        self.assertEqual(self.call("restore", str(old))["count"], 0)
        self.assertFalse(self.call("list"))
        self.assertFalse(self.call("sync")["warnings"])
        self.assertEqual([r["sid"] for r in self.call("list")], [SID])
        self.assertEqual(self.call("get", "codex:" + SID)[0][1], "修复测试")

    def test_codex_question_options(self):
        uid, tool = "codex:" + SID, "request_user_input_async"

        def ask(call, *questions):
            return {"type": "response_item", "payload": {
                "type": "function_call", "name": tool, "call_id": call,
                "arguments": json.dumps({"questions": questions})}}

        def reply(call, index, title, answer="free text", name=tool):
            return dict(questionItemId=json.dumps([name, call, index]), question=title, answer=answer)

        def envelope(*items):
            return ("<send_user_message_question_reply>\n" + json.dumps(items) +
                    "\n</send_user_message_question_reply>")

        def message(content, role="user"):
            return {"type": "response_item", "payload": {
                "type": "message", "role": role, "content": content}}

        one, two = reply("abc", 0, "选哪个？", "蓝"), reply("abc", 1, "Next?")
        questions = [dict(title="选哪个？", options=["红", "蓝"]),
                     dict(title="Next?", options=["Keep", "Replace"])]
        call = ask("abc", *questions)
        self.write(self.codex, [
            {"type": "session_meta", "payload": {"id": SID}}, call,
            # A duplicate after the retained prefix must not make the real call ambiguous.
            call])
        part = "bbbbbbbb-1234-1234-1234-123456789abc"
        page = self.write(self.codex.with_name(f"rollout-{SID}_{part}.jsonl"), [
            {"type": "session_meta", "payload": {"id": SID,
             "history_base": {"thread_id": SID, "end_ordinal_exclusive": 2}}},
            message(envelope(one, two)),
            message(envelope(one), "assistant"), message("Example " + envelope(two)),
            message(envelope(reply("abc", 0, "Different"), reply("abc", -1, "Next?"),
                             reply("abc", 2, "Next?"), reply("abc", True, "Next?"),
                             reply("abc", 1, "Next?", name="other_tool"))),
            ask("ambiguous", *questions), ask("ambiguous", *questions),
            message(envelope(reply("ambiguous", 1, "Next?"))),
            ask("invalid", dict(title="Next?", options=[None])),
            message(envelope(reply("invalid", 0, "Next?"))),
            message(envelope(one, {})), message(envelope(dict(one, questionItemId="bad")))])
        self.call("sync")
        original = self.call("get", uid)
        expected = [[item["questionItemId"], item["question"], q["options"]]
                    for item, q in zip((one, two), questions)]
        self.assertEqual(self.call("question-options", uid), expected)
        self.assertEqual(self.call("get", uid), original)
        self.assertNotIn("Replace", str(original))
        self.assertEqual(self.call("question-options", "claude:missing"), [])
        self.write(self.codex, [{"type": "session_meta", "payload": {"id": SID}},
                                dict(call, payload=dict(call["payload"], arguments="{"))])
        self.assertEqual(self.call("question-options", uid), [])
        self.codex.unlink()
        self.assertTrue(page.exists())
        self.assertEqual(self.call("question-options", uid), [])

    @unittest.skipUnless(shutil.which("zstd"), "zstd CLI needed to create fixture")
    def test_codex_question_options_compressed_archive(self):
        tool = "request_user_input_async"
        key = json.dumps([tool, "q", 0])
        reply = json.dumps([dict(questionItemId=key, question="Choose", answer="Yes")])
        path = self.write(".codex/archived_sessions/" + self.codex.name, [
            {"type": "session_meta", "payload": {"id": SID}},
            {"type": "response_item", "payload": {"type": "function_call", "name": tool,
             "call_id": "q", "arguments": json.dumps({"questions": [
                 {"title": "Choose", "options": ["Yes", "No"]}]})}},
            {"type": "event_msg", "payload": {"type": "user_message",
             "message": f"<send_user_message_question_reply>{reply}</send_user_message_question_reply>"}}])
        self.codex.unlink()
        subprocess.run(["zstd", "-q", str(path)], check=True)
        path.unlink()
        self.call("sync")
        self.assertEqual(self.call("question-options", "codex:" + SID),
                         [[key, "Choose", ["Yes", "No"]]])
        Path(str(path) + ".zst").write_bytes(b"corrupt")
        self.assertEqual(self.call("question-options", "codex:" + SID), [])

    def test_codex_protocol(self):
        self.call("sync")
        cli = self.root / "codex"
        cli.write_text("""#!/usr/bin/env python3
import json, sys
from pathlib import Path
rollout = Path("rollout.jsonl")
for line in sys.stdin:
    r = json.loads(line)
    if r['method'] == 'initialized':
        continue
    result = {}
    if r['method'] == 'thread/start':
        assert r['params']['ephemeral'] is False
        result = {'thread':{'id': '11111111-2222-3333-4444-555555555555', 'path': str(rollout.absolute())}}
    elif r['method'] == 'thread/inject_items':
        items = r['params']['items']
        assert [v['role'] for v in items] == ['user','assistant']
        assert [v['content'][0]['type'] for v in items] == ['input_text','output_text']
        assert r['params']['threadId'] == '11111111-2222-3333-4444-555555555555'
        with rollout.open('w') as output:
            for msg in items:
                print(json.dumps({'type':'response_item','payload':msg}), file=output)
    else:
        assert r['method'] == 'initialize'
    print(json.dumps({'id':r['id'], 'result':result}), flush=True)
""")
        cli.chmod(0o700)
        def migrate():
            return self.call("migrate", "codex:" + SID, "codex", str(self.root), str(cli))

        expected = {"args": ["resume", "11111111-2222-3333-4444-555555555555"]}
        self.assertEqual(migrate(), expected)
        script = cli.read_text()
        # The app server has confirmed and persisted all items, but does not
        # exit after EOF. Never submit the same history as a second prompt.
        cli.write_text(script + "import time\ntime.sleep(60)\n")
        self.assertEqual(migrate(), expected)
        for bad in [script.replace("for msg in items:", "for msg in items[:-1]:"),
                    script.replace("str(rollout.absolute())", "None"),
                    script.replace("for msg in items:", """print(json.dumps(
                {"type":"session_meta","payload":{"id":"another-thread"}}), file=output)
            for msg in items:""")]:
            cli.write_text(bad)
            with self.assertRaises(subprocess.CalledProcessError) as exc:
                migrate()
            self.assertIn("UnverifiedImport", exc.exception.stderr)
            self.assertNotIn("修复测试", exc.exception.stderr)
            self.assertNotIn("task", exc.exception.stdout)

    def test_restore(self):
        self.call("sync")
        uid = "codex:" + SID
        original = self.codex.read_bytes()
        self.call("alias", "新标题", uid)
        self.call("archived", 1, uid)
        snap = Path(self.call("backup")["path"])
        self.assertEqual(snap.stat().st_mode & 0o077, 0)
        self.assertEqual(self.codex.read_bytes(), original)
        self.call("alias", "other", uid)
        self.call("archived", 0, uid)
        self.assertTrue(Path(self.call("restore", str(snap))["previous"]).is_file())
        row = self.call("list", "新标题")[0]
        self.assertEqual((row["native"], row["archived"]), (1, 1))
        self.codex.unlink()
        (self.root / ".local/share/herdrel-home/history.sqlite3").unlink()
        self.call("restore", str(snap))
        self.assertEqual(self.call("list", "验证")[0]["native"], 0)
        self.assertEqual(self.call("get", uid)[0][1], "修复测试")
        with gzip.open(snap, "rt") as source:
            broken = json.load(source)
        broken["sessions"][0]["alias"] = "should roll back"
        broken["sessions"].append({"agent": "invalid"})
        with gzip.open(self.root / "bad.gz", "wt") as out:
            json.dump(broken, out)
        with self.assertRaises(subprocess.CalledProcessError):
            self.call("restore", str(self.root / "bad.gz"))
        self.assertEqual(self.call("list")[0]["alias"], "新标题")


if __name__ == "__main__":
    unittest.main()
