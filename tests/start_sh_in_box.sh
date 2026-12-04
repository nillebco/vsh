#!/bin/sh
# box/start.sh under dash, in the box image, with fake agents: project secrets in the agent's
# instructions, varda's MITM task CA in the system store. Runs INSIDE the container:
#
#   c=$(docker create vsh-agents:latest dash /tests/start_sh_in_box.sh)
#   docker cp box/. "$c":/opt/vsh && docker cp tests/. "$c":/tests && docker start -a "$c"; docker rm -f "$c"
set -u
fail=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fail=1; }
check() { if eval "$2"; then ok "$1"; else ko "$1"; fi; }

command -v dash >/dev/null || { echo "no dash"; exit 2; }
fake=/tmp/fakebin; mkdir -p "$fake"
for agent in claude codex; do
  cat > "$fake/$agent" <<FAKE
#!/bin/sh
[ "\$1" = mcp ] && exit 0
{ echo "ARGV $agent \$*"; env | sort; } > /tmp/agent.out
FAKE
  chmod 755 "$fake/$agent"
done
export PATH="$fake:$PATH"
mkdir -p /work/proj
sys_ca=/usr/local/share/ca-certificates/varda-task-ca.crt

# a task CA and a leaf it signs, as varda's injector would mint for a secret host
mkdir -p /home/agent /tmp/pki && cd /tmp/pki || exit 2
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 1 -subj "/CN=varda task CA test" \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr -subj "/CN=fp.example.com" >/dev/null 2>&1
openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out leaf.pem -days 1 >/dev/null 2>&1
cp ca.pem /home/agent/varda-task-ca.pem
cd /

run() {  # run [env assignments...]: start.sh under dash, fresh agent homes
  rm -rf /tmp/home /tmp/agent.out; mkdir -p /tmp/home
  env CLAUDE_CONFIG_DIR=/tmp/home/claude CODEX_HOME=/tmp/home/codex VSH_MODE=dev "$@" \
    dash /opt/vsh/start.sh /work/proj > /tmp/start.log 2>&1
}

echo "-- 1. secrets and the MITM CA (root)"
check "leaf not trusted by the system store before" "! openssl verify -CAfile /etc/ssl/certs/ca-certificates.crt /tmp/pki/leaf.pem >/dev/null 2>&1"
run VSH_SECRETS="FIELDPULSE:reverse GH:mitm" NODE_EXTRA_CA_CERTS=/home/agent/varda-task-ca.pem
check "agent started" "grep -q '^ARGV claude' /tmp/agent.out"
check "CA installed message" "grep -q 'task CA installed in the system store' /tmp/start.log"
check "leaf trusted by the system store" "openssl verify -CAfile /etc/ssl/certs/ca-certificates.crt /tmp/pki/leaf.pem >/dev/null 2>&1"
check "instructions: reverse" "grep -qF '\$FIELDPULSE_BASE_URL' /tmp/home/claude/CLAUDE.md"
check "instructions: mitm" "grep -qF '\$GH holds a placeholder' /tmp/home/claude/CLAUDE.md"
check "codex gets the same instructions" "cmp -s /tmp/home/claude/CLAUDE.md /tmp/home/codex/AGENTS.md"
check "VSH_SECRETS not left for the agent" "! grep -q '^VSH_SECRETS=' /tmp/agent.out"
check "secrets logged by name" "grep -q 'project secrets (injected by varda): FIELDPULSE:reverse GH:mitm' /tmp/start.log"

echo "-- 2. next session without MITM: the stale CA leaves the store"
run
check "agent started" "grep -q '^ARGV claude' /tmp/agent.out"
check "stale CA file removed" "[ ! -e $sys_ca ]"
check "leaf no longer trusted" "! openssl verify -CAfile /etc/ssl/certs/ca-certificates.crt /tmp/pki/leaf.pem >/dev/null 2>&1"
check "no secrets section" "! grep -q 'Project secrets' /tmp/home/claude/CLAUDE.md"

echo "-- 3. NODE_EXTRA_CA_CERTS that is not varda's: ignored"
run NODE_EXTRA_CA_CERTS=/tmp/pki/ca.pem
check "not installed" "[ ! -e $sys_ca ] && ! grep -q 'task CA' /tmp/start.log"

echo "-- 4. varda's CA path but no file: nothing, no error"
run NODE_EXTRA_CA_CERTS=/home/agent/missing/varda-task-ca.pem
check "agent started" "grep -q '^ARGV claude' /tmp/agent.out"
check "not installed" "[ ! -e $sys_ca ]"

