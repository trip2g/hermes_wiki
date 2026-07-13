#!/bin/sh
# hermes_wiki installer — a self-hosted "site-agent" in two containers.
#
#   trip2g  — your notes, published as a public HTML site (open source: github.com/trip2g/trip2g)
#   hermes  — the LLM agent (NousResearch) that writes those notes and builds pages;
#             its brain is YOUR OpenAI Codex subscription (~/.codex/auth.json)
#
# One command on a fresh Ubuntu server:
#
#   curl -fsSL https://raw.githubusercontent.com/trip2g/hermes_wiki/main/install.sh | sh
#
# This script is meant to be read before you pipe it to sh. It:
#   - installs Docker + compose if missing
#   - generates local secrets (JWT secret, encryption key, agent token)
#   - converts YOUR codex auth.json into hermes' store form and loads it
#   - brings up both containers
#   - seeds the note vault + a page-building skill
#   - runs three acceptance checks and prints your public site URL
#
# It stores NO secrets in this repo. Everything sensitive is generated on your
# box and kept in $SITE_AGENT_DIR/.secrets (chmod 600). It is idempotent: run it
# again and it reuses existing secrets and only fixes what is missing.
#
# Configuration (all optional — env vars, or you will be prompted):
#   SITE_AGENT_DIR   install dir            (default: /opt/site-agent)
#   PORT             public HTTP port       (default: 8081)
#   SERVER_IP        public IP of this box  (default: auto-detected)
#   OWNER_EMAIL      your login email for trip2g
#   AUTH_JSON        path to your codex auth.json (default: ~/.codex/auth.json)
#   MODEL_SLUG       codex model slug       (default: gpt-5.5)
#   TELEGRAM_BOT_TOKEN  optional: chat with the agent over Telegram
#   ASSUME_YES=1     never prompt; fail if a required value is missing
#
set -eu

TRIP2G_IMAGE="ghcr.io/trip2g/trip2g:latest"
HERMES_IMAGE="nousresearch/hermes-agent:v2026.6.5@sha256:9ad3b04ec916ea2c2da22358fd43b024c788d74073210695af88bfc2e63869b4"

SITE_AGENT_DIR="${SITE_AGENT_DIR:-/opt/site-agent}"
PORT="${PORT:-8081}"
MODEL_SLUG="${MODEL_SLUG:-gpt-5.5}"
ASSUME_YES="${ASSUME_YES:-}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"

# --- output helpers ---------------------------------------------------------
if [ -t 1 ]; then
  B=$(printf '\033[1m'); G=$(printf '\033[32m'); Y=$(printf '\033[33m')
  R=$(printf '\033[31m'); N=$(printf '\033[0m')
else
  B=; G=; Y=; R=; N=
