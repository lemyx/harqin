# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise Desktop deletion only against a test-owned server and disposable data."""
import json
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import harqin_desktop as desktop
import harqin_history as history
import harqin_sessions as sessions

SID = "12345678-1234-1234-1234-123456789abc"
UID = "agy-desktop:" + SID


@unittest.skipUnless(sys.platform.startswith("linux"), "Linux Desktop service")
class Desktop(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        for module, key, value in ((history, "HOME", home), (sessions, "HOME", home),
                                   (history, "ROOT", home / "data")):
            change = patch.object(module, key, value)
            change.start()
            self.addCleanup(change.stop)
        self.root = home / ".gemini/antigravity"
        self.folder = self.root / "brain" / SID
        self.log = self.folder / ".system_generated/logs/transcript.jsonl"
        self.log.parent.mkdir(parents=True)
        self.log.write_text('{"type":"USER_INPUT","content":"test"}\n')
        self.meta = self.root / "conversations" / (SID + ".db")
        self.meta.parent.mkdir()
        with sqlite3.connect(self.meta) as db:
            db.execute("CREATE TABLE trajectory_meta(cascade_id TEXT)")
            db.execute("INSERT INTO trajectory_meta VALUES(?)", (SID,))
        db.close()
        self.lock = self.root / "presence" / (SID + ".lock")
        self.lock.parent.mkdir()
        self.lock.touch()
        self.db = history.connect()
        self.addCleanup(self.db.close)
        history.sync(self.db)
        history.run(self.db, "archived", [1, UID])
        history.run(self.db, "project-assign", [UID, "inbox"])
        self.calls = []
        self.case = ""

    def serve(self):
        test = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                method = self.path.split("/")[-1]
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if (self.path != "/product.v1.ConversationService/" + method
                        or self.headers["x-antigravity-csrf-token"] != "test-token"
                        or body != {"conversationId": SID}):
                    self.send_error(400)
                    return
                test.calls.append(method)
                status, data = 200, {}
                if method == "GetConversation":
                    if "DeleteConversation" in test.calls and test.case != "still-listed":
                        status, data = 404, {"code": "not_found"}
                    else:
                        data = {"id": "different" if test.case == "wrong" else SID,
                                "state": {"runState": test.case or "RUN_STATE_IDLE"}}
                        if test.case in ("failure", "remain", "still-listed", "changed"):
                            data["state"]["runState"] = "RUN_STATE_IDLE"
                        if test.case == "changed":
                            test.log.write_text("changed")
                elif method == "DeleteConversation":
                    if test.case == "failure":
                        status, data = 403, {"message": "private"}
                    else:
                        test.meta.unlink()
                        test.lock.unlink()
                        if test.case != "remain":
                            shutil.rmtree(test.folder)
                else:
                    status = 400
                self.send_response(status)
                self.end_headers()
                self.wfile.write(json.dumps(data).encode())

            def log_message(self, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        thread = threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        endpoint = (Path("/proc/self"), server.server_port, "test-token")
        mock = patch.object(desktop, "discover", return_value=endpoint)
        mock.start()
        self.addCleanup(mock.stop)

    def attempt(self, status):
        result, = history.delete_many(self.db, [UID, UID], "desktop-files")
        self.assertEqual(result["status"], status, result)
        for table in ("sessions", "session_projects"):
            row = self.db.execute(f"SELECT uid FROM {table} WHERE uid=?", (UID,)).fetchone()
            self.assertEqual(row is None, status == "deleted")
        self.assertNotIn("private", result["reason"])
        return result["reason"]

    def test_archived_delete(self):
        self.serve()
        self.attempt("deleted")
        self.assertEqual(self.calls, ["GetConversation", "DeleteConversation", "GetConversation"])
        history.sync(self.db)
        self.assertNotIn(UID, [r["uid"] for r in history.listing(self.db)])

    def test_private_hub_discovery(self):
        proc = self.root / "proc"
        daemon = self.root / "daemon"
        daemon.mkdir(mode=0o700)
        binary = self.root / "language_server"
        binary.touch()
        for pid in (1, 2, 3):
            port = 1000 + pid
            file = daemon / f"hub_{port}.json"
            file.write_text(json.dumps(dict(pid=pid, httpPort=port, csrfToken="dummy")))
            file.chmod(0o600)
        with patch.object(desktop, "PROC", proc):
            for pid in ("1", "2"):
                (proc / pid).mkdir(parents=True)
                (proc / pid / "exe").symlink_to(binary)
            with self.assertRaisesRegex(ValueError, "Multiple"):
                desktop.discover(self.root)
            (daemon / "hub_1002.json").chmod(0o644)
            self.assertEqual(desktop.discover(self.root), (proc / "1", 1001, "dummy"))
            daemon.chmod(0o755)
            with self.assertRaisesRegex(ValueError, "Unsafe"):
                desktop.discover(self.root)

    def test_no_warning(self):
        self.serve()
        result, = history.delete_many(self.db, [UID])
        self.assertEqual(result["status"], "skipped")
        self.assertFalse(self.calls)

    def test_wrong_listener(self):
        self.serve()
        with patch.object(desktop, "owns_connection", return_value=False):
            self.attempt("skipped")
        self.assertFalse(self.calls)

    def test_cli_collision_and_unsafe_path(self):
        self.serve()
        cli = self.root.parent / "antigravity-cli/conversations" / self.meta.name
        cli.parent.mkdir(parents=True)
        cli.touch()
        self.attempt("skipped")
        cli.unlink()
        other = self.root / "other"
        self.folder.rename(other)
        self.folder.symlink_to(other)
        self.attempt("skipped")
        self.assertFalse(self.calls)

    def test_offline(self):
        self.assertIn("Open Antigravity Desktop", self.attempt("skipped"))
        self.assertTrue(self.log.exists())

    def test_reject_before_delete(self):
        self.serve()
        for self.case in ("wrong", "RUN_STATE_RUNNING", "RUN_STATE_CANCELLING", "unknown", "changed"):
            self.attempt("skipped")
        self.assertNotIn("DeleteConversation", self.calls)
        self.assertTrue(self.meta.exists())

    def test_unsafe_target(self):
        import fcntl
        self.serve()
        with self.lock.open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.attempt("skipped")
        with sqlite3.connect(self.meta) as db:
            db.execute("UPDATE trajectory_meta SET cascade_id='wrong'")
        db.close()
        self.attempt("skipped")
        self.assertFalse(self.calls)

    def test_rpc_failure(self):
        self.serve()
        self.case = "failure"
        self.attempt("failed")
        self.assertTrue(self.meta.exists())
        self.assertEqual(self.calls.count("DeleteConversation"), 1)

    def test_still_listed(self):
        self.serve()
        self.case = "still-listed"
        self.attempt("failed")

    def test_remaining_transcript(self):
        self.serve()
        self.case = "remain"
        self.attempt("failed")
        self.assertTrue(self.log.exists())
