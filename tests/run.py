# SPDX-License-Identifier: GPL-3.0-or-later
"""Run Harqin checks in a disposable home with installed Emacs dependencies."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
ELPA = Path(os.environ.get("EMACS_PACKAGE_DIR", "~/.emacs.d/elpa")).expanduser().resolve()


def main():
    gui = "--gui" in sys.argv
    with TemporaryDirectory(prefix="harqin-test-") as home:
        work = Path(home) / "harqin"
        work.mkdir()
        for source in ROOT.glob("harqin*.el"):
            shutil.copy2(source, work)
        for name in ("scripts", "icons", "tests"):
            shutil.copytree(ROOT / name, work / name, ignore=shutil.ignore_patterns("__pycache__"))
        env = dict(os.environ, EMACS_PACKAGE_DIR=str(ELPA), HOME=home,
                   XDG_DATA_HOME=home + "/data", XDG_CACHE_HOME=home + "/cache",
                   XDG_CONFIG_HOME=home + "/config", CODEX_HOME=home + "/.codex",
                   CLAUDE_CONFIG_DIR=home + "/.claude")
        # package-initialize can prepend an installed Harqin ahead of -L .
        # Use ELPA only for dependencies in all three Emacs processes.
        emacs = [env.get("EMACS", "emacs"), "-Q", "--eval",
                 "(progn (require 'package) (setq package-load-list '((harqin nil) all)))"]

        def run(command):
            subprocess.run(command, cwd=work, env=env, check=True)

        if not gui:
            run([sys.executable, "-B", "-m", "unittest", "discover", "-s", "tests"])
            run(emacs + ["--batch", "-L", ".", "--eval",
                         """(progn (require 'package)
                         (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")
                               byte-compile-error-on-warn t)
                         (package-initialize))""",
                         "-f", "batch-byte-compile", *sorted(p.name for p in work.glob("*.el"))])
            run(emacs + ["--batch", "-L", ".", "-l", "tests/package-smoke.el",
                         "-f", "ert-run-tests-batch-and-exit"])
        run(emacs + (["--geometry", "140x40"] if gui else ["--batch"]) +
            ["-L", ".", "-l", "tests/harqin-input-tests.el", "-l", "tests/harqin-home-tests.el"] +
            (["-l", "tests/run-gui.el"] if gui else ["-f", "ert-run-tests-batch-and-exit"]))


if __name__ == "__main__":
    main()
