#!/bin/sh
# Validates a SwiftDrop production environment file (.env.production) before starting Docker Compose.
# Never prints secret values and NEVER sources/executes the env file in a shell.
#
# Usage:
#   ./scripts/validate-prod-env.sh [options] [env-file]
#
# Options:
#   --allow-demo          Permit optional demo/staging settings (SEED_DEMO_USERS=true with strong
#                         DEMO_PASSWORD, Google OAuth disabled without warning, rules assistant).
#   --skip-compose-check  Skip running `docker compose ... config --quiet` (e.g. when Docker CLI is absent).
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
SKIP_COMPOSE=0
ENV_FILE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --allow-demo)
      ALLOW_DEMO=1
      ;;
    --skip-compose-check)
      SKIP_COMPOSE=1
      ;;
    -h|--help)
      sed -n '2,15p' "$0"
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

if [ ! -f "$READER" ]; then
  echo "ERROR: Missing helper script '$READER'." >&2
  exit 1
fi

errors=0
warnings=0

err() {
  echo "ERROR: $1" >&2
  errors=$((errors + 1))
}

warn() {
  echo "WARNING: $1" >&2
  warnings=$((warnings + 1))
}

info() {
  echo "INFO: $1"
}

get_var() {
  sh "$READER" "$ENV_FILE" "$1" 2>/dev/null || true
}

is_weak_or_placeholder() {
  val="$1"
  case "$val" in
    ""|"change-me"|"change-me-123"|"Demo12345"|"password"|"password123"|"admin"|"admin123"|"swiftdrop"|"secret"|"changeme"|CHANGE_ME*|REPLACE_ME*|YOUR_*|\<*\>)
      return 0
      ;;
  esac
  return 1
}

require_non_empty() {
  key="$1"
  val=$(get_var "$key")
  if [ -z "$val" ]; then
    err "$key is required and cannot be empty."
  fi
}

check_min_len() {
  key="$1"
  min="$2"
  val=$(get_var "$key")
  if [ -n "$val" ] && [ "${#val}" -lt "$min" ]; then
    err "$key must be at least $min characters long."
  fi
}

check_no_dollar() {
  key="$1"
  val=$(get_var "$key")
  case "$val" in
    *'$'*)
      err "$key contains a literal '\$' character, which Docker Compose interpolates."
      ;;
  esac
}

# ------------------------------------------------------------------------------
# 1. Required mandatory fields
# ------------------------------------------------------------------------------
for k in \
  SITE_ADDRESS CADDY_EMAIL FRONTEND_URL NEXT_PUBLIC_API_URL \
  POSTGRES_DB POSTGRES_USER POSTGRES_PASSWORD \
  DB_APP_USER DB_APP_PASSWORD \
  RABBITMQ_USER RABBITMQ_PASSWORD \
  JWT_SECRET ADMIN_EMAIL ADMIN_PASSWORD \
  MAIL_HOST MAIL_PORT MAIL_FROM \
  PROOF_STORAGE_PROVIDER CLOUDINARY_URL
do
  require_non_empty "$k"
done

# ------------------------------------------------------------------------------
# 2. Prevent accidental Docker Compose '$' variable interpolation in secrets
# ------------------------------------------------------------------------------
for k in \
  POSTGRES_PASSWORD DB_APP_PASSWORD RABBITMQ_PASSWORD \
  JWT_SECRET VERIFICATION_CODE_SECRET WEBHOOK_ENCRYPTION_KEY \
  ADMIN_PASSWORD DEMO_PASSWORD MAIL_PASSWORD \
  GOOGLE_CLIENT_SECRET CLOUDINARY_URL GEMINI_API_KEY
do
  check_no_dollar "$k"
done

# ------------------------------------------------------------------------------
# 3. Least-privilege PostgreSQL role separation & credential strength
# ------------------------------------------------------------------------------
pg_user=$(get_var POSTGRES_USER)
pg_pass=$(get_var POSTGRES_PASSWORD)
app_user=$(get_var DB_APP_USER)
app_pass=$(get_var DB_APP_PASSWORD)

