# vnil

Coding-agent sessions in [varda](https://github.com/nillebco/varda) microVMs, split in two boxes
that never mix internet access with cloud credentials:

| | `vnil dev` | `vnil infra` |
|---|---|---|
| Egress | PyPI, GitHub (fetch and push), the model APIs | the model APIs, and the host (for the broker) |
| GitHub | `GH_TOKEN` from `gh auth token`, wired as git's credential helper | none |
| Google Cloud | none | through [gcp-broker](https://github.com/nillebco/gcp-broker) on the host, as an MCP server |
| Credentials in the box | GitHub token, agent logins | a per-session broker token, agent logins |

The infra box never holds a Google token. For each session, `vnil infra` starts a gcp-broker on
the host for one Google identity (a *tenant*) and the current repo. The agent asks the broker
for reads (`gcp_query`, `gcp_logs_read`, `bq_query`, `tf_plan`…). Writes (`gcp_run_deploy`,
`tf_apply`…) are allowed only if the repo's **approved policy** lists them: per-project tool
allow-lists, proposed in the repo's `broker.yaml` and approved on the host. Each write also asks
you in a dialog on the Mac.

## Install

Needs varda, msb (microsandbox), docker, gcloud, git, uv and python3.

```sh
git clone https://github.com/nillebco/vnil && cd vnil
./install.sh              # copies itself to ~/.local/share/vnil, installs gcp-broker
vnil image                # builds the box image (claude, codex, gh, uv) and loads it into msb
vnil setup you@company.com
```

`vnil setup EMAIL` signs that account in **in its own gcloud config dir**
(`~/.config/gcloud-<tenant>`; your usual gcloud setup is untouched). The tenant is named after
the email's domain (`you@acme.com` → `acme`). Setup then lists the projects the account sees
(narrow them with `--projects a,b`), writes the gcp-broker tenant and renders the varda
block in `~/.varda/config.toml` (varda only lets the central config give agents
credentials, so it is written there between markers, not included). Run it once per identity; several tenants stay
signed in side by side.

## Use

```sh
cd ~/src/my-service
vnil dev "add retries"                 # claude in the dev box (--agent codex|sh)
vnil infra "why is prod 500ing"        # default tenant; remembered per repo
vnil infra --tenant globex "deploy"    # another identity
vnil doctor
```

### Per-project policy

Commit a `broker.yaml` at the repo root ([example](examples/broker.yaml)), then approve it on the
host:

```sh
gcp-broker policy approve --repo .     # shows the diff to the approved copy, asks y/N
```

Read tools are on by default. Write tools are off unless the policy enables them, and each one is
limited to an `allow_list` of services, jobs, images or Terraform directories.

## Make it yours (fork)

Everything specific lives in `profile.env` (name, image, extra mounts and egress, aliases,
default tenant). A fork can add:

- `tenants/*.yaml`: gcp-broker tenants installed by `install.sh` (no `setup` needed);
- `varda/extra.toml`: appended to the rendered fragment (more credentials, env, …);
- `policies/`: the broker policies of the fork's projects.

Keep `upstream` pointing here and `git pull upstream main` to take fixes.

## Caveats

- msb's `host` egress rule has no port: the infra box can reach every service on the host's
  loopback, not only the broker (which requires its bearer token).
- The dev box holds a GitHub token. Prefer a fine-grained token limited to the repos you work on:
  set `GITHUB_TOKEN_CMD` in `profile.env`.
- Agent homes are throwaway (unmounted guest paths): nothing persists between sessions.

## License

MIT