fi
step() { printf '%s==>%s %s%s%s\n' "$G" "$N" "$B" "$*" "$N"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '%swarn:%s %s\n' "$Y" "$N" "$*" >&2; }
die()  { printf '%serror:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

ask() {
  # ask VAR "prompt" — read into VAR from the terminal, or fail under ASSUME_YES.
  _var=$1; _prompt=$2
  if [ -n "$ASSUME_YES" ]; then
    die "$_prompt (set it via env; ASSUME_YES is on so I will not prompt)"
  fi
  [ -r /dev/tty ] || die "$_prompt (no terminal to prompt on; pass it via env)"
  printf '%s: ' "$_prompt" > /dev/tty
  read -r _val < /dev/tty
  eval "$_var=\$_val"
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
      SUDO="sudo"
    else
      die "run as root (need to install Docker and write to $SITE_AGENT_DIR)"
    fi
  else
    SUDO=""
  fi
}

# --- 0. preflight -----------------------------------------------------------
step "Preflight"
require_root
for bin in curl openssl python3; do
  command -v "$bin" >/dev/null 2>&1 || die "missing required tool: $bin"
done
info "tools present: curl openssl python3"

# --- 1. Docker --------------------------------------------------------------
step "Docker + compose"
if ! command -v docker >/dev/null 2>&1; then
  info "docker not found — installing via get.docker.com"
  curl -fsSL https://get.docker.com | $SUDO sh
else
  info "docker already installed"
fi
if ! $SUDO docker compose version >/dev/null 2>&1; then
  die "docker compose v2 not available (need the 'docker compose' plugin)"
fi
DC="$SUDO docker compose"
info "compose: $($SUDO docker compose version | head -1)"

# --- 2. install dir + secrets ----------------------------------------------
step "Install dir and secrets"
$SUDO mkdir -p "$SITE_AGENT_DIR"
cd "$SITE_AGENT_DIR"
SECRETS="$SITE_AGENT_DIR/.secrets"
if [ -f "$SECRETS" ]; then
  info "reusing existing secrets ($SECRETS)"
else
  JWT_SECRET=$(openssl rand -hex 32)
  ENC_KEY=$(openssl rand -hex 16)   # exactly 32 hex chars = 16 bytes
  {
    echo "JWT_SECRET=$JWT_SECRET"
    echo "ENC_KEY=$ENC_KEY"
  } | $SUDO tee "$SECRETS" >/dev/null
  $SUDO chmod 600 "$SECRETS"
  info "generated JWT_SECRET + ENC_KEY -> $SECRETS"
fi
# shellcheck disable=SC1090
. "$SECRETS"

# --- 3. inputs --------------------------------------------------------------
step "Inputs"
if [ -z "${SERVER_IP:-}" ]; then
  SERVER_IP=$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)
  [ -n "$SERVER_IP" ] || SERVER_IP=$(curl -fsS --max-time 8 https://ifconfig.me 2>/dev/null || true)
  [ -n "$SERVER_IP" ] || ask SERVER_IP "Public IP of this server"
fi
info "server IP: $SERVER_IP"
if [ -z "${OWNER_EMAIL:-}" ]; then
  ask OWNER_EMAIL "Your email (login for trip2g)"
fi
info "owner email: $OWNER_EMAIL"
info "public port: $PORT"

# codex auth.json
AUTH_JSON="${AUTH_JSON:-}"
if [ -z "$AUTH_JSON" ] && [ -r "$HOME/.codex/auth.json" ]; then
  AUTH_JSON="$HOME/.codex/auth.json"
fi
if [ -z "$AUTH_JSON" ] || [ ! -r "$AUTH_JSON" ]; then
  info "hermes' brain is your codex subscription. Run 'codex login' on your"
  info "laptop, then copy ~/.codex/auth.json to this server."
  ask AUTH_JSON "Path to your codex auth.json on this server"
fi
[ -r "$AUTH_JSON" ] || die "cannot read auth.json at: $AUTH_JSON"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert "tokens" in d' "$AUTH_JSON" 2>/dev/null \
  || die "$AUTH_JSON does not look like a codex auth.json (no \"tokens\" field)"
info "codex auth.json: $AUTH_JSON (valid)"

# --- 4. agent token for trip2g ---------------------------------------------
step "Agent token (JWT HS256)"
if [ -z "${TRIP2G_TOKEN:-}" ]; then
  TRIP2G_TOKEN=$(python3 - "$JWT_SECRET" <<'PY'
import base64, hashlib, hmac, json, sys, time
def b64(b): return base64.urlsafe_b64encode(b).rstrip(b"=")
h = b64(json.dumps({"alg":"HS256","typ":"JWT"}).encode())
p = b64(json.dumps({"e":"agent","ae":True,"exp":int(time.time())+10*365*86400}).encode())
s = b64(hmac.new(sys.argv[1].encode(), h+b"."+p, hashlib.sha256).digest())
print((h+b"."+p+b"."+s).decode())
PY
)
  echo "TRIP2G_TOKEN=$TRIP2G_TOKEN" | $SUDO tee -a "$SECRETS" >/dev/null
  info "minted a 10-year agent token (revoke = rotate JWT_SECRET)"
else
  info "reusing existing agent token"
fi

# --- 5. docker-compose.yml --------------------------------------------------
step "Writing docker-compose.yml"
TG_LINE="# TELEGRAM_BOT_TOKEN: (set TELEGRAM_BOT_TOKEN and re-run to enable)"
[ -n "$TELEGRAM_BOT_TOKEN" ] && TG_LINE="TELEGRAM_BOT_TOKEN: \"$TELEGRAM_BOT_TOKEN\""
$SUDO tee "$SITE_AGENT_DIR/docker-compose.yml" >/dev/null <<YAML
services:
  trip2g:
    image: $TRIP2G_IMAGE
    restart: unless-stopped
    ports:
      - "$PORT:8081"
    environment:
      LISTEN_ADDR: 0.0.0.0:8081
      INTERNAL_LISTEN_ADDR: ":8082"
      PUBLIC_URL: http://$SERVER_IP:$PORT
      DB_FILE: /data/data.sqlite3
      STORAGE_BACKEND: local
      STORAGE_LOCAL_DIR: /data/storage
      OWNER_EMAIL: "$OWNER_EMAIL"
      JWT_SECRET: "$JWT_SECRET"
      DATA_ENCRYPTION_KEY: "$ENC_KEY"
      # Bare HTTP for now. Drop this once you put TLS in front (see README).
      USER_TOKEN_INSECURE: "true"
    volumes:
      - trip2g-data:/data

  hermes:
    image: $HERMES_IMAGE
    # Without a command the container starts an interactive REPL that exits
    # immediately with no TTY (crash loop). "gateway" is the long-running mode.
    command: ["gateway"]
    restart: unless-stopped
    depends_on:
      - trip2g
    environment:
      HERMES_HOME: /opt/data
      TRIP2G_URL: http://trip2g:8081
      TRIP2G_TOKEN: "$TRIP2G_TOKEN"
      PUBLIC_URL: http://$SERVER_IP:$PORT
      $TG_LINE
    volumes:
      - hermes-data:/opt/data

volumes:
  trip2g-data:
  hermes-data:
YAML
info "wrote $SITE_AGENT_DIR/docker-compose.yml"

step "Starting containers"
$DC up -d
info "waiting for trip2g to answer..."
i=0
until curl -sf "http://127.0.0.1:$PORT/" >/dev/null 2>&1; do
  i=$((i+1)); [ "$i" -gt 30 ] && die "trip2g did not come up on port $PORT (check: $DC logs trip2g)"
  sleep 2
done
info "trip2g is up on http://$SERVER_IP:$PORT"

# --- 6. brain: load codex auth into hermes ---------------------------------
step "Loading the brain (codex auth -> hermes store form)"
TMP_STORE=$(mktemp)
python3 - "$AUTH_JSON" > "$TMP_STORE" <<'PY'
import json, sys
src = json.load(open(sys.argv[1]))
store = {"version": 1, "active_provider": "openai-codex",
         "providers": {"openai-codex": {
             "tokens": src["tokens"],
             "last_refresh": src.get("last_refresh"),
             "auth_mode": src.get("auth_mode", "chatgpt")}}}
json.dump(store, sys.stdout)
PY
$DC cp "$TMP_STORE" hermes:/opt/data/auth.json
$DC exec -u root -T hermes chown 10000:10000 /opt/data/auth.json
$DC exec -u root -T hermes chmod 600 /opt/data/auth.json
rm -f "$TMP_STORE"
info "auth.json placed in hermes volume (owner uid 10000)"

$DC exec -T hermes hermes config set model.provider openai-codex >/dev/null
$DC exec -T hermes hermes config set model.model "$MODEL_SLUG" >/dev/null
$DC exec -T hermes hermes config set model.default "$MODEL_SLUG" >/dev/null
info "model set to $MODEL_SLUG"

# openai SDK streaming parser crashes on output=null from the codex backend.
$DC exec -u root -T hermes bash -c '
f=$(find /opt/hermes/.venv -path "*/openai/lib/_parsing/_responses.py" | head -1)
[ -n "$f" ] || { echo "SDK file not found" >&2; exit 1; }
sed -i "s/^    for output in response.output:/    for output in (response.output or []):/" "$f"
grep -q "response.output or \[\]" "$f" && echo SDK_PATCHED' \
  && info "patched openai SDK streaming parser" \
  || warn "could not confirm SDK patch (streaming replies may fail); re-run after image updates"

# --- 7. second brain: vault + skills ---------------------------------------
step "Seeding note vault + skills"
$DC exec -T hermes bash -c '
set -e
cd /opt/data
if [ ! -d secondbrain ] || [ -z "$(ls -A secondbrain 2>/dev/null)" ]; then
  CJ=$(mktemp); VZ=$(mktemp); ED=$(mktemp -d)
  curl -fsSL -c "$CJ" -X POST --data-urlencode "token=${TRIP2G_TOKEN}" "${TRIP2G_URL}/_system/hat" >/dev/null
  curl -fsSL -b "$CJ" "${TRIP2G_URL}/_system/onboarding-vault?enable_admin_graphql" -o "$VZ"
  python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$VZ" "$ED"
  mv "$ED/$(ls -1 "$ED" | head -1)" secondbrain
  rm -rf "$CJ" "$VZ" "$ED"
fi
mkdir -p secondbrain/daily secondbrain/wiki secondbrain/skills secondbrain/_layouts
cat > /opt/data/sync <<"EOF"
#!/bin/sh
# The graphql sync API key comes from the vault plugin config that the
# onboarding-vault ships. The HAT-JWT (TRIP2G_TOKEN) is only good for
# /_system/hat and downloading the vault; it is NOT a valid sync API key.
PLUGIN=$HERMES_HOME/secondbrain/.obsidian/plugins/trip2g/data.json
KEY=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]][0][sys.argv[3]])" $PLUGIN syncDirs apiKey 2>/dev/null)
[ -z "$KEY" ] && KEY="$TRIP2G_TOKEN"
ENDPOINT="$TRIP2G_URL/_system/graphql" TRIP2G_API_KEY="$KEY" \
  node "$HERMES_HOME/secondbrain/.obsidian/plugins/trip2g/trip2g-sync.mjs" --two-way "$HERMES_HOME/secondbrain" "$@"