if [ -n "$pg_user" ] && [ -n "$app_user" ] && [ "$pg_user" = "$app_user" ]; then
  err "DB_APP_USER must be different from the PostgreSQL superuser POSTGRES_USER."
fi

if [ -n "$app_user" ]; then
  case "$app_user" in
    *[!a-zA-Z0-9_]*|[0-9]*)
      err "DB_APP_USER must be a valid PostgreSQL identifier (letters, digits, underscore; not starting with a digit)."
      ;;
  esac
fi

if [ -n "$pg_pass" ] && [ -n "$app_pass" ] && [ "$pg_pass" = "$app_pass" ]; then
  err "DB_APP_PASSWORD must be distinct from POSTGRES_PASSWORD."
fi

for k in POSTGRES_PASSWORD DB_APP_PASSWORD RABBITMQ_PASSWORD ADMIN_PASSWORD JWT_SECRET; do
  val=$(get_var "$k")
  if [ -n "$val" ] && is_weak_or_placeholder "$val"; then
    err "$k uses a weak or placeholder value. Replace it with a strong unique secret."
  fi
done

check_min_len POSTGRES_PASSWORD 16
check_min_len DB_APP_PASSWORD 16
check_min_len RABBITMQ_PASSWORD 16
check_min_len ADMIN_PASSWORD 12
check_min_len JWT_SECRET 32

# Effective encryption/HMAC key handling (never force rotating migrated keys)
ver_secret=$(get_var VERIFICATION_CODE_SECRET)
if [ -n "$ver_secret" ]; then
  if is_weak_or_placeholder "$ver_secret"; then
    err "VERIFICATION_CODE_SECRET uses a weak or placeholder value."
  fi
  check_min_len VERIFICATION_CODE_SECRET 32
else
  info "VERIFICATION_CODE_SECRET is empty: backend will derive it from JWT_SECRET (preserve Neon's effective key if migrating)."
fi

wh_key=$(get_var WEBHOOK_ENCRYPTION_KEY)
if [ -n "$wh_key" ]; then
  if is_weak_or_placeholder "$wh_key"; then
    err "WEBHOOK_ENCRYPTION_KEY uses a weak or placeholder value."
  fi
  check_min_len WEBHOOK_ENCRYPTION_KEY 32
else
  info "WEBHOOK_ENCRYPTION_KEY is empty: Compose will inherit JWT_SECRET (preserve Neon's effective key if migrating)."
fi

# ------------------------------------------------------------------------------
# 4. Domain, HTTPS, and strict same-origin consistency
# ------------------------------------------------------------------------------
site=$(get_var SITE_ADDRESS)
caddy_email=$(get_var CADDY_EMAIL)
frontend_url=$(get_var FRONTEND_URL)
api_url=$(get_var NEXT_PUBLIC_API_URL)

if [ -n "$site" ]; then
  case "$site" in
    http://*|https://*)
      err "SITE_ADDRESS must be a bare domain name without http:// or https:// (e.g. swiftdrop.example.com)."
      ;;
    */*|*" "*)
      err "SITE_ADDRESS must not contain slashes or spaces."
      ;;
    localhost|localhost:*|127.0.0.1|127.0.0.1:*|0.0.0.0*)
      err "SITE_ADDRESS must not reference localhost/loopback in production."
      ;;
    *.* ) ;;
    *)
      err "SITE_ADDRESS must be a fully qualified domain name (e.g. swiftdrop.example.com)."
      ;;
  esac
fi

if [ -n "$caddy_email" ]; then
  case "$caddy_email" in
    *@*.*) ;;
    *) err "CADDY_EMAIL must be a valid email address." ;;
  esac
fi

if [ -n "$frontend_url" ]; then
  case "$frontend_url" in
    https://*) ;;
    *) err "FRONTEND_URL must start with https:// in production." ;;
  esac
  case "$frontend_url" in
    */) err "FRONTEND_URL must not have a trailing slash." ;;
  esac
  case "$frontend_url" in
    *localhost*|*127.0.0.1*) err "FRONTEND_URL must not reference localhost in production." ;;
  esac
fi