echo "-- 5. not root: a warning, the session still starts"
id agent >/dev/null 2>&1 || useradd -m agent2 >/dev/null 2>&1
user=$(id -un agent 2>/dev/null || echo agent2)
chmod 755 /home/agent; chmod 644 /home/agent/varda-task-ca.pem
rm -rf /tmp/home /tmp/agent.out; mkdir -p /tmp/home; chown "$user" /tmp/home; chmod 777 /work/proj
su "$user" -s /bin/sh -c "PATH=$fake:\$PATH CLAUDE_CONFIG_DIR=/tmp/home/claude CODEX_HOME=/tmp/home/codex NODE_EXTRA_CA_CERTS=/home/agent/varda-task-ca.pem dash /opt/vsh/start.sh /work/proj" > /tmp/start.log 2>&1
check "agent started" "grep -q '^ARGV claude' /tmp/agent.out"
check "warning" "grep -q 'could not install varda' /tmp/start.log"
check "not installed" "[ ! -e $sys_ca ]"

echo "-- 6. VSH_ENV_B64 still exported"
run VSH_ENV_B64="$(printf 'export LOG_LEVEL=debug\n' | base64 | tr -d '\n')"
check "env exported to the agent" "grep -q '^LOG_LEVEL=debug' /tmp/agent.out"

echo "-- 7. npm registry token: a placeholder reference in the user npmrc, rewritten every session"
export HOME=/tmp/npmhome; rm -rf "$HOME"; mkdir -p "$HOME"
printf 'fund=false\n' > "$HOME/.npmrc"
run VSH_SECRETS="NODE_AUTH_TOKEN:mitm:npm=npm.pkg.github.com,npm.example.com GH:mitm"
check "agent started" "grep -q '^ARGV claude' /tmp/agent.out"
check "npmrc references the placeholder" "grep -qxF '//npm.pkg.github.com/:_authToken=\${NODE_AUTH_TOKEN}' \$HOME/.npmrc"
check "one line per host" "grep -qxF '//npm.example.com/:_authToken=\${NODE_AUTH_TOKEN}' \$HOME/.npmrc"
check "only npm secrets get a line" "! grep -q 'GH' \$HOME/.npmrc"
check "user settings kept" "grep -qx 'fund=false' \$HOME/.npmrc"
check "instructions: npm" "grep -q 'NODE_AUTH_TOKEN holds a placeholder.*npm already sends it to npm.pkg.github.com, npm.example.com' /tmp/home/claude/CLAUDE.md"
check "instructions: no fnox here" "grep -q 'No password manager here' /tmp/home/claude/CLAUDE.md"
# What npm sends: a fake registry on npm.pkg.github.com:80 (this container's /etc/hosts) logs the
# Authorization header; varda's injector expects `Bearer <placeholder>` (its default header).
cat > /tmp/registry.py <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open("/tmp/registry.log", "a").write(f"{self.path} {self.headers.get('Authorization')}\n")
        self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", 80), H).serve_forever()
PY
echo "127.0.0.1 npm.pkg.github.com" >> /etc/hosts
python3 /tmp/registry.py & registry=$!
sleep 1
(cd /work/proj && NODE_AUTH_TOKEN=vplaceholder_x timeout 60 npm view @scope/pkg version \
   --registry http://npm.pkg.github.com/ --fetch-retries=0 >/dev/null 2>&1)
kill "$registry" 2>/dev/null
check "npm sends Authorization: Bearer <placeholder>" "grep -q 'Bearer vplaceholder_x\$' /tmp/registry.log"
run VSH_SECRETS="NODE_AUTH_TOKEN:mitm:npm=npm.pkg.github.com"
check "no duplicate block" "[ \"\$(grep -c '_authToken' \$HOME/.npmrc)\" = 1 ]"
run
check "next session without it: block removed" "! grep -q '_authToken\|vsh' \$HOME/.npmrc"
check "user settings still kept" "grep -qx 'fund=false' \$HOME/.npmrc"
check "npm still works without NODE_AUTH_TOKEN" "(cd /work/proj && npm config get fund >/dev/null 2>&1)"
printf 'fund=false' > "$HOME/.npmrc"   # no final newline
run VSH_SECRETS="NODE_AUTH_TOKEN:mitm:npm=npm.pkg.github.com"
check "no final newline: user line kept intact" "grep -qx 'fund=false' \$HOME/.npmrc"
run
check "no final newline: block removed next session" "! grep -q '_authToken\|vsh' \$HOME/.npmrc"
printf 'a=1\n# >>> vsh: npm registry tokens (rewritten every session) >>>\nfund=false\n' > "$HOME/.npmrc"
run
check "begin marker without end: user settings kept" "grep -qx 'fund=false' \$HOME/.npmrc"

if [ "$fail" = 0 ]; then echo "ALL OK"; else echo "--- last start.log"; cat /tmp/start.log; exit 1; fi
