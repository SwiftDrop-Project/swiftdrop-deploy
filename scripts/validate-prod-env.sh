#!/bin/sh
# Validates the EFFECTIVE SwiftDrop production configuration resolved by Docker Compose
# (accounting for shell environment overrides, dotenv quoting, whitespace, inline comments,
# and ${VAR} interpolation) without EVER printing secret values or sourcing .env.production.
#
# Usage:
#   ./scripts/validate-prod-env.sh [options] [env-file]
#
# Options:
#   --allow-demo          Permit optional demo/reduced settings (NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=false,
#                         ASSISTANT_PROVIDER=rules, or SEED_DEMO_USERS=true with strong DEMO_PASSWORD).
#                         Without --allow-demo, strict full-feature production mode is enforced.
#
# Exit codes:
#   0 = validation passed (0 errors)
#   1 = validation failed (1 or more errors)

set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH='' cd -- "${SCRIPT_DIR}/.." && pwd)
READER="${SCRIPT_DIR}/read-env-var.sh"
COMPOSE_FILE="${REPO_DIR}/docker-compose.prod.yml"

ALLOW_DEMO=0
ENV_FILE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --allow-demo)
      ALLOW_DEMO=1
      ;;
    -h|--help)
      sed -n '2,16p' "$0"
      exit 0
      ;;
    -*)
      echo "ERROR: Unknown option '$1'." >&2
      exit 1
      ;;
    *)
      if [ -n "$ENV_FILE" ]; then
        echo "ERROR: Unexpected extra argument '$1'." >&2
        exit 1
      fi
      ENV_FILE="$1"
      ;;
  esac
  shift
done

ENV_FILE="${ENV_FILE:-.env.production}"

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: Environment file '$ENV_FILE' not found." >&2
  echo "Copy .env.production.example to .env.production and fill in production values." >&2
  exit 1
fi

if [ ! -f "$COMPOSE_FILE" ]; then
  echo "ERROR: Missing compose file '$COMPOSE_FILE'." >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: 'docker' CLI is required to validate the effective Docker Compose configuration." >&2
  exit 1
fi

# Pick a verified working JSON runtime (Ubuntu 24.04 includes python3; fallback to python or node)
JSON_RUNNER=""
if command -v python3 >/dev/null 2>&1 && python3 -c "import json" >/dev/null 2>&1; then
  JSON_RUNNER="python3"
elif command -v python >/dev/null 2>&1 && python -c "import json" >/dev/null 2>&1; then
  JSON_RUNNER="python"
elif command -v node >/dev/null 2>&1 && node -e "JSON.parse('{}')" >/dev/null 2>&1; then
  JSON_RUNNER="node"
else
  echo "ERROR: python3 (or node) is required to inspect effective Docker Compose JSON configuration." >&2
  exit 1
fi

# Check raw env file for unescaped literal '$' inside secret values before Compose silently interpolates them
raw_dollar_errors=0
if [ -f "$READER" ]; then
  for k in \
    POSTGRES_PASSWORD DB_APP_PASSWORD RABBITMQ_PASSWORD \
    JWT_SECRET VERIFICATION_CODE_SECRET WEBHOOK_ENCRYPTION_KEY \
    ADMIN_PASSWORD DEMO_PASSWORD MAIL_PASSWORD \
    GOOGLE_CLIENT_SECRET CLOUDINARY_URL GEMINI_API_KEY
  do
    raw_val=$(sh "$READER" --file-only "$ENV_FILE" "$k" 2>/dev/null || true)
    case "$raw_val" in
      *'$'*)
        echo "ERROR: $k in '$ENV_FILE' contains a literal '\$' character, which Docker Compose interpolates." >&2
        raw_dollar_errors=$((raw_dollar_errors + 1))
        ;;
    esac
  done
fi

# Resolve the EXACT effective Docker Compose configuration in memory (never written to disk, never printed).
# First verify docker compose succeeds; stderr contains only missing-variable names/messages, never secrets.
err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT HUP INT TERM

if ! docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config --quiet 2>"$err_file"; then
  echo "ERROR: Docker Compose failed to resolve effective configuration:" >&2
  cat "$err_file" >&2
  exit 1
fi