EOF
chmod 755 /opt/data/sync
node --version >/dev/null && echo VAULT_READY'
info "vault downloaded and sync script installed"

# site-agent rules appended to the vault AGENTS.md (do not overwrite it).
$DC exec -T hermes bash -c 'grep -q "Site-agent rules" /opt/data/secondbrain/AGENTS.md 2>/dev/null || cat >> /opt/data/secondbrain/AGENTS.md <<EOF

## Site-agent rules (installed by setup)

- Diary: append every notable event or "write this down" request to
  /opt/data/secondbrain/daily/YYYY-MM-DD.md (today; "## HH:MM" sections).
  Durable knowledge goes in wiki/<topic>.md.
- After ANY note change, run in the terminal: /opt/data/sync
- A note with "free: true" in frontmatter is public: PUBLIC_URL/<path-without-.md>
- "make a page / landing" requests: follow skills/create-html-page.md and
  reply with the link PUBLIC_URL/<slug>.
EOF
sed -i "s|PUBLIC_URL|$PUBLIC_URL|g" /opt/data/secondbrain/AGENTS.md'

$DC exec -T hermes bash -c 'cat > /opt/data/secondbrain/skills/create-html-page.md <<"EOF"
# Skill: Create HTML Page

When the user asks for a page / landing (optionally with a design reference:
image, brief, style description), build it like this:

