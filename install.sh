#!/bin/sh
# Install vsh (or a fork: the name comes from profile.env) for this user:
#   - a copy of bin/, box/, varda/, image/, profile.env (and projects/, fnox.toml, secrets.toml) in ~/.local/share/<NAME>
#     (what runs on the host never runs from a checkout a box can write);
#   - ~/.local/bin/<NAME> and the profile's ALIASES;
#   - gcp-broker (uv tool), and the fork's tenants/*.yaml if it has any;
#   - the rendered varda fragment, if setup already ran.
#
#   ./install.sh [--force]     --force replaces a <NAME> command this installer did not write
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
NAME="$(sed -n 's/^NAME=//p' "$here/profile.env")"
ALIASES="$(sed -n 's/^ALIASES=//p' "$here/profile.env")"
force=0; [ "${1:-}" = --force ] && force=1
share="$HOME/.local/share/$NAME"
bin="$HOME/.local/bin"
marker="# installed by $NAME install.sh"

echo "$NAME -> $share"
rm -rf "$share.new" && mkdir -p "$share.new"
cp -R "$here/bin" "$here/box" "$here/varda" "$here/image" "$here/profile.env" "$share.new/"
[ -d "$here/projects" ] && cp -R "$here/projects" "$share.new/"
[ -f "$here/fnox.toml" ] && cp "$here/fnox.toml" "$share.new/"   # the manifest of projects' [secrets]
[ -f "$here/secrets.toml" ] && cp "$here/secrets.toml" "$share.new/"   # [secrets] of every session
chmod 755 "$share.new/bin/vsh" "$share.new/box/start.sh"
rm -rf "$share" && mv "$share.new" "$share"

wrapper() {  # wrapper NAME [SUBCOMMAND]
  target="$bin/$1"
  if [ -e "$target" ] && ! grep -qF "$marker" "$target"; then
    if [ "$force" = 1 ]; then
      cp "$target" "$target.bak-$(date +%Y%m%d-%H%M%S)"
    else
      echo "  $target exists and is not ours: kept (rerun with --force to replace it, a backup is made)" >&2
      return 0
    fi
  fi
  mkdir -p "$bin"
  printf '#!/bin/sh\n%s\nexec "%s/bin/vsh" %s"$@"\n' "$marker" "$share" "${2:+$2 }" > "$target"
  chmod 755 "$target"
  echo "  $target${2:+ (= $NAME $2)}"
}
wrapper "$NAME"
for alias in $ALIASES; do wrapper "${alias%%=*}" "${alias#*=}"; done

# (re)install when missing, when asked (GCP_BROKER_SRC), or when too old for dev sessions (--git-only)
if ! command -v gcp-broker >/dev/null 2>&1 || [ -n "${GCP_BROKER_SRC:-}" ] \
   || ! gcp-broker serve --help 2>/dev/null | grep -q -- --git-only; then
  echo "gcp-broker -> uv tool"
  uv tool install --quiet --force "${GCP_BROKER_SRC:-git+https://github.com/nillebco/gcp-broker}"
fi

if [ -d "$here/tenants" ]; then
  mkdir -p "$HOME/.config/gcp-broker/tenants" && chmod 700 "$HOME/.config/gcp-broker"
  cp "$here"/tenants/*.yaml "$HOME/.config/gcp-broker/tenants/"
  echo "tenants -> ~/.config/gcp-broker/tenants ($(cd "$here/tenants" && ls | tr '\n' ' '))"
fi

if [ -f "$HOME/.config/$NAME/varda.toml" ] || [ -d "$here/tenants" ]; then
  "$share/bin/vsh" render
fi

cat <<EOF

Next:
  $NAME image                          # once: build the box image, load it into msb
  $NAME bootstrap                      # first run: default harness, box mode, broker policy, cloud tenant
  $NAME setup you@company.com          # or directly: per cloud identity (Google or Microsoft/Azure)
  $NAME dev "task"  /  $NAME infra "task"  /  $NAME office "task"
EOF