if [ "$JSON_RUNNER" = "node" ]; then
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config --format json 2>/dev/null | \
  ALLOW_DEMO="$ALLOW_DEMO" RAW_DOLLAR_ERRORS="$raw_dollar_errors" node -e '
const fs = require("fs");
const allowDemo = process.env.ALLOW_DEMO === "1";
let errors = Number(process.env.RAW_DOLLAR_ERRORS || "0");
let warnings = 0;

function err(msg) { console.error("ERROR: " + msg); errors++; }
function warn(msg) { console.error("WARNING: " + msg); warnings++; }
function info(msg) { console.log("INFO: " + msg); }

const cfg = JSON.parse(fs.readFileSync(0, "utf8"));
const pg = (cfg.services?.postgres?.environment) || {};
const rmq = (cfg.services?.rabbitmq?.environment) || {};
const be = (cfg.services?.backend?.environment) || {};
const fe = (cfg.services?.frontend?.build?.args) || {};
const caddy = (cfg.services?.caddy?.environment) || {};

const str = (obj, k) => (obj[k] === undefined || obj[k] === null) ? "" : String(obj[k]);

const weakSet = new Set([
  "", "change-me", "change-me-123", "Demo12345", "password", "password123",
  "admin", "admin123", "swiftdrop", "secret", "changeme"
]);
function isWeak(v) {
  if (!v || weakSet.has(v)) return true;
  if (/^(CHANGE_ME|REPLACE_ME|YOUR_)/.test(v)) return true;
  if (/^<.*>$/.test(v)) return true;
  return false;
}
function checkSecret(name, val, minLen) {
  if (!val) { err(`${name} is required and cannot be empty.`); return; }
  if (isWeak(val)) err(`${name} uses a weak or placeholder value.`);
  if (val.length < minLen) err(`${name} must be at least ${minLen} characters long.`);
}
function isEmailLike(v) { return /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(v); }
function isMailFromLike(v) {
  const m = v.match(/<([^>]+)>/);
  return isEmailLike(m ? m[1].trim() : v.trim());
}

// 1. PostgreSQL least-privilege & parity
const pgDb = str(pg, "POSTGRES_DB");
const pgUser = str(pg, "POSTGRES_USER");
const pgPass = str(pg, "POSTGRES_PASSWORD");
const appUser = str(pg, "DB_APP_USER");
const appPass = str(pg, "DB_APP_PASSWORD");
const beDbUrl = str(be, "DB_URL");
const beDbUser = str(be, "DB_USER");
const beDbPass = str(be, "DB_PASSWORD");

if (!pgDb) err("POSTGRES_DB is required.");
if (!pgUser) err("POSTGRES_USER is required.");
if (!appUser) err("DB_APP_USER is required.");
if (pgUser && appUser && pgUser === appUser) err("DB_APP_USER must be distinct from superuser POSTGRES_USER.");
if (appUser && !/^[A-Za-z_][A-Za-z0-9_]*$/.test(appUser)) err("DB_APP_USER must be a valid PostgreSQL identifier.");
checkSecret("POSTGRES_PASSWORD", pgPass, 16);
checkSecret("DB_APP_PASSWORD", appPass, 16);
if (pgPass && appPass && pgPass === appPass) err("DB_APP_PASSWORD must be distinct from POSTGRES_PASSWORD.");
if (beDbUser !== appUser) err("Effective backend DB_USER does not match postgres DB_APP_USER.");
if (beDbPass !== appPass) err("Effective backend DB_PASSWORD does not match postgres DB_APP_PASSWORD.");
if (pgDb && beDbUrl !== `jdbc:postgresql://postgres:5432/${pgDb}`) err("Effective backend DB_URL does not match postgres POSTGRES_DB.");

// 2. RabbitMQ parity & strength
const rmqUser = str(rmq, "RABBITMQ_DEFAULT_USER");
const rmqPass = str(rmq, "RABBITMQ_DEFAULT_PASS");
if (!rmqUser) err("RABBITMQ_USER is required.");
checkSecret("RABBITMQ_PASSWORD", rmqPass, 16);
if (str(be, "RABBITMQ_USER") !== rmqUser || str(be, "RABBITMQ_PASSWORD") !== rmqPass) {
  err("Effective backend RabbitMQ credentials do not match rabbitmq container credentials.");
}