## Model
The HTML lives in `_layouts/<slug>.html`; the note `<slug>.md` is frontmatter
only (empty body — raw HTML in a note body is stripped).

## Steps
1. Slug: lowercase, words joined by underscore (`landing_page`, not `landing-page`).
2. File `_layouts/<slug>.html` — a full self-contained page: `<!DOCTYPE html>`,
   all CSS inline in `<style>`, no external dependencies. If given a design
   reference, follow it: palette, type hierarchy, grid, mood.
   Template vars available (Jet): `{{ note.Title() }}`,
   `{{ note.Description() }}`, `{{ note.M().GetString("key","default") }}`.
3. File `<slug>.md` — frontmatter only:
   ---
   layout: <slug>
   title: <title>
   slug: <slug>
   description: <one line>
   free: true
   ---
4. Run in the terminal: `/opt/data/sync`
5. Reply: "Done: {PUBLIC_URL}/<slug>".
EOF
sed -i "s|{PUBLIC_URL}|$PUBLIC_URL|g" /opt/data/secondbrain/skills/create-html-page.md'
info "installed create-html-page skill + diary rules"

# docker compose exec runs as root; hand the seeded vault back to uid 10000.
$DC exec -u root -T hermes chown -R 10000:10000 /opt/data/secondbrain /opt/data/sync
$DC exec -u hermes -T hermes /opt/data/sync >/dev/null 2>&1 || warn "first sync reported issues (check: $DC exec hermes /opt/data/sync)"
info "first sync done"

