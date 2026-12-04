"""bin/vsh against a real varda binary (VSH_TEST_VARDA=/path/to/varda; skipped otherwise).

- every [secrets] entry vsh accepts renders into a block varda loads (a bad entry in the managed
  block would stop every varda session);
- `vsh <mode> --id N` secret edits survive varda's dispatch for a task with a repo DEFINITION.

    VSH_TEST_VARDA=~/src/varda/target/release/varda uv run --python 3.12 python -m unittest discover -s tests -v

No secret is resolved: varda resolves lazily, and no box is launched (msb is not on the PATH).
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tomllib
import unittest
from pathlib import Path

import test_vsh
from test_vsh import FIELDPULSE

VARDA = os.environ.get("VSH_TEST_VARDA", "")

# (entry as TOML, whether varda must refuse it). vsh may be stricter than varda (names, `command`),
# never looser: what vsh accepts must load in varda.
CORPUS = [
    ('fnox = "F"\nhosts = ["a.example.com"]', False),
    ('fnox = "F"\nhosts = ["a.example.com:8443", "10.0.0.1", "b.example.com."]\nheader = "x-api-key"', False),
    ('fnox = "F"\nhosts = ["a.example.com"]\nheader = "Authorization: Token"\npaths = ["/v1/", "/api"]', False),
    ('fnox = "F"\nhosts = ["api.github.com"]\nmode = "mitm"\nplaceholder_prefix = "github_pat_"', False),
    ('fnox = "F"\nhosts = ["a.example.com"]\nmode = "reverse"\nplaceholder_prefix = "gh_"', True),
    ('fnox = "F"\nhosts = ["a.example.com"]\nheader = 5', True),
    ('fnox = "F"\nhosts = ["a.example.com"]\npaths = "/v1/"', True),
    ('fnox = "F"\nhosts = ["a.example.com"]\nheader = "x api"', True),
    ('fnox = "F"\nhosts = ["a.example.com"]\nheader = "\\u001fx-api-key"', True),
    ('fnox = "F"\nhosts = ["https://a.example.com"]', True),
    ('fnox = "F"\nhosts = ["*.example.com"]', True),
    ('fnox = "F"\nhosts = ["a.example.com:0"]', True),
    ('fnox = "F"\nhosts = ["a.example.com"]\npaths = ["/a/../b"]', True),
    ('fnox = "F"\nhosts = ["a.example.com"]\npaths = ["v1"]', True),
    ('fnox = "-F"\nhosts = ["a.example.com"]', True),
    ('fnox = "F"\nhosts = []', True),
]

HEAD = '[defaults]\ntimeout_seconds = 600\noperations_dir = "{ops}"\n\n[[routes]]\nglob = "**"\nagents = ["vsh"]\n\n'


@unittest.skipUnless(VARDA and Path(VARDA).is_file(), "set VSH_TEST_VARDA to a varda binary")
class VardaTest(test_vsh.VshTest):
    def varda(self, *args: str, cwd: Path | None = None, path: str | None = None) -> subprocess.CompletedProcess:
        env = os.environ | {"VARDA_HOME": str(self.home / ".varda"), "VARDA_CONFIG": str(self.varda_config)}
        if path is not None:
            env["PATH"] = path
        return subprocess.run([VARDA, *args], cwd=cwd or self.repo, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=60)

    def fresh_config(self) -> None:
        self.varda_config.write_text(HEAD.format(ops=self.home / ".varda" / "operations"))

    def test_what_vsh_accepts_varda_loads(self) -> None:
        for entry, varda_refuses in CORPUS:
            with self.subTest(entry=entry):
                conf = tomllib.loads(f"[secrets.S]\n{entry}\n")
                try:
                    self.load().project_secrets(conf, "t.toml")
                    vsh_accepts = True
                except SystemExit:
                    vsh_accepts = False
                # varda on the raw entry, as a sandbox secret
                self.varda_config.write_text(HEAD.format(ops=self.home / ".varda" / "operations")
                                             + f'[sandboxes.x]\nprimitive = "microsandbox"\n[sandboxes.x.secrets.S]\n{entry}\n')
                raw = self.varda("config", "show", "--resolved")
                self.assertEqual(raw.returncode != 0, varda_refuses, raw.stderr[-300:])
                self.assertEqual(vsh_accepts, not varda_refuses)
                if vsh_accepts:  # and the block vsh renders from it
                    self.project("p", f"[secrets.S]\n{entry}\n")
                    self.fresh_config()
                    self.load().render()
                    shown = self.varda("config", "show", "--resolved")
                    self.assertEqual(shown.returncode, 0, shown.stderr[-300:])

    def make_task(self) -> tuple[Path, Path]:
        """Task 1 in a repo with .varda/tasks, created by varda in vsh-dev with FIELDPULSE."""
        self.project("fieldpulse-etl", FIELDPULSE)
        self.fresh_config()
        self.load().render()
        (self.repo / ".varda" / "tasks").mkdir(parents=True)
        add = self.varda("task", "add", "--sandbox", "vsh-dev", "--secret", "FIELDPULSE", "--agent", "vsh",
                         "--interactive", "--project", str(self.repo), "t")
        self.assertEqual(add.returncode, 0, add.stderr)
        state = Path(self.varda("task", "resolve", "1").stdout.strip())
        definition = next((self.repo / ".varda" / "tasks").glob("1-*.md"))
        self.assertIn("- FIELDPULSE", definition.read_text())
        return state, definition

    def resume(self) -> str:
        """varda's dispatch (definition sync, catalog check); no msb on the PATH, so no box."""
        out = self.varda("task", "resume", "--fresh", "1", path="/usr/bin:/bin")
        return out.stdout + out.stderr

    def move(self, sandbox: str, edit) -> str:
        moved = self.varda("task", "set-sandbox", sandbox, "1")
        self.assertEqual(moved.returncode, 0, moved.stderr)
        state = Path(self.varda("task", "resolve", "1").stdout.strip())
        chosen = ["FIELDPULSE"] if sandbox == "vsh-dev" else []
        edit(state, "secrets", chosen, [] if chosen else ["FIELDPULSE"])
        return self.resume()

    def test_state_only_edit_is_reverted_by_dispatch(self) -> None:
        """The bug the write-through fixes: varda re-reads bounds from the definition."""
        self.make_task()
        out = self.move("vsh-infra", self.load().edit_task_list)
        self.assertIn("not configured in its effective catalog", out)

    def test_written_through_edit_survives_dispatch(self) -> None:
        state, definition = self.make_task()
        vsh = self.load()
        out = self.move("vsh-infra", vsh.edit_task_bounds)
        self.assertNotIn("not configured in its effective catalog", out)
        self.assertNotIn("FIELDPULSE", definition.read_text())
        self.assertNotIn("FIELDPULSE", Path(self.varda("task", "resolve", "1").stdout.strip()).read_text())
        out = self.move("vsh-dev", vsh.edit_task_bounds)
        self.assertNotIn("not configured in its effective catalog", out)
        self.assertIn("- FIELDPULSE", definition.read_text())
        self.assertIn("- FIELDPULSE", Path(self.varda("task", "resolve", "1").stdout.strip()).read_text())


# The VshTest cases run in test_vsh already.
for _name in [n for n in dir(test_vsh.VshTest) if n.startswith("test_")]:
    setattr(VardaTest, _name, None)

if __name__ == "__main__":
    unittest.main()
