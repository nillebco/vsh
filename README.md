# vsh

Coding-agent sessions in [varda](https://github.com/nillebco/varda) microVMs, split in boxes
that never mix internet access with cloud credentials:

| | `vsh dev` | `vsh infra` | `vsh office` |
|---|---|---|---|
| For | code and tests | cloud operations | organisational work: meeting notes, knowledge bases |
| Egress | PyPI, GitHub (fetch), the model APIs, the host (for the broker) | the model APIs, the host (for the broker) | the model APIs, the host (for the broker) |
| git fetch / pull / push | through the broker | through the broker | through the broker |
| Google Cloud | none | through [gcp-broker](https://github.com/nillebco/gcp-broker) on the host, as an MCP server | none |
| Google Drive | none | none | only the files you pick in the Google Picker, through the broker ([gdrive](https://github.com/nillebco/gdrive), `drive.file`); the spreadsheets in `OFFICE_SHEETS`, each write approved |
| Credentials in the box | a per-session broker token, agent logins | a per-session broker token, agent logins | a per-session broker token, agent logins |

No box holds a git or Google token. Each session starts a gcp-broker on the host for the
current repo: git-only in dev; in infra also for one Google identity (a *tenant*). The broker
runs `git fetch/pull/push` with your own credentials (never `main`, `master` or `release/*`; no
force without a lease). In infra the agent also asks it for reads (`gcp_query`, `gcp_logs_read`,
`bq_query`, `tf_plan`…). Writes (`gcp_run_deploy`, `tf_apply`…) are allowed only if the repo's
**approved policy** lists them: per-project tool allow-lists, proposed in the repo's
`broker.yaml` and approved on the host. Each write also asks you in a dialog on the Mac.

## Install

Needs varda, msb (microsandbox), docker, gcloud, git, uv and python3. Projects' `[secrets]` need a
varda with the credential injector (main after 0.7.1) and fnox on the host.

```sh
git clone https://github.com/nillebco/vsh && cd vsh
./install.sh              # copies itself to ~/.local/share/vsh, installs gcp-broker
vsh image                # builds the box image (claude, codex, pi, gh, uv) and loads it into msb
vsh                      # first start asks the bootstrap questions
```

On first start `vsh` asks for the default **harness** (`claude`, `codex`, `pi` or `sh`), the
default **box mode** (`dev`, `infra` or `office`), the **broker policy** posture (`read-only`
or `repo`: honor each repo's approved `broker.yaml`) and whether to configure a **cloud tenant**
now (Google Cloud or Microsoft/Azure). The answers are stored in
`~/.config/vsh/state.json`; change them later with `vsh bootstrap`. Switching the harness for a
session also makes it the new default: `vsh -a pi office "task"`.

`vsh setup EMAIL` signs that account in **in its own cloud CLI config dir** (`gcloud-<tenant>`
or `az-<tenant>`; your usual gcloud/az setup is untouched). Use `--provider azure` (aliases:
`microsoft`, `az`) for a Microsoft/Azure tenant, with `--projects` as subscription ids. The
tenant is named after the email's domain (`you@acme.com` → `acme`). Setup then lists the
projects/subscriptions the account sees, writes the tenant file under
`~/.config/gcp-broker/tenants/` and renders the varda block in `~/.varda/config.toml` (varda
only lets the central config give agents credentials, so it is written there between markers,
not included). Run it once per identity; several tenants stay signed in side by side.

## Use

```sh
cd ~/src/my-service
vsh dev "add retries"                 # default harness in the dev box (-a claude|codex|pi|sh)
vsh infra "why is prod 500ing"        # default tenant; remembered per repo
vsh infra --tenant globex "deploy"    # another identity
vsh dev --egress api.example.com "…"  # extra hosts for this session
vsh session infra --id 12             # move task 12 to the other box and continue it
vsh import claude <session-id> dev    # continue a plain `claude` conversation from this machine in a box
vsh office "integrate today's meeting notes"   # GDRIVE_TOKEN in profile.env; the Picker opens on the host
vsh doctor
```

`vsh import claude` needs a varda with `varda import` (it records the session on the task). The
conversation is copied into the boxes' claude home (`~/.local/state/vsh/claude-home`) under the
task's repo, so the box sees what you discussed, nothing more. `--id N` attaches it to task N instead
of a new task.

### Per-project policy

Commit a `broker.yaml` at the repo root ([example](examples/broker.yaml)), then approve it on the
host:

```sh
gcp-broker policy approve --repo .     # shows the diff to the approved copy, asks y/N
```

Read tools are on by default. Write tools are off unless the policy enables them, and each one is
limited to an `allow_list` of services, jobs, images or Terraform directories. The bootstrap's
`read-only` broker posture ignores repo policies and keeps every write tool off; `repo` honors
each repo's approved `broker.yaml`.

The box also receives varda's own per-session MCP tools (task board and orchestration) through
`varda-mcp-bridge.py` whenever the route's orchestration broker is enabled; `vsh` enables it on
the matching route automatically.

## Windows

The same two boxes, as [MXC processcontainers](https://github.com/microsoft/mxc) (no admin
rights, no Docker, no msb). Needs Windows 11 24H2/25H2 at build **26100.9711 / 26200.9711** or
later; nothing else: install.ps1 fetches the rest, pinned by version and sha256.

```powershell
git clone https://github.com/nillebco/vsh; cd vsh
powershell -ExecutionPolicy Bypass -File .\install.ps1 you@company.com
# new window:
cd C:\src\my-service; vsh dev "add retries"
```

`install.ps1` provisions the toolchain (`windows\toolchain.toml`: claude, codex, MinGit, uv and
Python for the boxes; gcloud, git and gh for the host when you have none), installs varda and
gcp-broker, puts the `vsh` command on your PATH, renders the varda block, asks once for the
Claude token (`claude setup-token`) and runs `vsh setup` for the email. Rerun it after a pull.

What differs from macOS:

- no image: the boxes run the toolchain folder, granted read-only (`vsh image` re-provisions it);
- mounts keep their host paths (a profile mount's `/opt/...` target is dropped; one missing on
  this machine is skipped);
- varda takes Windows credentials `from_env` only, so secrets are stored per user with DPAPI:
  `vsh secret set CLAUDE_CODE_OAUTH_TOKEN`, and the profile's `SECRETS`; `varda/extra.toml`
  (sh credential commands) is not used, `varda/extra.windows.toml` is;
- the box shell is PowerShell (Git Bash cannot start in a processcontainer): Claude Code runs
  with its PowerShell tool;
- broker approvals open the web page in your default browser.

## Make it yours (fork)

Everything specific lives in `profile.env` (name, image, extra mounts and egress, aliases,
default tenant, Windows secrets). A fork can add:

- `tenants/*.yaml`: gcp-broker tenants installed by `install.sh` (no `setup` needed);
- `varda/extra.toml`: appended to the rendered fragment (more credentials, env, …);
- `policies/`: the broker policies of the fork's projects;
- `projects/<repo name>.toml`: per-repo session settings, matched on the session repo's folder
  name ([example](examples/project.toml)). `egress` (dev box) and `infra_egress` add hosts, also
  to tasks resumed with `--id`. `[secrets.NAME]` gives the box an API key without the key
  (below). `[env]` sets non-secret variables in the box; `env_modes` (default dev and infra) says
  which boxes get them. A `pass://` value in `[env]` is refused: it would put the secret in the
  box env, so declare it in `[secrets]`.
- `secrets.toml`: `[secrets.NAME]` that every session of their `modes` selects, whatever the
  repo, e.g. a package registry token ([example](examples/secrets.toml)). Same keys as in
  `projects/`; a name declared in both must have the same definition.
- `fnox.toml`: the [fnox](https://github.com/jdx/fnox) manifest the projects' `[secrets]` name
  ([example](examples/fnox.toml)), installed with the copy; `PASS_SCOPE` in `profile.env` logs
  fnox's pass-cli in with that scope's vault-scoped token (`pass-cli-pat-login SCOPE`); without
  it, `PASS_SESSION_DIR` (an existing session, e.g. a work account) is used.

Keep `upstream` pointing here and `git pull upstream main` to take fixes.

### Project secrets

The box never holds the value. varda's credential injector (varda's
[sandboxing docs](https://github.com/nillebco/varda/blob/main/docs/sandboxing.md#task-secrets-credential-injector))
reads it on the host with fnox, the first time the box calls the API, and adds it to requests
for the declared hosts only:

```toml
# projects/fieldpulse-etl.toml
[secrets.FIELDPULSE]
fnox = "FIELDPULSE_API_KEY"     # entry in the fork's fnox.toml, never a value
hosts = ["api.example.com"]     # exact hosts; the box can no longer reach them directly
header = "x-api-key"            # default: Authorization: Bearer <value>
mode = "reverse"                # default; or mitm
modes = ["dev"]                 # boxes that get it (default: dev)
# paths = ["/v1/"]; placeholder_prefix = "github_pat_" (mitm): as in varda
```

- **reverse** (default): the box gets `FIELDPULSE_BASE_URL`, a plain-HTTP URL on the injector.
  Point the client's base URL at it: `$FIELDPULSE_BASE_URL/v1/items` reaches
  `https://api.example.com/v1/items` with the header added.
- **mitm**, for clients whose base URL cannot change (gh, git, uv): the box gets
  `FIELDPULSE=vplaceholder_…`, `HTTPS_PROXY` and a per-task CA. `start.sh` also puts the CA in
  the system store (`update-ca-certificates`); on Windows `start.ps1` adds it to the user's Root
  store, for schannel clients. Both remove the CAs of earlier tasks.
- **npm registries**: `npm = true` (mitm only) also writes `//<host>/:_authToken=${NAME}` for each
  host into the box's user npmrc, rewritten every session, so npm sends the placeholder as
  `Authorization: Bearer` and the injector swaps in the value. npm trusts the task CA through
  `NODE_EXTRA_CA_CERTS`. Reverse mode does not fit a registry: it answers with absolute tarball
  URLs.

`vsh render` (also run by install and, when a project's secrets changed, by the session) writes
them into the managed varda block as `[sandboxes.<NAME>-<mode>.secrets.NAME]`, with the fork's
`fnox.toml` as the fnox scope: varda accepts a secret catalog from its central config only. Each
session selects the project's secrets for its box (`varda task add --secret NAME`); `--id`
updates the task's list for the box it moves to, in the repo's task definition too
(`.varda/tasks/`, which varda re-reads at every dispatch). One secret name has one definition
across `projects/`, and an entry varda would refuse (a bad host, header or path, a
`placeholder_prefix` without `mode = "mitm"`) fails the render, not every varda session. The agent's instructions list the secrets and how to call them.

Keep `modes` to the dev box unless the infra box must call the API: a secret gives that box a
path to the API's host through the injector.

## Caveats

- msb's `host` egress rule has no port: both boxes can reach every service on the host's
  loopback, not only the broker (which requires its bearer token).
- Agent homes (`~/.local/state/<NAME>/claude-home`, `codex-home`, `pi-home`) persist and are
  shared by both boxes, so a task keeps its conversation when it moves. The dev box can therefore
  leave settings there that the infra box's agent reads, just as both share the repo itself.
- The codex login (`~/.codex/auth.json` on the host: a ChatGPT access and refresh token) and the
  pi login (`~/.pi/agent/auth.json`) are not kept in those shared homes. Each session stages them
  in a per-session home in the box's RAM (`/dev/shm`) whose other entries link to the persistent
  home, so conversations and history persist while the token goes away with the box. A token
  refreshed in the box is not copied back: the next session stages the host's copy again (if the
  provider rotated the refresh token, run `codex login` / `pi auth login` on the host). On Windows
  the box stages them for the session and `vsh` deletes them when the session ends.

## License

MIT