# --- 8. acceptance ----------------------------------------------------------
step "Acceptance checks"
PASS=0

if curl -sf "http://$SERVER_IP:$PORT/" >/dev/null 2>&1; then
  info "${G}ok${N}  trip2g serves HTTP"
  PASS=$((PASS+1))
else
  warn "trip2g did not answer on the public URL"
fi

BRAIN=$($DC exec -T hermes hermes chat -q "Reply with one word: working?" 2>/dev/null || true)
if [ -n "$BRAIN" ]; then
  info "${G}ok${N}  brain answered: $(printf '%s' "$BRAIN" | tr -d '\r' | tail -1)"
  PASS=$((PASS+1))
else
  warn "brain did not answer (check codex auth.json / model slug $MODEL_SLUG)"
fi

$DC exec -T hermes hermes chat -q \
  "Read /opt/data/secondbrain/AGENTS.md. Append a diary note: site-agent installed and working (frontmatter free: true). Then run /opt/data/sync in the terminal and show the output." >/dev/null 2>&1 || true
DAILY_SLUG=$(date +%F | tr - _)
if curl -sf "http://$SERVER_IP:$PORT/daily/$DAILY_SLUG" >/dev/null 2>&1; then
  info "${G}ok${N}  agent wrote and published a diary note (/daily/$DAILY_SLUG)"
  PASS=$((PASS+1))
else
  warn "diary note not published yet (agent may need a moment; retry the chat command)"
fi

echo
if [ "$PASS" -ge 2 ]; then
  step "${G}Done — $PASS/3 checks passed${N}"
else
  warn "only $PASS/3 checks passed — see warnings above"
fi

cat <<DONE

  Your site:      http://$SERVER_IP:$PORT
  Owner login:    $DC exec trip2g /trip2g login-link   (one-time URL, no SMTP needed)

  Talk to the agent:
    $DC exec hermes hermes chat -q "Make a page hello_world: dark background,
      big gradient heading Hello, one line saying an AI agent runs this site."
    -> then open  http://$SERVER_IP:$PORT/hello_world

  Telegram: set TELEGRAM_BOT_TOKEN in the environment and re-run this script;
  after that just message your bot ("write this down...", "make a page...").

  Files:    $SITE_AGENT_DIR/docker-compose.yml   (config)
            $SITE_AGENT_DIR/.secrets             (secrets, chmod 600 — keep private)

DONE