if [ -n "$site" ] && [ -n "$frontend_url" ] && [ "$frontend_url" != "https://${site}" ]; then
  err "FRONTEND_URL must equal 'https://${site}' (matches SITE_ADDRESS) for same-origin Caddy routing."
fi

if [ -n "$frontend_url" ] && [ -n "$api_url" ] && [ "$api_url" != "${frontend_url}/api/v1" ]; then
  err "NEXT_PUBLIC_API_URL must equal '${frontend_url}/api/v1' for same-origin Caddy routing."
fi

# ------------------------------------------------------------------------------
# 5. Security, cookie, admin & demo account settings
# ------------------------------------------------------------------------------
if [ "$(get_var COOKIE_SECURE)" != "true" ]; then
  err "COOKIE_SECURE must be true in production."
fi

admin_email=$(get_var ADMIN_EMAIL)
if [ -n "$admin_email" ]; then
  case "$admin_email" in
    *@*.*) ;;
    *) err "ADMIN_EMAIL must be a valid email address." ;;
  esac
fi

seed_demo=$(get_var SEED_DEMO_USERS)
if [ "$seed_demo" = "true" ]; then
  if [ "$ALLOW_DEMO" -ne 1 ]; then
    err "SEED_DEMO_USERS=true is blocked in strict production mode. Set SEED_DEMO_USERS=false (or pass --allow-demo if demo accounts are explicitly requested)."
  else
    warn "SEED_DEMO_USERS=true enabled via --allow-demo."
    demo_pw=$(get_var DEMO_PASSWORD)
    if [ -z "$demo_pw" ] || is_weak_or_placeholder "$demo_pw" || [ "${#demo_pw}" -lt 12 ]; then
      err "DEMO_PASSWORD must be strong (at least 12 characters, non-default) when SEED_DEMO_USERS=true."
    fi
  fi
fi

# ------------------------------------------------------------------------------
# 6. Event processing, webhooks dispatcher & strict Flyway validation
# ------------------------------------------------------------------------------
if [ "$(get_var SWIFTDROP_OUTBOX_RELAY_ENABLED)" != "true" ]; then
  err "SWIFTDROP_OUTBOX_RELAY_ENABLED must be true in production."
fi
if [ "$(get_var SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED)" != "true" ]; then
  err "SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED must be true in production."
fi
if [ "$(get_var SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED)" != "true" ]; then
  err "SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED must be true in production."
fi
if [ "$(get_var SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED)" != "true" ]; then
  err "SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED must be true in production."
fi

flyway_ignore=$(get_var FLYWAY_IGNORE_MIGRATION_PATTERNS)
if [ -n "$flyway_ignore" ]; then
  err "FLYWAY_IGNORE_MIGRATION_PATTERNS must be empty in production so missing/future migration discrepancies fail startup."
fi

# ------------------------------------------------------------------------------
# 7. SMTP Email configuration
# ------------------------------------------------------------------------------
mail_port=$(get_var MAIL_PORT)
case "$mail_port" in
  ""|*[!0-9]*)
    err "MAIL_PORT must be a numeric TCP port (e.g. 587)."
    ;;
  *)
    if [ "$mail_port" -lt 1 ] || [ "$mail_port" -gt 65535 ]; then
      err "MAIL_PORT must be between 1 and 65535."
    fi
    ;;
esac

mail_from=$(get_var MAIL_FROM)
if [ -n "$mail_from" ]; then
  case "$mail_from" in
    *@*.*) ;;
    *) err "MAIL_FROM must contain a valid email address (e.g. SwiftDrop <team@gmail.com>)." ;;
  esac
fi

mail_debug=$(get_var MAIL_DEBUG)
if [ "$mail_debug" = "true" ]; then
  err "MAIL_DEBUG must not be true in production (it logs SMTP credentials)."
fi

mail_auth=$(get_var MAIL_SMTP_AUTH)
if [ -z "$mail_auth" ] || [ "$mail_auth" = "true" ]; then
  require_non_empty MAIL_USERNAME
  require_non_empty MAIL_PASSWORD
  mpw=$(get_var MAIL_PASSWORD)
  if [ -n "$mpw" ] && is_weak_or_placeholder "$mpw"; then
    err "MAIL_PASSWORD uses a placeholder or weak value."
  fi