// 3. Domain, HTTPS, and same-origin URL consistency
const site = str(caddy, "SITE_ADDRESS");
const caddyEmail = str(caddy, "CADDY_EMAIL");
const frontendUrl = str(be, "FRONTEND_URL");
const apiUrl = str(fe, "NEXT_PUBLIC_API_URL");

if (!site) err("SITE_ADDRESS is required.");
else {
  if (/^https?:\/\//.test(site)) err("SITE_ADDRESS must be a bare domain without http:// or https://.");
  if (/[\/\s]/.test(site)) err("SITE_ADDRESS must not contain slashes or spaces.");
  if (/^(localhost|127\.0\.0\.1|0\.0\.0\.0)(:|$)/.test(site)) err("SITE_ADDRESS must not reference localhost/loopback in production.");
  if (!site.includes(".")) err("SITE_ADDRESS must be a fully qualified domain name.");
}
if (!isEmailLike(caddyEmail)) err("CADDY_EMAIL must be a valid email address.");
if (!frontendUrl.startsWith("https://")) err("FRONTEND_URL must start with https:// in production.");
if (frontendUrl.endsWith("/")) err("FRONTEND_URL must not have a trailing slash.");
if (/localhost|127\.0\.0\.1/.test(frontendUrl)) err("FRONTEND_URL must not reference localhost in production.");
if (site && frontendUrl && frontendUrl !== `https://${site}`) err(`FRONTEND_URL must equal "https://${site}" (matches SITE_ADDRESS).`);
if (frontendUrl && apiUrl !== `${frontendUrl}/api/v1`) err(`NEXT_PUBLIC_API_URL must equal "${frontendUrl}/api/v1" for same-origin Caddy routing.`);

// 4. Security, cookies, headers, Flyway, encryption keys
const jwtSecret = str(be, "JWT_SECRET");
const verSecret = str(be, "VERIFICATION_CODE_SECRET");
const whKey = str(be, "WEBHOOK_ENCRYPTION_KEY");
checkSecret("JWT_SECRET", jwtSecret, 32);
if (verSecret) {
  checkSecret("VERIFICATION_CODE_SECRET", verSecret, 32);
} else {
  info("VERIFICATION_CODE_SECRET is empty: backend will derive it from JWT_SECRET (preserve Neon effective key if migrating).");
}
checkSecret("WEBHOOK_ENCRYPTION_KEY", whKey, 32);
if (whKey && jwtSecret && whKey === jwtSecret) {
  info("Effective WEBHOOK_ENCRYPTION_KEY inherits JWT_SECRET (preserve Neon effective key if migrating).");
}
if (str(be, "COOKIE_SECURE") !== "true") err("Effective COOKIE_SECURE must be true in production.");
if (str(be, "SERVER_FORWARD_HEADERS_STRATEGY") !== "native") err("Effective SERVER_FORWARD_HEADERS_STRATEGY must be native.");
if (str(be, "SPRING_FLYWAY_IGNORE_MIGRATION_PATTERNS") !== "") err("Effective SPRING_FLYWAY_IGNORE_MIGRATION_PATTERNS must be empty for strict Flyway validation.");

// 5. Admin & demo seeding
if (!isEmailLike(str(be, "ADMIN_EMAIL"))) err("ADMIN_EMAIL must be a valid email address.");
checkSecret("ADMIN_PASSWORD", str(be, "ADMIN_PASSWORD"), 12);
const seedDemo = str(be, "SEED_DEMO_USERS");
if (seedDemo === "true") {
  if (!allowDemo) err("SEED_DEMO_USERS=true is blocked in strict production mode (pass --allow-demo only when demo accounts are explicitly requested).");
  else {
    warn("SEED_DEMO_USERS=true permitted via --allow-demo.");
    checkSecret("DEMO_PASSWORD", str(be, "DEMO_PASSWORD"), 12);
  }
} else if (seedDemo !== "false") {
  err("SEED_DEMO_USERS must be true or false.");
}

// 6. Background workers & webhook protections
if (str(be, "SWIFTDROP_OUTBOX_RELAY_ENABLED") !== "true") err("Effective SWIFTDROP_OUTBOX_RELAY_ENABLED must be true in production.");
if (str(be, "SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED") !== "true") err("Effective SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED must be true in production.");
if (str(be, "SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED") !== "true") err("Effective SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED must be true in production.");
if (str(be, "SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED") !== "true") err("Effective SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED must be true in production.");
if (str(be, "SWIFTDROP_WEBHOOKS_ALLOW_INSECURE_URLS") !== "false") err("Effective SWIFTDROP_WEBHOOKS_ALLOW_INSECURE_URLS must be false in production.");

// 7. SMTP
const mailHost = str(be, "MAIL_HOST");
const mailPort = str(be, "MAIL_PORT");
const mailFrom = str(be, "MAIL_FROM");
const mailAuth = str(be, "MAIL_SMTP_AUTH");
const mailStarttls = str(be, "MAIL_STARTTLS");
if (!mailHost) err("MAIL_HOST is required.");
if (!/^\d+$/.test(mailPort) || Number(mailPort) < 1 || Number(mailPort) > 65535) err("MAIL_PORT must be a numeric TCP port (1-65535).");
if (!isMailFromLike(mailFrom)) err("MAIL_FROM must contain a valid email address (e.g. SwiftDrop <team@gmail.com>).");
if (str(be, "MAIL_DEBUG") !== "false") err("Effective MAIL_DEBUG must be false in production.");
if (mailAuth === "true") {
  if (!str(be, "MAIL_USERNAME") || isWeak(str(be, "MAIL_USERNAME"))) err("MAIL_USERNAME is required when MAIL_SMTP_AUTH=true.");
  if (!str(be, "MAIL_PASSWORD") || isWeak(str(be, "MAIL_PASSWORD"))) err("MAIL_PASSWORD is required and must not be a placeholder when MAIL_SMTP_AUTH=true.");
}
if (mailPort === "587" && mailStarttls !== "true") err("MAIL_STARTTLS must be true on SMTP port 587.");

// 8. Proof-of-delivery storage (Cloudinary)
const proofProv = str(be, "PROOF_STORAGE_PROVIDER");
const cloudUrl = str(be, "CLOUDINARY_URL");
if (proofProv !== "cloudinary") err("Effective PROOF_STORAGE_PROVIDER must be cloudinary in production.");
if (!/^cloudinary:\/\/[^:@\s<>]+:[^:@\s<>]+@[^@\s<>]+$/.test(cloudUrl)) {
  err("Effective CLOUDINARY_URL must match cloudinary://<api_key>:<api_secret>@<cloud_name> without placeholders.");
}

// 9. Google OAuth (mandatory in strict full-feature production mode; optional only with --allow-demo)
const gEnabled = str(fe, "NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED");
const gId = str(be, "GOOGLE_CLIENT_ID");
const gSec = str(be, "GOOGLE_CLIENT_SECRET");
if (gEnabled === "true") {
  if (!gId || isWeak(gId)) err("GOOGLE_CLIENT_ID is required when NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true.");
  if (!gSec || isWeak(gSec)) err("GOOGLE_CLIENT_SECRET is required when NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true.");
} else if (gEnabled === "false") {
  if (gId || gSec) err("GOOGLE_CLIENT_ID/GOOGLE_CLIENT_SECRET are set while NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=false.");
  if (!allowDemo) err("NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED must be true in full-feature production mode (pass --allow-demo to allow disabled Google login).");
  else warn("Google login is disabled (permitted via --allow-demo).");
} else {
  err("NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED must be true or false.");
}

// 10. AI Assistant (Gemini mandatory in strict full-feature production mode; rules allowed only with --allow-demo)
const aProv = str(be, "ASSISTANT_PROVIDER");
const gKey = str(be, "GEMINI_API_KEY");
if (aProv === "gemini") {
  if (!gKey || isWeak(gKey)) err("GEMINI_API_KEY is required when ASSISTANT_PROVIDER=gemini.");
} else if (aProv === "rules") {
  if (!allowDemo) err("ASSISTANT_PROVIDER must be gemini in full-feature production mode (pass --allow-demo to allow rules-only assistant).");
  else warn("ASSISTANT_PROVIDER=rules selected (permitted via --allow-demo).");
} else {
  err("ASSISTANT_PROVIDER must be gemini or rules.");
}

if (errors > 0) {
  console.error(`Validation FAILED with ${errors} error(s) and ${warnings} warning(s).`);
  process.exit(1);
}
console.log(`Validation PASSED with 0 errors and ${warnings} warning(s).`);
'
else
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config --format json 2>/dev/null | \
  ALLOW_DEMO="$ALLOW_DEMO" RAW_DOLLAR_ERRORS="$raw_dollar_errors" "$JSON_RUNNER" -c '
import json, os, re, sys

allow_demo = os.environ.get("ALLOW_DEMO") == "1"
errors = int(os.environ.get("RAW_DOLLAR_ERRORS", "0"))
warnings = 0

def err(msg):
    global errors
    sys.stderr.write(f"ERROR: {msg}\n")
    errors += 1

def warn(msg):
    global warnings
    sys.stderr.write(f"WARNING: {msg}\n")
    warnings += 1

def info(msg):
    sys.stdout.write(f"INFO: {msg}\n")

cfg = json.load(sys.stdin)
services = cfg.get("services", {})
pg = services.get("postgres", {}).get("environment", {}) or {}
rmq = services.get("rabbitmq", {}).get("environment", {}) or {}
be = services.get("backend", {}).get("environment", {}) or {}
fe = (services.get("frontend", {}).get("build", {}) or {}).get("args", {}) or {}
caddy = services.get("caddy", {}).get("environment", {}) or {}

def sval(d, k):
    v = d.get(k)
    return "" if v is None else str(v)

WEAK = {
    "", "change-me", "change-me-123", "Demo12345", "password", "password123",
    "admin", "admin123", "swiftdrop", "secret", "changeme",
}

def is_weak(v):
    if not v or v in WEAK:
        return True
    if re.match(r"^(CHANGE_ME|REPLACE_ME|YOUR_)", v):
        return True
    if re.match(r"^<.*>$", v):
        return True
    return False

def check_secret(name, val, min_len):
    if not val:
        err(f"{name} is required and cannot be empty.")
        return
    if is_weak(val):
        err(f"{name} uses a weak or placeholder value.")
    if len(val) < min_len:
        err(f"{name} must be at least {min_len} characters long.")

def is_email(v):
    return bool(re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", v))

def is_mail_from(v):
    m = re.search(r"<([^>]+)>", v)
    return is_email((m.group(1) if m else v).strip())

# 1. PostgreSQL least-privilege & parity
pg_db = sval(pg, "POSTGRES_DB")
pg_user = sval(pg, "POSTGRES_USER")
pg_pass = sval(pg, "POSTGRES_PASSWORD")
app_user = sval(pg, "DB_APP_USER")
app_pass = sval(pg, "DB_APP_PASSWORD")
be_db_url = sval(be, "DB_URL")
be_db_user = sval(be, "DB_USER")
be_db_pass = sval(be, "DB_PASSWORD")

if not pg_db: err("POSTGRES_DB is required.")
if not pg_user: err("POSTGRES_USER is required.")
if not app_user: err("DB_APP_USER is required.")
if pg_user and app_user and pg_user == app_user:
    err("DB_APP_USER must be distinct from superuser POSTGRES_USER.")
if app_user and not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", app_user):
    err("DB_APP_USER must be a valid PostgreSQL identifier.")
check_secret("POSTGRES_PASSWORD", pg_pass, 16)
check_secret("DB_APP_PASSWORD", app_pass, 16)
if pg_pass and app_pass and pg_pass == app_pass:
    err("DB_APP_PASSWORD must be distinct from POSTGRES_PASSWORD.")
if be_db_user != app_user:
    err("Effective backend DB_USER does not match postgres DB_APP_USER.")
if be_db_pass != app_pass:
    err("Effective backend DB_PASSWORD does not match postgres DB_APP_PASSWORD.")
if pg_db and be_db_url != f"jdbc:postgresql://postgres:5432/{pg_db}":
    err("Effective backend DB_URL does not match postgres POSTGRES_DB.")

# 2. RabbitMQ parity & strength
rmq_user = sval(rmq, "RABBITMQ_DEFAULT_USER")
rmq_pass = sval(rmq, "RABBITMQ_DEFAULT_PASS")
if not rmq_user: err("RABBITMQ_USER is required.")
check_secret("RABBITMQ_PASSWORD", rmq_pass, 16)
if sval(be, "RABBITMQ_USER") != rmq_user or sval(be, "RABBITMQ_PASSWORD") != rmq_pass:
    err("Effective backend RabbitMQ credentials do not match rabbitmq container credentials.")

# 3. Domain, HTTPS, and same-origin URL consistency
site = sval(caddy, "SITE_ADDRESS")
caddy_email = sval(caddy, "CADDY_EMAIL")
frontend_url = sval(be, "FRONTEND_URL")
api_url = sval(fe, "NEXT_PUBLIC_API_URL")

if not site:
    err("SITE_ADDRESS is required.")
else:
    if re.match(r"^https?://", site):
        err("SITE_ADDRESS must be a bare domain without http:// or https://.")
    if re.search(r"[/\s]", site):
        err("SITE_ADDRESS must not contain slashes or spaces.")
    if re.match(r"^(localhost|127\.0\.0\.1|0\.0\.0\.0)(:|$)", site):
        err("SITE_ADDRESS must not reference localhost/loopback in production.")
    if "." not in site:
        err("SITE_ADDRESS must be a fully qualified domain name.")

if not is_email(caddy_email):
    err("CADDY_EMAIL must be a valid email address.")
if not frontend_url.startswith("https://"):
    err("FRONTEND_URL must start with https:// in production.")
if frontend_url.endswith("/"):
    err("FRONTEND_URL must not have a trailing slash.")
if re.search(r"localhost|127\.0\.0\.1", frontend_url):
    err("FRONTEND_URL must not reference localhost in production.")
if site and frontend_url and frontend_url != f"https://{site}":
    err(f"FRONTEND_URL must equal \"https://{site}\" (matches SITE_ADDRESS).")
if frontend_url and api_url != f"{frontend_url}/api/v1":
    err(f"NEXT_PUBLIC_API_URL must equal \"{frontend_url}/api/v1\" for same-origin Caddy routing.")

# 4. Security, cookies, headers, Flyway, encryption keys
jwt_secret = sval(be, "JWT_SECRET")
ver_secret = sval(be, "VERIFICATION_CODE_SECRET")
wh_key = sval(be, "WEBHOOK_ENCRYPTION_KEY")
check_secret("JWT_SECRET", jwt_secret, 32)
if ver_secret:
    check_secret("VERIFICATION_CODE_SECRET", ver_secret, 32)
else:
    info("VERIFICATION_CODE_SECRET is empty: backend will derive it from JWT_SECRET (preserve Neon effective key if migrating).")
check_secret("WEBHOOK_ENCRYPTION_KEY", wh_key, 32)
if wh_key and jwt_secret and wh_key == jwt_secret:
    info("Effective WEBHOOK_ENCRYPTION_KEY inherits JWT_SECRET (preserve Neon effective key if migrating).")
if sval(be, "COOKIE_SECURE") != "true":
    err("Effective COOKIE_SECURE must be true in production.")
if sval(be, "SERVER_FORWARD_HEADERS_STRATEGY") != "native":
    err("Effective SERVER_FORWARD_HEADERS_STRATEGY must be native.")
if sval(be, "SPRING_FLYWAY_IGNORE_MIGRATION_PATTERNS") != "":
    err("Effective SPRING_FLYWAY_IGNORE_MIGRATION_PATTERNS must be empty for strict Flyway validation.")

# 5. Admin & demo seeding
if not is_email(sval(be, "ADMIN_EMAIL")):
    err("ADMIN_EMAIL must be a valid email address.")
check_secret("ADMIN_PASSWORD", sval(be, "ADMIN_PASSWORD"), 12)
seed_demo = sval(be, "SEED_DEMO_USERS")
if seed_demo == "true":
    if not allow_demo:
        err("SEED_DEMO_USERS=true is blocked in strict production mode (pass --allow-demo only when demo accounts are explicitly requested).")
    else:
        warn("SEED_DEMO_USERS=true permitted via --allow-demo.")
        check_secret("DEMO_PASSWORD", sval(be, "DEMO_PASSWORD"), 12)
elif seed_demo != "false":
    err("SEED_DEMO_USERS must be true or false.")

# 6. Background workers & webhook protections
if sval(be, "SWIFTDROP_OUTBOX_RELAY_ENABLED") != "true":
    err("Effective SWIFTDROP_OUTBOX_RELAY_ENABLED must be true in production.")
if sval(be, "SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED") != "true":
    err("Effective SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED must be true in production.")
if sval(be, "SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED") != "true":
    err("Effective SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED must be true in production.")
if sval(be, "SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED") != "true":
    err("Effective SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED must be true in production.")
if sval(be, "SWIFTDROP_WEBHOOKS_ALLOW_INSECURE_URLS") != "false":
    err("Effective SWIFTDROP_WEBHOOKS_ALLOW_INSECURE_URLS must be false in production.")

# 7. SMTP
mail_host = sval(be, "MAIL_HOST")
mail_port = sval(be, "MAIL_PORT")
mail_from = sval(be, "MAIL_FROM")
mail_auth = sval(be, "MAIL_SMTP_AUTH")
mail_starttls = sval(be, "MAIL_STARTTLS")
if not mail_host:
    err("MAIL_HOST is required.")
if not mail_port.isdigit() or not (1 <= int(mail_port) <= 65535):
    err("MAIL_PORT must be a numeric TCP port (1-65535).")
if not is_mail_from(mail_from):
    err("MAIL_FROM must contain a valid email address (e.g. SwiftDrop <team@gmail.com>).")
if sval(be, "MAIL_DEBUG") != "false":
    err("Effective MAIL_DEBUG must be false in production.")
if mail_auth == "true":
    if not sval(be, "MAIL_USERNAME") or is_weak(sval(be, "MAIL_USERNAME")):
        err("MAIL_USERNAME is required when MAIL_SMTP_AUTH=true.")
    if not sval(be, "MAIL_PASSWORD") or is_weak(sval(be, "MAIL_PASSWORD")):
        err("MAIL_PASSWORD is required and must not be a placeholder when MAIL_SMTP_AUTH=true.")
if mail_port == "587" and mail_starttls != "true":
    err("MAIL_STARTTLS must be true on SMTP port 587.")

# 8. Proof-of-delivery storage (Cloudinary)
if sval(be, "PROOF_STORAGE_PROVIDER") != "cloudinary":
    err("Effective PROOF_STORAGE_PROVIDER must be cloudinary in production.")
cloud_url = sval(be, "CLOUDINARY_URL")
if not re.match(r"^cloudinary://[^:@\s<>]+:[^:@\s<>]+@[^@\s<>]+$", cloud_url):
    err("Effective CLOUDINARY_URL must match cloudinary://<api_key>:<api_secret>@<cloud_name> without placeholders.")

# 9. Google OAuth (mandatory in strict full-feature production mode; optional only with --allow-demo)
g_enabled = sval(fe, "NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED")
g_id = sval(be, "GOOGLE_CLIENT_ID")
g_sec = sval(be, "GOOGLE_CLIENT_SECRET")
if g_enabled == "true":
    if not g_id or is_weak(g_id):
        err("GOOGLE_CLIENT_ID is required when NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true.")
    if not g_sec or is_weak(g_sec):
        err("GOOGLE_CLIENT_SECRET is required when NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true.")
elif g_enabled == "false":
    if g_id or g_sec:
        err("GOOGLE_CLIENT_ID/GOOGLE_CLIENT_SECRET are set while NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=false.")
    if not allow_demo:
        err("NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED must be true in full-feature production mode (pass --allow-demo to allow disabled Google login).")
    else:
        warn("Google login is disabled (permitted via --allow-demo).")
else:
    err("NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED must be true or false.")

# 10. AI Assistant (Gemini mandatory in strict full-feature production mode; rules allowed only with --allow-demo)
a_prov = sval(be, "ASSISTANT_PROVIDER")
g_key = sval(be, "GEMINI_API_KEY")
if a_prov == "gemini":
    if not g_key or is_weak(g_key):
        err("GEMINI_API_KEY is required when ASSISTANT_PROVIDER=gemini.")
elif a_prov == "rules":
    if not allow_demo:
        err("ASSISTANT_PROVIDER must be gemini in full-feature production mode (pass --allow-demo to allow rules-only assistant).")
    else:
        warn("ASSISTANT_PROVIDER=rules selected (permitted via --allow-demo).")
else:
    err("ASSISTANT_PROVIDER must be gemini or rules.")

if errors > 0:
    sys.stderr.write(f"Validation FAILED with {errors} error(s) and {warnings} warning(s).\n")
    sys.exit(1)
sys.stdout.write(f"Validation PASSED with 0 errors and {warnings} warning(s).\n")
'
fi
