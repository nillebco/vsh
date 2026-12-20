#!/bin/sh
# Runs INSIDE the box (mounted read-only at /opt/vsh). The box's VSH_MODE (dev or infra) says
# what it is; this wires the session's gcp-broker as an MCP server (git in both modes, Google
# Cloud in infra), then starts the agent picked by VSH_AGENT: claude (default), codex, pi or sh.
# VSH_CONTINUE=1 continues the repo's last conversation (a task moved from the other box).
# When varda wires its orchestration broker (VARDA_MCP_SOCKET / VARDA_MCP_PORT), its task-board
# and orchestration tools are exposed too, through varda-mcp-bridge.py.
#
#   start.sh PROJECT [--batch]
set -u
project="$1"; batch="${2:-}"
mode="${VSH_MODE:-dev}"

CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-/opt/claude-home}"
CODEX_HOME="${CODEX_HOME:-/opt/codex-home}"
PI_CODING_AGENT_DIR="${PI_CODING_AGENT_DIR:-/opt/pi-home}"
export CLAUDE_CONFIG_DIR CODEX_HOME PI_CODING_AGENT_DIR
mkdir -p "$CLAUDE_CONFIG_DIR" "$CODEX_HOME" 2>/dev/null || true
chmod 700 "$CLAUDE_CONFIG_DIR" "$CODEX_HOME" 2>/dev/null || true
mkdir -p "$PI_CODING_AGENT_DIR" 2>/dev/null || PI_CODING_AGENT_DIR="${TMPDIR:-/tmp}/vsh-pi-home"
mkdir -p "$PI_CODING_AGENT_DIR" 2>/dev/null || true
chmod 700 "$PI_CODING_AGENT_DIR" 2>/dev/null || true
# Skip claude's first-run screens; the box is the security boundary.
[ -f "$CLAUDE_CONFIG_DIR/.claude.json" ] || \
  printf '{"hasCompletedOnboarding":true,"bypassPermissionsModeAccepted":true,"theme":"dark"}' \
  > "$CLAUDE_CONFIG_DIR/.claude.json"
# codex's login (ChatGPT access + refresh token) never lands in $CODEX_HOME: that is the rw mount
# every box of the profile shares, so a token left there would outlive the session and reach any
# later box. It is staged in a per-session home (codex_home below); drop any copy left there
# by an earlier version of this script. Kept out of the environment of everything start.sh runs.
rm -f "$CODEX_HOME/auth.json"
rm -f "$PI_CODING_AGENT_DIR/auth.json"
codex_auth_b64="${CODEX_AUTH_B64:-}"
pi_auth_b64="${PI_AUTH_B64:-}"
unset CODEX_AUTH_B64 PI_AUTH_B64
cfg="$CODEX_HOME/config.toml"
touch "$cfg"
grep -qF "[projects.\"$project\"]" "$cfg" || printf '\n[projects."%s"]\ntrust_level = "trusted"\n' "$project" >> "$cfg"

# What the agent should know about this box (user-level instructions for claude and codex).
if [ "$mode" = infra ]; then
  where="the infra box: no internet but the model APIs. Google Cloud only through the gcp MCP tools (no gcloud, bq or terraform credentials here)."
elif [ "$mode" = office ]; then
  where="the office box: organisational work (meeting notes, the knowledge base). No internet but the model APIs. Google Drive only through the gcp MCP tools gdrive_pick, gdrive_list and gdrive_export, which reach just the files the human picks; no gdrive CLI or token here."
else
  where="the dev box: PyPI and GitHub (fetch) are reachable; no cloud access. For Google Cloud work the human moves this task to the infra box."
fi
cat > "$CLAUDE_CONFIG_DIR/CLAUDE.md" <<EOF
# vsh box

You run in $where

