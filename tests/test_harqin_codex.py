# SPDX-License-Identifier: GPL-3.0-or-later
"""Check sanitized classifications against synthetic Codex JSONL."""
import io
import json
import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import harqin_codex as codex


class Diagnostics(unittest.TestCase):
    def test_fatal_errors_beat_transient_keywords(self):
        for message, category in [
            ("unexpected status 401: token expired", "auth"),
            ("403 Forbidden: timeout", "forbidden"),
            ("429 rate limit: insufficient_quota", "quota"),
            ("You've hit your usage limit", "quota"),
            ("sandbox startup timeout", "sandbox"),
            ("HTTP 502", "server"), ("503", "server"), ("504", "server"),
            ("stream disconnected before completion", "network"),
            ("request timed out", "network"), ("unexpected error", "unknown")
        ]:
            self.assertEqual(codex.classify(message).category, category, message)

    def test_retry_after(self):
        for text, delay in [("HTTP 429 Retry-After: 65", 65),
                            ("rate_limit try again in 1.5 minutes", 90),
                            ("429 try again in 2100ms", 3)]:
            self.assertEqual(codex.classify(text), codex.Failure("rate", delay))

    def test_routing_failure_distinguishes_model_list_warning_from_terminal_403(self):
        events = io.BytesIO(b'{"type":"turn.failed","error":{"message":"workspace routing discovery failed"}}')
        stderr = io.BytesIO(b"ERROR manager: failed to refresh available models: unexpected status 403 Forbidden")
        self.assertEqual(codex.failure(events, io.BytesIO()).category, "routing")
        reason = codex.failure(events, stderr)
        self.assertIn(reason.category, codex.TRANSIENT)
        self.assertIn("403", reason.message)
        self.assertNotIn(codex.classify("workspace routing discovery failed: 403").category, codex.TRANSIENT)

    def test_use_terminal_error_only(self):
        events = io.BytesIO()
        events.write(b"x" * 80000 + b'\n{"type":"item.completed","text":"timeout"}\n')
        stderr = io.BytesIO(b"ERROR manager: failed to refresh available models: request timed out")
        self.assertEqual(codex.failure(events, stderr).category, "unknown")
        events.write(b'{"type":"error","message":"stream disconnected"}\n')
        events.write(json.dumps(dict(type="turn.failed", error=dict(message="403 Forbidden"))).encode())
        self.assertEqual(codex.failure(events, stderr).category, "forbidden")
        self.assertEqual(codex.failure(io.BytesIO(), io.BytesIO(b"ERROR: not logged in")).category, "auth")
