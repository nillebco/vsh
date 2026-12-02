#!/bin/sh
# Runs INSIDE the box (mounted read-only at /opt/vnil). Prepares the throwaway agent homes,
# wires what the mode allows (GitHub in dev, the gcp broker in infra), then starts the agent
# picked by VNIL_AGENT: claude (default), codex or sh.
#
#   start.sh dev|infra PROJECT [--batch]
set -u
mode="$1"; project="$2"; batch="${3:-}"

CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-/opt/claude-home}"
CODEX_HOME="${CODEX_HOME:-/opt/codex-home}"
export CLAUDE_CONFIG_DIR CODEX_HOME
mkdir -p "$CLAUDE_CONFIG_DIR" "$CODEX_HOME" && chmod 700 "$CLAUDE_CONFIG_DIR" "$CODEX_HOME"
# Skip claude's first-run screens; the box is the security boundary.
[ -f "$CLAUDE_CONFIG_DIR/.claude.json" ] || \
  printf '{"hasCompletedOnboarding":true,"bypassPermissionsModeAccepted":true,"theme":"dark"}' \
  > "$CLAUDE_CONFIG_DIR/.claude.json"
if [ -n "${CODEX_AUTH_B64:-}" ]; then
  (umask 077; printf %s "$CODEX_AUTH_B64" | base64 -d > "$CODEX_HOME/auth.json")
fi
unset CODEX_AUTH_B64
cfg="$CODEX_HOME/config.toml"
touch "$cfg"
grep -qF "[projects.\"$project\"]" "$cfg" || printf '\n[projects."%s"]\ntrust_level = "trusted"\n' "$project" >> "$cfg"

case "$mode" in
  dev)
    if [ -n "${GH_TOKEN:-}" ]; then
      gh auth setup-git >/dev/null 2>&1 && echo "vnil: git push/fetch to github.com as $(gh api user --jq .login 2>/dev/null || echo '?')" >&2
    else
      echo "vnil: no GitHub token: fetch of public repos only" >&2
    fi
    ;;
  infra)
    unset GH_TOKEN
    if [ -n "${GCP_BROKER_URL:-}" ] && [ -n "${GCP_BROKER_TOKEN:-}" ]; then
      claude mcp remove --scope user gcp >/dev/null 2>&1 || true   # a persisted home keeps the last session's
      claude mcp add --scope user --transport http gcp "$GCP_BROKER_URL" \
        --header "Authorization: Bearer $GCP_BROKER_TOKEN" >/dev/null 2>&1 \
        || echo "vnil: could not register the gcp broker with claude" >&2
      sed -i '/^\[mcp_servers\.gcp\]$/,/^bearer_token_env_var/d' "$cfg"
      printf '\n[mcp_servers.gcp]\nurl = "%s"\nbearer_token_env_var = "GCP_BROKER_TOKEN"\n' "$GCP_BROKER_URL" >> "$cfg"
      echo "vnil: Google Cloud through the gcp broker ($GCP_BROKER_URL)" >&2
    else
      echo "vnil: no gcp broker for this session (start it with: vnil infra)" >&2
    fi
    ;;
  *) echo "vnil: unknown mode $mode" >&2; exit 2 ;;
esac

cd "$project" || exit 1
agent="${VNIL_AGENT:-claude}"
if [ "$batch" = --batch ]; then  # varda non-interactive run: the prompt arrives on stdin
  case "$agent" in
    codex) exec codex exec --cd "$project" --sandbox danger-full-access --skip-git-repo-check - ;;
    *)     exec claude -p --permission-mode bypassPermissions ;;
  esac
fi
prompt=""
[ -n "${VARDA_PROMPT_FILE:-}" ] && [ -f "$VARDA_PROMPT_FILE" ] && prompt="$(cat "$VARDA_PROMPT_FILE")"
case "$agent" in
  codex) codex --no-daemon --dangerously-bypass-approvals-and-sandbox -C "$project" ${prompt:+"$prompt"} ;;
  sh)    ;;
  *)     claude ${prompt:+"$prompt"} --permission-mode bypassPermissions ;;
esac
exec sh   # quitting the agent leaves a shell in the box