git: the box holds no git credentials. Use the gcp MCP tools git_fetch, git_pull and git_push
instead of \`git fetch\`, \`git pull\` and \`git push\`; commit, branch, merge and rebase locally.
git_push publishes one branch and never main/master/release/* (unless the gcp MCP server's
instructions say this session may): otherwise work on a feature branch and ask the human to open the PR.
EOF
# The profile's extra mounts (knowledge bases, vaults…): tell the agent they exist.
extra=""
for d in /opt/*/; do
  case "$d" in
    /opt/vsh/|/opt/claude-home/|/opt/codex-home/|/opt/pi-home/) ;;
    *) extra="$extra ${d%/}" ;;
  esac
done
extra="${extra# }"
[ -n "$extra" ] && printf '\nAlso mounted (shared with the host, read them for context): %s\n' "$extra" >> "$CLAUDE_CONFIG_DIR/CLAUDE.md"
# Skills shipped by a mounted folder (<mount>/.claude/skills/<name>/SKILL.md) load in every session,
# whatever the project: copies in the agent home, refreshed each start (the last set is removed).
skills="$CLAUDE_CONFIG_DIR/skills"
mkdir -p "$skills"
[ -f "$skills/.vsh-mounted" ] && while read -r name; do rm -rf "${skills:?}/$name"; done < "$skills/.vsh-mounted"
: > "$skills/.vsh-mounted"
for d in $extra; do
  for s in "$d"/.claude/skills/*/; do
    name="$(basename "$s")"
    [ -f "$s/SKILL.md" ] && [ ! -e "$skills/$name" ] && cp -R "$s" "$skills/$name" && echo "$name" >> "$skills/.vsh-mounted"
  done
done
[ -s "$skills/.vsh-mounted" ] && echo "vsh: skills from the mounted folders: $(tr '\n' ' ' < "$skills/.vsh-mounted")" >&2
printf '\nNo password manager here: fnox and pass-cli have no session in this box. A command that\nwants fnox exec runs on the host (ask the human); an API key the box needs is declared as a\nproject secret on the host (below, when the project has some).\n' >> "$CLAUDE_CONFIG_DIR/CLAUDE.md"
# The npm registry tokens of this session (`npm = true` secrets): written into the user's npmrc as
# a reference to the placeholder, never a value. The block is rewritten every session: a stale
# `${NAME}` line would make every npm command fail once NAME is no longer set.
npmrc="${NPM_CONFIG_USERCONFIG:-${HOME:-/root}/.npmrc}"
npm_begin="# >>> vsh: npm registry tokens (rewritten every session) >>>"
npm_end="# <<< vsh <<<"
# Only a complete block: a begin marker without its end would make sed delete to the end of file.
if [ -f "$npmrc" ] && grep -qxF "$npm_begin" "$npmrc" && grep -qxF "$npm_end" "$npmrc"; then
  sed -i "\|^$npm_begin\$|,\|^$npm_end\$|d" "$npmrc"
fi
# The project's secrets (VSH_SECRETS="NAME:reverse NAME:mitm NAME:mitm:npm=host1,host2"): varda's
# injector adds the values on the host; the box only gets where to send requests, or a placeholder.
if [ -n "${VSH_SECRETS:-}" ]; then
  printf '\nProject secrets: their values never enter this box; varda adds them on the host, per request,\nfor their declared hosts only. Never ask for, print or hard-code a value.\n' >> "$CLAUDE_CONFIG_DIR/CLAUDE.md"
  npm_lines=""
  for s in $VSH_SECRETS; do
    name="${s%%:*}"
    rest="${s#*:}"
    kind="${rest%%:*}"
    case "$kind" in
      mitm) line="\$$name holds a placeholder: use it as the token with the usual client (HTTPS_PROXY does the rest)." ;;
      *)    line="send plain HTTP requests to \$${name}_BASE_URL (it stands for the API's base URL; no key needed)." ;;
    esac
    case "$rest" in
      mitm:npm=*)
        hosts="${rest#mitm:npm=}"
        for host in $(printf %s "$hosts" | tr ',' ' '); do
          npm_lines="$npm_lines//$host/:_authToken=\${$name}
"
        done
        line="$line npm already sends it to $(printf %s "$hosts" | sed 's/,/, /g') (user npmrc)." ;;
    esac
    printf '%s\n' "- $name: $line" >> "$CLAUDE_CONFIG_DIR/CLAUDE.md"
  done
  if [ -n "$npm_lines" ]; then
    mkdir -p "$(dirname "$npmrc")"
    # A user npmrc without a final newline would glue the begin marker to its last line.
    if [ -s "$npmrc" ] && [ -n "$(tail -c 1 "$npmrc")" ]; then echo >> "$npmrc"; fi
    printf '%s\n%s%s\n' "$npm_begin" "$npm_lines" "$npm_end" >> "$npmrc"
    echo "vsh: npm registry tokens (placeholders) in $npmrc" >&2
  fi
  echo "vsh: project secrets (injected by varda): $VSH_SECRETS" >&2
fi
unset VSH_SECRETS
cp "$CLAUDE_CONFIG_DIR/CLAUDE.md" "$CODEX_HOME/AGENTS.md"
[ -d "$PI_CODING_AGENT_DIR" ] && cp "$CLAUDE_CONFIG_DIR/CLAUDE.md" "$PI_CODING_AGENT_DIR/AGENTS.md"

# MITM secrets: varda stages a per-task CA and points the OpenSSL variables at a bundle and
# NODE_EXTRA_CA_CERTS at the CA. Clients that read only the system store (dotnet/NuGet, some
# Go and Rust builds) need it there too. The box is fresh per session; a CA left by an earlier
# one (its key died with that task) is removed.
sys_ca=/usr/local/share/ca-certificates/varda-task-ca.crt
ca="${NODE_EXTRA_CA_CERTS:-}"
case "$ca" in */varda-task-ca.pem) ;; *) ca="" ;; esac
if [ -n "$ca" ] && [ -f "$ca" ]; then
  if [ -d "${sys_ca%/*}" ] && command -v update-ca-certificates >/dev/null 2>&1 \
     && cp "$ca" "$sys_ca" 2>/dev/null && update-ca-certificates >/dev/null 2>&1; then
    echo "vsh: varda's task CA installed in the system store (MITM secrets)" >&2
  else
    echo "vsh: could not install varda's task CA in the system store: clients that ignore SSL_CERT_FILE will not trust the injector" >&2
  fi
elif [ -f "$sys_ca" ]; then
  rm -f "$sys_ca" 2>/dev/null && update-ca-certificates --fresh >/dev/null 2>&1
fi

varda_bridge="$(dirname "$0")/varda-mcp-bridge.py"
varda_mcp=0
if [ -n "${VARDA_MCP_SOCKET:-}" ] || [ -n "${VARDA_MCP_PORT:-}" ] || [ -n "${VARDA_MCP_ADDR:-}" ]; then
  varda_mcp=1
fi
claude mcp remove --scope user gcp >/dev/null 2>&1 || true   # the home persists: drop the last session's
claude mcp remove --scope user varda >/dev/null 2>&1 || true
sed -i '/^\[mcp_servers\.gcp\]$/,/^bearer_token_env_var/d' "$cfg"
sed -i '/^\[mcp_servers\.varda\]$/,/^args = /d' "$cfg"
if [ -n "${GCP_BROKER_URL:-}" ] && [ -n "${GCP_BROKER_TOKEN:-}" ]; then
  claude mcp add --scope user --transport http gcp "$GCP_BROKER_URL" \
    --header "Authorization: Bearer $GCP_BROKER_TOKEN" >/dev/null 2>&1 \
    || echo "vsh: could not register the gcp broker with claude" >&2
  printf '\n[mcp_servers.gcp]\nurl = "%s"\nbearer_token_env_var = "GCP_BROKER_TOKEN"\n' "$GCP_BROKER_URL" >> "$cfg"
  if [ "$mode" = infra ]; then
    echo "vsh: infra box; cloud and git through the broker ($GCP_BROKER_URL)" >&2
  elif [ "$mode" = office ]; then
    echo "vsh: office box; picked Google Drive files and git through the broker ($GCP_BROKER_URL)" >&2
  else
    echo "vsh: dev box; git fetch/pull/push through the broker ($GCP_BROKER_URL)" >&2
  fi
else
  echo "vsh: $mode box without a broker (no git push, no cloud): start sessions with the vsh command" >&2
fi
if [ "$varda_mcp" = 1 ]; then
  claude mcp add --scope user varda -- python3 "$varda_bridge" >/dev/null 2>&1 \
    || echo "vsh: could not register varda's MCP tools with claude" >&2
  printf '\n[mcp_servers.varda]\ncommand = "python3"\nargs = ["%s"]\n' "$varda_bridge" >> "$cfg"
  echo "vsh: varda task/orchestration MCP tools available as mcp server 'varda'" >&2
fi

# The project's [env], resolved on the host for this session only (secrets belong in [secrets]).
if [ -n "${VSH_ENV_B64:-}" ]; then
  eval "$(printf %s "$VSH_ENV_B64" | base64 -d)"
  echo "vsh: project env: $(printf %s "$VSH_ENV_B64" | base64 -d | sed -n 's/^export \([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' | tr '\n' ' ')" >&2
fi
unset VSH_ENV_B64

cd "$project" || exit 1
agent="${VSH_AGENT:-claude}"

# codex runs on a per-session CODEX_HOME in RAM (/dev/shm, else /tmp; gone with the box) that holds
# auth.json and links every other entry to the persistent home: conversations, history and config
# stay in the mount. Files codex creates or replaces there go back to the mount when it exits;
# auth.json never does (a token codex refreshes is dropped: the next session stages the host's).
codex_home() {
  persist="$CODEX_HOME"
  for base in /dev/shm "${TMPDIR:-/tmp}"; do
    [ -d "$base" ] && [ -w "$base" ] && session_home="$(mktemp -d "$base/codex-home.XXXXXX")" && break
  done
  [ -n "${session_home:-}" ] || { echo "vsh: no private place for the codex login; codex starts logged out" >&2; return; }
  chmod 700 "$session_home"
  mkdir -p "$persist/sessions" "$persist/archived_sessions" "$persist/log"
  touch "$persist/history.jsonl"
  for e in "$persist"/* "$persist"/.[!.]* "$persist"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    [ "$(basename "$e")" = auth.json ] && continue
    ln -s "$e" "$session_home/$(basename "$e")"
  done
  if [ -n "$codex_auth_b64" ]; then
    (umask 077; printf %s "$codex_auth_b64" | base64 -d > "$session_home/auth.json")
  fi
  CODEX_HOME="$session_home"
}
# After codex: what it created, or wrote over a link, goes back to the mount (never auth.json).
codex_save() {
  [ -n "${session_home:-}" ] || return 0
  for e in "$session_home"/* "$session_home"/.[!.]* "$session_home"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    [ -L "$e" ] && continue
    name="$(basename "$e")"
    [ "$name" = auth.json ] && continue
    rm -rf "${persist:?}/$name" && mv "$e" "$persist/$name"
  done
  rm -rf "$session_home"
}
# codex is not exec'd: start.sh outlives it to save its new files and drop the session home.
# It runs as an async child that `wait` waits for: sh runs a trap only once its foreground child
# has exited, so a stop (TERM/HUP/INT) would never reach a foreground codex before the SIGKILL.
# Without job control the child stays in this process group, still the tty's foreground group,
# so interactive codex keeps the terminal; its stdin is passed on fd 3 because sh would give an
# async child /dev/null. (sh also starts it with INT ignored; codex sets its own INT handler.)
# The exit code is codex's own (128+N when a signal killed it).
forward() {
  got="$1"
  [ -n "${codex_pid:-}" ] && kill -s "$1" "$codex_pid" 2>/dev/null
  [ -n "${pi_pid:-}" ] && kill -s "$1" "$pi_pid" 2>/dev/null
}
run_codex() {
  got=""
  codex_pid=""
  trap 'forward TERM' TERM
  trap 'forward HUP' HUP
  trap 'forward INT' INT
  exec 3<&0
  codex "$@" <&3 3<&- &
  codex_pid=$!
  exec 3<&-
  [ -n "$got" ] && kill -s "$got" "$codex_pid" 2>/dev/null   # a signal that came before the pid
  wait "$codex_pid"
  rc=$?
  # A trapped signal interrupts `wait` (status 128+N) before codex has exited: wait again for its
  # own status. 127: codex had already been reaped, keep what the first wait returned.
  while [ -n "$got" ]; do
    got=""
    wait "$codex_pid"
    status=$?
    [ "$status" = 127 ] || rc=$status
  done
  trap '' TERM HUP INT   # codex is gone: let the save finish
  codex_save
  exit "$rc"
}
# pi keeps its login in ~/.pi/agent/auth.json; like codex it is staged in a per-session home in
# RAM, while settings, models and sessions persist in the shared pi home.
pi_home() {
  pi_persist="$PI_CODING_AGENT_DIR"
  pi_session_home=""
  for base in /dev/shm "${TMPDIR:-/tmp}"; do
    [ -d "$base" ] && [ -w "$base" ] && pi_session_home="$(mktemp -d "$base/pi-home.XXXXXX")" && break
  done
  [ -n "$pi_session_home" ] || { echo "vsh: no private place for the pi login; pi starts logged out" >&2; return; }
  chmod 700 "$pi_session_home"
  mkdir -p "$pi_persist/sessions"
  for e in "$pi_persist"/* "$pi_persist"/.[!.]* "$pi_persist"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    case "$(basename "$e")" in auth.json|mcp.json) continue ;; esac
    ln -s "$e" "$pi_session_home/$(basename "$e")"
  done
  if [ -n "$pi_auth_b64" ]; then
    (umask 077; printf %s "$pi_auth_b64" | base64 -d > "$pi_session_home/auth.json")
  fi
  PI_CODING_AGENT_DIR="$pi_session_home"
  export PI_CODING_AGENT_DIR
  write_pi_mcp "$pi_session_home/mcp.json"
}
pi_save() {
  [ -n "${pi_session_home:-}" ] || return 0
  for e in "$pi_session_home"/* "$pi_session_home"/.[!.]* "$pi_session_home"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    [ -L "$e" ] && continue
    name="$(basename "$e")"
    case "$name" in auth.json|mcp.json) continue ;; esac
    rm -rf "${pi_persist:?}/$name" && mv "$e" "$pi_persist/$name"
  done
  rm -rf "$pi_session_home"
}
run_pi() {
  got=""
  pi_pid=""
  trap 'forward TERM' TERM
  trap 'forward HUP' HUP
  trap 'forward INT' INT
  exec 3<&0
  pi "$@" <&3 3<&- &
  pi_pid=$!
  exec 3<&-
  [ -n "$got" ] && kill -s "$got" "$pi_pid" 2>/dev/null
  wait "$pi_pid"
  rc=$?
  while [ -n "$got" ]; do
    got=""
    wait "$pi_pid"
    status=$?
    [ "$status" = 127 ] || rc=$status
  done
  trap '' TERM HUP INT
  pi_save
  exit "$rc"
}
write_pi_mcp() {
  target="$1"
  command -v python3 >/dev/null 2>&1 || return 0
  PI_MCP_TARGET="$target" VSH_MCP_BRIDGE="$varda_bridge" python3 - <<'PYEOF'
import json, os
servers = {}
url, token = os.environ.get("GCP_BROKER_URL"), os.environ.get("GCP_BROKER_TOKEN")
if url and token:
    servers["gcp"] = {"url": url, "headers": {"Authorization": "Bearer ${GCP_BROKER_TOKEN}"},
                      "description": "Host-side git, GitHub and cloud tools"}
if os.environ.get("VARDA_MCP_SOCKET") or os.environ.get("VARDA_MCP_PORT") or os.environ.get("VARDA_MCP_ADDR"):
    env = {k: os.environ[k] for k in ("VARDA_MCP_SOCKET", "VARDA_MCP_ADDR", "VARDA_MCP_PORT", "VARDA_MCP_HOST") if os.environ.get(k)}
    servers["varda"] = {"command": "python3", "args": [os.environ["VSH_MCP_BRIDGE"]], "env": env,
                        "description": "Varda task board and orchestration tools"}
with open(os.environ["PI_MCP_TARGET"], "w", encoding="utf-8") as fh:
    json.dump({"mcpServers": servers}, fh, indent=2)
    fh.write("\n")
PYEOF
}
if [ "$agent" = codex ]; then
  codex_home
fi
if [ "$agent" = pi ]; then
  pi_home
fi
codex_auth_b64=""
pi_auth_b64=""
if [ "$batch" = --batch ]; then  # varda non-interactive run: the prompt arrives on stdin
  case "$agent" in
    codex) run_codex exec --cd "$project" --sandbox danger-full-access --skip-git-repo-check - ;;
    pi)    run_pi -p ;;
    *)     exec claude -p --permission-mode bypassPermissions ;;
  esac
fi
prompt=""
[ -n "${VARDA_PROMPT_FILE:-}" ] && [ -f "$VARDA_PROMPT_FILE" ] && prompt="$(cat "$VARDA_PROMPT_FILE")"
# The session ends with the agent: quitting claude/codex/pi closes the box (--agent sh for a shell).
[ "$agent" = sh ] && exec sh
if [ -n "${VSH_CONTINUE:-}" ]; then
  # Continue only when there is a conversation to continue; otherwise start the task afresh.
  slug="$(printf %s "$project" | sed 's/[^A-Za-z0-9]/-/g')"
  case "$agent" in
    codex) if [ -n "$(ls -A "$CODEX_HOME/sessions" 2>/dev/null)" ]; then
             echo "vsh: continuing the last codex conversation" >&2
             run_codex resume --last --dangerously-bypass-approvals-and-sandbox -C "$project"
           fi ;;
    pi)    if [ -n "$(ls -A "$PI_CODING_AGENT_DIR/sessions" 2>/dev/null)" ]; then
             echo "vsh: continuing the last pi conversation" >&2
             run_pi --continue
           fi ;;
    *)     if ls "$CLAUDE_CONFIG_DIR/projects/$slug"/*.jsonl >/dev/null 2>&1; then
             echo "vsh: continuing the last conversation in $project" >&2
             exec claude --continue --permission-mode bypassPermissions
           fi ;;
  esac
  echo "vsh: no earlier conversation for $project here: starting the task afresh" >&2
fi
case "$agent" in
  codex) run_codex --no-daemon --dangerously-bypass-approvals-and-sandbox -C "$project" ${prompt:+"$prompt"} ;;
  pi)    run_pi ${prompt:+"$prompt"} ;;
  *)     exec claude ${prompt:+"$prompt"} --permission-mode bypassPermissions ;;
esac
