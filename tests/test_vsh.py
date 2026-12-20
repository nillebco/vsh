"""bin/vsh: project [secrets] -> the managed varda block and the session's task selection.

Runs a temporary installed copy (profile, projects/, fnox.toml) against a temporary varda config,
with fake varda, gcp-broker and pass-cli-pat-login on PATH. No real secret is read.

    uv run --python 3.12 python -m unittest discover -s tests -v
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import tomllib
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

FIELDPULSE = """
egress = ["api.qvinci.com"]
[secrets.FIELDPULSE]
fnox = "FIELDPULSE_API_KEY"
hosts = ["fp.example.com"]
header = "x-api-key"
[env]
LOG_LEVEL = "debug"
"""

NPM_TOKEN = """
[secrets.NODE_AUTH_TOKEN]
fnox = "GITHUB_PACKAGES_TOKEN"
hosts = ["npm.pkg.github.com"]
mode = "mitm"
npm = true
"""

FAKE_VARDA = """#!/bin/sh
# records each call: argv and the session env vsh exported
log="$VSH_TEST_LOG"
{ printf 'ARGV'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\\n'
  printf 'ENV VSH_SECRETS=%s VSH_PASS_SESSION_DIR=%s VSH_ENV_FILE=%s\\n' "${VSH_SECRETS:-}" "${VSH_PASS_SESSION_DIR:-}" "${VSH_ENV_FILE:+set}"
  if [ -n "${VSH_ENV_FILE:-}" ]; then printf 'ENVFILE '; tr '\\n' ' ' < "$VSH_ENV_FILE"; printf '\\n'; fi
} >> "$log"
case "$1 $2" in
  "task resolve") printf '%s\\n' "$VSH_TEST_TASK" ;;
  "import claude") printf 'imported claude session %s into task #7 %s\\n' "$3" "$VSH_TEST_TASK" ;;
esac
exit 0
"""

FAKE_BROKER = """#!/usr/bin/env python3
import socket, sys, time
if sys.argv[1] != "serve":  # status, policy...
    sys.exit(0)