fi

mail_starttls=$(get_var MAIL_STARTTLS)
if [ "$mail_port" = "587" ] && [ "$mail_starttls" != "true" ]; then
  err "MAIL_STARTTLS must be true when using SMTP submission port 587."
fi

# ------------------------------------------------------------------------------
# 8. Proof-of-delivery storage (Cloudinary)
# ------------------------------------------------------------------------------
proof_provider=$(get_var PROOF_STORAGE_PROVIDER)
cloudinary_url=$(get_var CLOUDINARY_URL)
if [ "$proof_provider" != "cloudinary" ]; then
  err "PROOF_STORAGE_PROVIDER must be 'cloudinary' in production (never 'memory' or empty)."
fi
case "$cloudinary_url" in
  cloudinary://*:*@*)
    case "$cloudinary_url" in
      *\<*|*\>*) err "CLOUDINARY_URL still contains placeholder angle brackets." ;;
    esac
    ;;
  *)
    err "CLOUDINARY_URL must have format cloudinary://<api_key>:<api_secret>@<cloud_name>."
    ;;
esac

# ------------------------------------------------------------------------------
# 9. Google OAuth2 consistency
# ------------------------------------------------------------------------------
g_enabled=$(get_var NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED)
g_id=$(get_var GOOGLE_CLIENT_ID)
g_secret=$(get_var GOOGLE_CLIENT_SECRET)
if [ "$g_enabled" = "true" ]; then
  if [ -z "$g_id" ] || is_weak_or_placeholder "$g_id"; then
    err "NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true requires a real GOOGLE_CLIENT_ID."
  fi
  if [ -z "$g_secret" ] || is_weak_or_placeholder "$g_secret"; then
    err "NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true requires a real GOOGLE_CLIENT_SECRET."
  fi
elif [ "$g_enabled" = "false" ] || [ -z "$g_enabled" ]; then
  if [ -n "$g_id" ] || [ -n "$g_secret" ]; then
    err "GOOGLE_CLIENT_ID or GOOGLE_CLIENT_SECRET is set while NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED is not true."
  elif [ "$ALLOW_DEMO" -ne 1 ]; then
    warn "Google login is disabled (NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=false). Enable it with real Google credentials for full-feature production."
  fi
else
  err "NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED must be 'true' or 'false'."
fi

# ------------------------------------------------------------------------------
# 10. AI Delivery Assistant (Gemini)
# ------------------------------------------------------------------------------
assistant_provider=$(get_var ASSISTANT_PROVIDER)
gemini_key=$(get_var GEMINI_API_KEY)
case "$assistant_provider" in
  gemini)
    if [ -z "$gemini_key" ] || is_weak_or_placeholder "$gemini_key"; then
      err "ASSISTANT_PROVIDER=gemini requires a real GEMINI_API_KEY (or explicitly set ASSISTANT_PROVIDER=rules)."
    fi
    ;;
  rules)
    if [ "$ALLOW_DEMO" -ne 1 ]; then
      warn "ASSISTANT_PROVIDER=rules selected (deterministic rules only; Gemini disabled)."
    fi
    ;;
  *)
    err "ASSISTANT_PROVIDER must be 'gemini' or 'rules'."
    ;;
esac

# ------------------------------------------------------------------------------
# 11. Docker Compose interpolation parity check (prints no secrets)
# ------------------------------------------------------------------------------
if [ "$SKIP_COMPOSE" -ne 1 ] && [ -f "$COMPOSE_FILE" ] && command -v docker >/dev/null 2>&1; then
  if ! docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config --quiet >/dev/null 2>&1; then
    err "docker compose --env-file '$ENV_FILE' -f docker-compose.prod.yml config --quiet failed."
  fi
fi

if [ "$errors" -gt 0 ]; then
  echo "Validation FAILED with $errors error(s) and $warnings warning(s)." >&2
  exit 1
fi

echo "Validation PASSED with 0 errors and $warnings warning(s)."