port = int(sys.argv[sys.argv.index("--port") + 1])
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port)); s.listen(5)
time.sleep(60)
"""

FAKE_PAT_LOGIN = """#!/bin/sh
echo "pat-login $1" >> "$VSH_TEST_LOG"
printf '/fake/session/%s\\n' "$1"
"""


def write_exe(path: Path, text: str) -> None:
    path.write_text(text)
    path.chmod(0o755)


class VshTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="vsh-test-")).resolve()
        self.share = self.tmp / "share"
        shutil.copytree(REPO / "bin", self.share / "bin")
        shutil.copytree(REPO / "varda", self.share / "varda")
        shutil.copytree(REPO / "box", self.share / "box")
        profile = (REPO / "profile.env").read_text().replace("PASS_SCOPE=\n", "PASS_SCOPE=adc\n")
        (self.share / "profile.env").write_text(profile)
        (self.share / "projects").mkdir()
        (self.share / "fnox.toml").write_text('[secrets]\nFIELDPULSE_API_KEY = { default = "not-a-real-key" }\n')
        self.home = self.tmp / "home"
        (self.home / ".varda").mkdir(parents=True)
        self.varda_config = self.home / ".varda" / "config.toml"
        self.varda_config.write_text('[defaults]\ntimeout_seconds = 600\n\n[[routes]]\nglob = "**"\nagents = ["vsh"]\n')
        self.bin = self.tmp / "fakebin"
        self.bin.mkdir()
        write_exe(self.bin / "varda", FAKE_VARDA)
        write_exe(self.bin / "gcp-broker", FAKE_BROKER)
        write_exe(self.bin / "pass-cli-pat-login", FAKE_PAT_LOGIN)
        self.log = self.tmp / "calls.log"
        self.log.touch()
        self.repo = self.tmp / "fieldpulse-etl"
        self.repo.mkdir()
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        self.saved_env = dict(os.environ)
        os.environ.update(HOME=str(self.home), VARDA_CONFIG=str(self.varda_config), VSH_TEST_LOG=str(self.log),
                          PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}")
        for key in ("VSH_SECRETS", "VSH_PASS_SESSION_DIR", "VSH_ENV_FILE", "VARDA_HOME", "VSH_EGRESS",
                    "VSH_AGENT", "VSH_MODE", "AZURE_CONFIG_DIR"):
            os.environ.pop(key, None)

    def tearDown(self) -> None:
        os.environ.clear()
        os.environ.update(self.saved_env)
        shutil.rmtree(self.tmp, ignore_errors=True)

    def project(self, name: str, text: str) -> None:
        (self.share / "projects" / f"{name}.toml").write_text(textwrap.dedent(text))

    def load(self):
        """A fresh bin/vsh module from the temporary installed copy (it reads HOME and profile at import)."""
        loader = importlib.machinery.SourceFileLoader(f"vsh_{id(self)}_{len(os.listdir(self.tmp))}", str(self.share / "bin" / "vsh"))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        module = importlib.util.module_from_spec(spec)
        loader.exec_module(module)
        return module

    # ------------------------------------------------------------ catalog

    def test_pass_session_dir_scopes_fnox_without_pass_scope(self) -> None:
        """No PASS_SCOPE: PASS_SESSION_DIR (an existing work-account session) scopes fnox, like [env]."""
        profile = (self.share / "profile.env").read_text().replace("PASS_SCOPE=adc\n", "PASS_SCOPE=\n")
        (self.share / "profile.env").write_text(profile + "PASS_SESSION_DIR=~/.config/proton-pass-work\n")
        self.project("fieldpulse-etl", FIELDPULSE)
        vsh = self.load()
        conf = tomllib.loads(vsh.build_config())
        self.assertEqual(conf["sandboxes"]["vsh-dev"]["secrets_scope"]["env"],
                         {"PROTON_PASS_SESSION_DIR": "${env:VSH_PASS_SESSION_DIR}"})
        vsh.pass_session()
        self.assertEqual(os.environ["VSH_PASS_SESSION_DIR"], str(self.home / ".config" / "proton-pass-work"))
        self.assertNotIn("pat-login", self.log.read_text())  # no PAT login without PASS_SCOPE

    def test_pass_scope_wins_over_pass_session_dir(self) -> None:
        profile = (self.share / "profile.env").read_text()
        (self.share / "profile.env").write_text(profile + "PASS_SESSION_DIR=~/.config/proton-pass-work\n")
        vsh = self.load()
        vsh.pass_session()
        self.assertEqual(os.environ["VSH_PASS_SESSION_DIR"], "/fake/session/adc")
        self.assertIn("pat-login adc", self.log.read_text())

    def test_no_pass_settings_leave_fnox_on_its_own_login(self) -> None:
        profile = (self.share / "profile.env").read_text().replace("PASS_SCOPE=adc\n", "PASS_SCOPE=\n")
        (self.share / "profile.env").write_text(profile)
        self.project("fieldpulse-etl", FIELDPULSE)
        vsh = self.load()
        conf = tomllib.loads(vsh.build_config())
        self.assertNotIn("env", conf["sandboxes"]["vsh-dev"]["secrets_scope"])
        vsh.pass_session()
        self.assertNotIn("VSH_PASS_SESSION_DIR", os.environ)


    def test_render_writes_sandbox_secrets_and_scope(self) -> None:
        self.project("fieldpulse-etl", FIELDPULSE)
        self.project("other", '[secrets.GH]\nfnox = "GITHUB_PAT"\nhosts = ["api.github.com", "github.com"]\n'
                              'mode = "mitm"\nplaceholder_prefix = "github_pat_"\nmodes = ["dev", "infra"]\n')
        vsh = self.load()
        text = vsh.build_config()
        conf = tomllib.loads(text)
        dev = conf["sandboxes"]["vsh-dev"]
        self.assertEqual(dev["secrets"]["FIELDPULSE"],
                         {"fnox": "FIELDPULSE_API_KEY", "hosts": ["fp.example.com"], "header": "x-api-key"})
        self.assertEqual(dev["secrets"]["GH"]["mode"], "mitm")
        self.assertNotIn("modes", dev["secrets"]["GH"])
        self.assertEqual(dev["secrets_scope"]["fnox_config"], str(self.share / "fnox.toml"))
        self.assertEqual(dev["secrets_scope"]["env"], {"PROTON_PASS_SESSION_DIR": "${env:VSH_PASS_SESSION_DIR}"})
        infra = conf["sandboxes"]["vsh-infra"]
        self.assertEqual(list(infra["secrets"]), ["GH"])  # FIELDPULSE defaults to the dev box only
        self.assertNotIn("secrets", conf["sandboxes"]["vsh-office"])
        self.assertNotIn("secrets_scope", conf["sandboxes"]["vsh-office"])
        vsh.render(text)
        self.assertTrue(vsh.rendered_current(text))
        self.assertIn("[sandboxes.vsh-dev.secrets.FIELDPULSE]", self.varda_config.read_text())

    def test_profile_secrets_render_without_vsh_keys(self) -> None:
        (self.share / "secrets.toml").write_text(NPM_TOKEN)
        self.project("fieldpulse-etl", FIELDPULSE)
        dev = tomllib.loads(self.load().build_config())["sandboxes"]["vsh-dev"]
        self.assertEqual(dev["secrets"]["NODE_AUTH_TOKEN"],
                         {"fnox": "GITHUB_PACKAGES_TOKEN", "hosts": ["npm.pkg.github.com"], "mode": "mitm"})
        self.assertIn("FIELDPULSE", dev["secrets"])

    def test_profile_and_project_one_name_one_definition(self) -> None:
        (self.share / "secrets.toml").write_text(NPM_TOKEN)
        self.project("a", NPM_TOKEN.replace("npm.pkg.github.com", "registry.example.com"))
        with self.assertRaises(SystemExit):
            self.load().build_config()
        self.project("a", NPM_TOKEN)
        self.load().build_config()

    def test_no_secrets_no_block_and_no_manifest_needed(self) -> None:
        (self.share / "fnox.toml").unlink()
        self.project("plain", 'egress = ["a.example.com"]\n[env]\nX = "1"\n')
        text = self.load().build_config()
        self.assertNotIn("secrets_scope", text)
        self.assertNotIn(".secrets.", text)

    def test_secrets_need_the_forks_manifest(self) -> None:
        (self.share / "fnox.toml").unlink()
        self.project("fieldpulse-etl", FIELDPULSE)
        with self.assertRaises(SystemExit):
            self.load().build_config()

    def test_one_name_one_definition(self) -> None:
        self.project("a", FIELDPULSE)
        self.project("b", FIELDPULSE.replace("fp.example.com", "other.example.com"))
        with self.assertRaises(SystemExit):
            self.load().build_config()
        self.project("b", FIELDPULSE)  # the same definition twice is fine
        self.load().build_config()

    def test_invalid_entries_are_refused(self) -> None:
        vsh = self.load()
        bad = [
            {"secrets": {"BAD-NAME": {"fnox": "X", "hosts": ["h"]}}},
            {"secrets": {"X": {"hosts": ["h"]}}},                                   # no fnox
            {"secrets": {"X": {"fnox": "X", "hosts": []}}},                         # no hosts
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "value": "sk-live"}}},  # a value
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "command": "cat k"}}},  # not from a project
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "mode": "proxy"}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "modes": ["prod"]}}},
            # what varda refuses at config load (one such entry stops every varda session)
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "placeholder_prefix": "gh_"}}},  # reverse
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "header": 5}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "header": "x api key"}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "header": "x-api-key\r\nEvil: 1"}}},
            # Python's strip() drops U+001C-U+001F, Rust's trim() keeps them: varda refuses these
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "header": "\x1fx-api-key"}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "header": "x-api-key\x1c: Bearer"}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "paths": "/v1/"}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "paths": ["v1"]}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "paths": ["/a/../b"]}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["https://h"]}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["*.h.com"]}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h:0"]}}},
            {"secrets": {"X": {"fnox": "-X", "hosts": ["h"]}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "mode": "mitm", "placeholder_prefix": "a b"}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "modes": [1]}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "npm": True}}},                    # reverse
            {"secrets": {"X": {"fnox": "X", "hosts": ["h"], "mode": "mitm", "npm": "yes"}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["h:8443"], "mode": "mitm", "npm": True}}},
            {"secrets": {"X": {"fnox": "X", "hosts": ["10.0.0.1"], "mode": "mitm", "npm": True}}},
        ]
        for conf in bad:
            with self.subTest(conf=conf), self.assertRaises(SystemExit):
                vsh.project_secrets(conf, "t.toml")

    def test_claude_login_goes_through_the_injector(self) -> None:
        import tomllib
        vsh = self.load()
        vsh.P["CLAUDE_TOKEN_CMD"] = "mint-claude-token"
        login = tomllib.loads(vsh.claude_login_block())["agents"][vsh.NAME]["secrets"]["CLAUDE_CODE_OAUTH_TOKEN"]
        self.assertEqual(login, {"command": "mint-claude-token", "hosts": ["api.anthropic.com"], "mode": "mitm",
                                 "placeholder_prefix": "sk-ant-oat01-", "always": True})
        vsh.P["CLAUDE_TOKEN_CMD"] = ""
        self.assertEqual(vsh.claude_login_block(), "")

    def test_env_pass_value_is_refused(self) -> None:
        vsh = self.load()
        self.assertEqual(vsh.env_value("LOG_LEVEL", "debug"), "debug")
        with self.assertRaises(SystemExit):
            vsh.env_value("API_KEY", "pass://V/Item/password")

    def test_toml_value_escapes_or_refuses(self) -> None:
        vsh = self.load()
        for value in ['a"b\\c', "del\x7f nl\n tab\t nul\x00 é", ["/v1/", "x"]]:
            with self.subTest(value=value):
                rendered = vsh.toml_value(value)
                self.assertNotIn("\x7f", rendered)
                self.assertEqual(tomllib.loads(f"k = {rendered}")["k"], value)
        import datetime
        for value in [datetime.datetime(2026, 1, 1), 5, True, {"a": "b"}]:
            with self.subTest(value=value), self.assertRaises(SystemExit):
                vsh.toml_value(value)

    # ------------------------------------------------------------ task list edits

    def definition_task(self, front: str = "") -> tuple[Path, Path]:
        """A task's operations copy and its repo DEFINITION (<repo>/.varda/tasks/12-t.md)."""
        store = self.repo / ".varda" / "tasks"
        store.mkdir(parents=True)
        definition = store / "12-t.md"
        definition.write_text(f"---\nid: 12\nproject: {self.repo}\nassignee: vsh\n{front}sandbox: vsh-infra\n---\n\n# t\n")
        (store / "120-other.md").write_text(f"---\nid: 120\nproject: {self.repo}\n---\n\n# other\n")
        state = self.tmp / "12-t.md"
        state.write_text(f"---\nid: 12\nstatus: review\nproject: {self.repo}\nassignee: vsh\nsandbox: vsh-infra\n"
                         f"operator_secret_sandbox: vsh-infra\n{front}---\n\n# t\n")
        return state, definition

    def test_bounds_are_written_through_to_the_definition(self) -> None:
        vsh = self.load()
        state, definition = self.definition_task("secrets:\n- OLD\n")
        self.assertEqual(vsh.task_definition(state), definition)
        self.assertIsNone(vsh.task_definition(definition))  # the definition itself
        self.assertEqual(vsh.edit_task_bounds(state, "secrets", ["NEW"], ["OLD"]), (["NEW"], ["OLD"]))
        self.assertEqual(vsh.edit_task_bounds(state, "egress", ["a.example.com"]), (["a.example.com"], []))
        for path in (state, definition):
            text = path.read_text()
            self.assertIn("secrets:\n- NEW\n", text)
            self.assertNotIn("OLD", text)
            self.assertIn("egress:\n- a.example.com\n", text)
        self.assertNotIn("secrets", (self.repo / ".varda" / "tasks" / "120-other.md").read_text())

    def test_two_definitions_for_one_id_are_refused(self) -> None:
        vsh = self.load()
        state, definition = self.definition_task()
        (definition.parent / "12.md").write_text(definition.read_text())
        with self.assertRaises(SystemExit):
            vsh.edit_task_bounds(state, "secrets", ["NEW"])

    def test_a_list_it_cannot_edit_is_refused(self) -> None:
        vsh = self.load()
        for front in ("secrets: [OLD]\n", "secrets:\n  - OLD\n"):
            with self.subTest(front=front):
                task = self.tmp / "9-t.md"
                task.write_text(f"---\nid: 9\n{front}---\n\n# t\n")
                with self.assertRaises(SystemExit):
                    vsh.edit_task_list(task, "secrets", ["NEW"])
                self.assertIn(front, task.read_text())  # untouched


    def test_edit_task_list(self) -> None:
        vsh = self.load()
        task = self.tmp / "7-task.md"
        task.write_text("---\nid: 7\negress:\n- a.example.com\nsecrets:\n- OLD\n- KEEP\nstatus: ready\n---\n\n# t\n")
        self.assertEqual(vsh.edit_task_list(task, "secrets", ["NEW", "KEEP"], ["OLD", "KEEP"]), (["NEW"], ["OLD"]))
        front = task.read_text().split("---")[1]
        self.assertIn("secrets:\n- KEEP\n- NEW\nstatus: ready", front)
        self.assertIn("egress:\n- a.example.com\n", front)
        self.assertEqual(vsh.edit_task_list(task, "secrets", [], ["KEEP", "NEW"]), ([], ["KEEP", "NEW"]))
        self.assertNotIn("secrets:", task.read_text())
        self.assertTrue(task.read_text().endswith("---\n\n# t\n"))
        self.assertEqual(vsh.edit_task_list(task, "secrets", ["A"]), (["A"], []))
        self.assertIn("secrets:\n- A\n---", task.read_text())
        self.assertEqual(vsh.edit_task_list(task, "secrets", ["A"]), ([], []))

    # ------------------------------------------------------------ sessions

    def run_session(self, mode: str, task_id: str | None = None) -> list[str]:
        vsh = self.load()
        cwd = os.getcwd()
        os.chdir(self.repo)
        try:
            vsh.session(mode, None, None, None, task_id)
        finally:
            os.chdir(cwd)
        return self.log.read_text().splitlines()

    def test_new_dev_session_selects_the_projects_secrets(self) -> None:
        self.project("fieldpulse-etl", FIELDPULSE)
        lines = self.run_session("dev")
        self.assertIn("pat-login adc", lines)
        add = next(line for line in lines if line.startswith("ARGV [task] [add]"))
        self.assertIn("[--secret] [FIELDPULSE]", add)
        self.assertIn("[--sandbox] [vsh-dev]", add)
        env = lines[lines.index(add) + 1]
        self.assertIn("VSH_SECRETS=FIELDPULSE:reverse", env)
        self.assertIn("VSH_PASS_SESSION_DIR=/fake/session/adc", env)
        envfile = next(line for line in lines if line.startswith("ENVFILE"))
        self.assertIn("LOG_LEVEL=debug", envfile)
        self.assertNotIn("FIELDPULSE", envfile)
        # the session rendered the catalog the selection needs
        self.assertIn("[sandboxes.vsh-dev.secrets.FIELDPULSE]", self.varda_config.read_text())

    def test_profile_secrets_join_every_dev_session(self) -> None:
        """secrets.toml: selected whatever the repo (here one without projects/<repo>.toml)."""
        (self.share / "secrets.toml").write_text(NPM_TOKEN)
        lines = self.run_session("dev")
        add = next(line for line in lines if line.startswith("ARGV [task] [add]"))
        self.assertIn("[--secret] [NODE_AUTH_TOKEN]", add)
        self.assertIn("VSH_SECRETS=NODE_AUTH_TOKEN:mitm:npm=npm.pkg.github.com ", lines[lines.index(add) + 1])
        self.assertIn("[sandboxes.vsh-dev.secrets.NODE_AUTH_TOKEN]", self.varda_config.read_text())

    def test_profile_and_project_secrets_together(self) -> None:
        (self.share / "secrets.toml").write_text(NPM_TOKEN)
        self.project("fieldpulse-etl", FIELDPULSE)
        lines = self.run_session("dev")
        add = next(line for line in lines if line.startswith("ARGV [task] [add]"))
        self.assertIn("[--secret] [NODE_AUTH_TOKEN] [--secret] [FIELDPULSE]", add)
        self.assertIn("VSH_SECRETS=NODE_AUTH_TOKEN:mitm:npm=npm.pkg.github.com FIELDPULSE:reverse ",
                      lines[lines.index(add) + 1])

    def test_profile_and_project_disagreeing_stop_the_session(self) -> None:
        (self.share / "secrets.toml").write_text(NPM_TOKEN)
        self.project("fieldpulse-etl", NPM_TOKEN.replace('mode = "mitm"\nnpm = true', 'mode = "mitm"'))
        with self.assertRaises(SystemExit):
            self.run_session("dev")

    def test_infra_session_does_not_get_a_dev_only_secret(self) -> None:
        self.project("fieldpulse-etl", FIELDPULSE)
        tenants = self.home / ".config" / "gcp-broker" / "tenants"
        tenants.mkdir(parents=True)
        (self.home / ".config" / "vsh").mkdir(parents=True)
        (self.home / ".config" / "vsh" / "state.json").write_text(json.dumps({"default_tenant": "t", "repos": {}}))
        lines = self.run_session("infra")
        add = next(line for line in lines if line.startswith("ARGV [task] [add]"))
        self.assertNotIn("--secret", add)
        self.assertIn("VSH_SECRETS= ", lines[lines.index(add) + 1])
        self.assertNotIn("pat-login adc", lines)

    def test_moving_a_task_updates_its_secrets(self) -> None:
        self.project("fieldpulse-etl", FIELDPULSE)
        task = self.tmp / "12-task.md"
        task.write_text(f"---\nid: 12\nproject: {self.repo}\nassignee: vsh\nsandbox: vsh-infra\n---\n\n# t\n")
        os.environ["VSH_TEST_TASK"] = str(task)
        lines = self.run_session("dev", "12")
        self.assertIn("secrets:\n- FIELDPULSE\n", task.read_text())
        self.assertIn("ARGV [task] [set-sandbox] [vsh-dev] [12]", lines)
        self.assertTrue(any(line.startswith("ARGV [task] [resume] [--interactive] [--fresh] [12]") for line in lines))
        # and back to infra: the dev-only secret leaves the task
        tenants = self.home / ".config" / "vsh"
        (tenants / "state.json").write_text(json.dumps({"default_tenant": "t", "repos": {}}))
        task.write_text(task.read_text().replace("sandbox: vsh-infra", "sandbox: vsh-dev"))
        self.run_session("infra", "12")
        self.assertNotIn("secrets:", task.read_text())

    def test_moving_a_task_with_a_repo_definition_updates_both(self) -> None:
        self.project("fieldpulse-etl", FIELDPULSE)
        state, definition = self.definition_task()
        os.environ["VSH_TEST_TASK"] = str(state)
        self.run_session("dev", "12")
        self.assertIn("secrets:\n- FIELDPULSE\n", state.read_text())
        self.assertIn("secrets:\n- FIELDPULSE\n", definition.read_text())

    # ------------------------------------------------------------ bootstrap / harness / cloud

    def test_bootstrap_interactive_saves_agent_mode_policy(self) -> None:
        import builtins
        from unittest import mock
        vsh = self.load()
        answers = iter(["pi", "office", "read-only", "n"])
        with mock.patch.object(builtins, "input", side_effect=lambda _: next(answers)):
            state = vsh.bootstrap(force=True, interactive=True)
        self.assertEqual(state["default_agent"], "pi")
        self.assertEqual(state["default_mode"], "office")
        self.assertEqual(state["broker_policy"], "read-only")
        self.assertEqual(vsh.read_state()["bootstrap_version"], 1)
        self.assertIn("default_agent", json.loads((self.home / ".config" / "vsh" / "state.json").read_text()))

    def test_bootstrap_noninteractive_keeps_safe_defaults(self) -> None:
        vsh = self.load()
        state = vsh.bootstrap(interactive=False)
        self.assertEqual(state["default_agent"], "claude")
        self.assertEqual(state["default_mode"], "dev")
        self.assertEqual(state["broker_policy"], "repo")

    def test_default_agent_from_state_is_passed_to_the_box(self) -> None:
        vsh = self.load()
        state = vsh.read_state()
        state["default_agent"] = "pi"
        vsh.write_state(state)
        self.run_session("dev")
        self.assertEqual(os.environ["VSH_AGENT"], "pi")

    def test_cli_agent_before_mode_switches_the_default(self) -> None:
        from unittest import mock
        vsh = self.load()
        state = vsh.read_state()
        state["bootstrap_version"] = 1
        vsh.write_state(state)
        seen = []
        with mock.patch.object(vsh, "session", side_effect=lambda *a: seen.append(a) or 0):
            self.assertEqual(vsh.main(["-a", "claude", "office", "my task"]), 0)
        self.assertEqual(seen[0][0], "office")
        self.assertEqual(seen[0][2], "my task")
        self.assertEqual(os.environ["VSH_AGENT"], "claude")
        self.assertEqual(vsh.read_state()["default_agent"], "claude")

    def test_azure_setup_writes_a_microsoft_tenant(self) -> None:
        az = self.bin / "az"
        az.write_text("""#!/bin/sh
log="$VSH_TEST_LOG"
echo "AZ $* AZURE_CONFIG_DIR=${AZURE_CONFIG_DIR:-}" >> "$log"
case "$1 $2" in
  "account show") echo "me@contoso.com"; exit 0 ;;
  "account list") printf 'sub-1\nsub-2\n'; exit 0 ;;
  "account get-access-token") echo "tok"; exit 0 ;;
esac
exit 0
""")
        az.chmod(0o755)
        vsh = self.load()
        vsh.setup("me@contoso.com", "contoso", [], ["eastus"], True, "azure")
        tenant = self.home / ".config" / "gcp-broker" / "tenants" / "contoso.yaml"
        text = tenant.read_text()
        self.assertIn("provider: azure", text)
        self.assertIn("subscriptions: [sub-1, sub-2]", text)
        self.assertIn(f"config_dir: {self.home / '.config' / 'az-contoso'}", text)
        self.assertTrue(vsh.tenant_status("contoso"))
        self.assertEqual(vsh.tenant_provider("contoso"), "azure")
        self.assertEqual(vsh.read_state()["default_tenant"], "contoso")
        self.assertIn("AZ account list", self.log.read_text())

    def test_allow_route_enables_varda_mcp_tools(self) -> None:
        vsh = self.load()
        vsh.allow_route(self.repo)
        conf = tomllib.loads(self.varda_config.read_text())
        self.assertEqual(conf["routes"][0]["orchestration"]["enabled"], True)

    # ------------------------------------------------------------ import claude

    SESSION = "0b47c9e8-45a5-421a-b1c4-e6968fa49ed8"

    def claude_session(self) -> Path:
        project = self.home / ".claude" / "projects" / "-somewhere-else"
        (project / self.SESSION / "subagents").mkdir(parents=True)
        (project / self.SESSION / "subagents" / "agent-1.jsonl").write_text("{}\n")
        transcript = project / f"{self.SESSION}.jsonl"
        transcript.write_text('{"type":"user","cwd":"/somewhere/else"}\n')
        os.utime(transcript, (0, 0))
        task = self.tmp / "7-t.md"
        task.write_text(f"---\nid: 7\nproject: {self.repo}\nassignee: vsh\n---\n\n# t\n")
        os.environ["VSH_TEST_TASK"] = str(task)
        return transcript

    def test_import_creates_a_task_and_files_the_conversation_for_the_box(self) -> None:
        self.claude_session()
        vsh = self.load()
        self.assertEqual(vsh.import_claude(self.SESSION, "dev", None), "7")
        argv = next(line for line in self.log.read_text().splitlines() if line.startswith("ARGV [import]"))
        self.assertEqual(argv, f"ARGV [import] [claude] [{self.SESSION}] [--agent] [vsh] [--sandbox] [vsh-dev]")
        # filed under the TASK's repo (where the box runs), not where the session ran
        box = self.home / ".local" / "state" / "vsh" / "claude-home" / "projects" / vsh.claude_slug(str(self.repo))
        copied = box / f"{self.SESSION}.jsonl"
        self.assertTrue(copied.is_file())
        self.assertGreater(copied.stat().st_mtime, 0)  # newest: the box's --continue picks it
        self.assertTrue((box / self.SESSION / "subagents" / "agent-1.jsonl").is_file())

    def test_import_into_an_existing_task(self) -> None:
        self.claude_session()
        vsh = self.load()
        vsh.import_claude(self.SESSION, "infra", "7")
        self.assertIn(f"ARGV [import] [claude] [{self.SESSION}] [--task] [7]", self.log.read_text())

    def test_import_refuses_a_bad_or_unknown_session_id(self) -> None:
        vsh = self.load()
        with self.assertRaises(SystemExit):
            vsh.import_claude("../../etc/passwd", "dev", None)
        with self.assertRaises(SystemExit):
            vsh.import_claude(self.SESSION, "dev", None)  # no such transcript
        self.assertNotIn("[import]", self.log.read_text())

    def test_claude_slug_matches_claude(self) -> None:
        self.assertEqual(self.load().claude_slug("/Users/me/dev/my_app.v2"), "-Users-me-dev-my-app-v2")


if __name__ == "__main__":
    unittest.main()
