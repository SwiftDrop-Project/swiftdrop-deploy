#!/usr/bin/env sh
# Validates a SwiftDrop production environment file (.env.production) before starting Docker Compose.
# Never prints secret values. Exits non-zero if any mandatory setting is missing, weak, or misconfigured.

set -eu

ENV_FILE="${1:-.env.production}"

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: Environment file '$ENV_FILE' not found." >&2
  echo "Copy .env.production.example to .env.production and fill in production values." >&2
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

get_var() {
  key="$1"
  line=$(grep -E "^${key}=" "$ENV_FILE" | tail -n 1 || true)
  printf '%s' "${line#*=}" | tr -d '\r'
}

is_weak_secret() {
  val="$1"
  case "$val" in
    ""|"change-me"|"change-me-123"|"Demo12345"|"password"|"password123"|"admin"|"admin123"|"swiftdrop"|"secret"|"changeme"|\<*\>)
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

# 1. Required fields
for k in \
  SITE_ADDRESS CADDY_EMAIL FRONTEND_URL NEXT_PUBLIC_API_URL \
  POSTGRES_DB POSTGRES_USER POSTGRES_PASSWORD \
  RABBITMQ_USER RABBITMQ_PASSWORD \
  JWT_SECRET ADMIN_EMAIL ADMIN_PASSWORD \
  MAIL_HOST MAIL_PORT MAIL_FROM \
  PROOF_STORAGE_PROVIDER CLOUDINARY_URL
do
  require_non_empty "$k"
done

# 2. Check no '$' in secrets
for k in POSTGRES_PASSWORD RABBITMQ_PASSWORD JWT_SECRET VERIFICATION_CODE_SECRET WEBHOOK_ENCRYPTION_KEY ADMIN_PASSWORD DEMO_PASSWORD MAIL_PASSWORD GOOGLE_CLIENT_SECRET CLOUDINARY_URL GEMINI_API_KEY; do
  check_no_dollar "$k"
done

# 3. Secret strength & weak default rejection
for k in POSTGRES_PASSWORD RABBITMQ_PASSWORD ADMIN_PASSWORD; do
  val=$(get_var "$k")
  if [ -n "$val" ] && is_weak_secret "$val"; then
    err "$k uses a weak or placeholder value. Replace it with a unique strong password."
  fi
done
check_min_len POSTGRES_PASSWORD 16
check_min_len RABBITMQ_PASSWORD 16
check_min_len ADMIN_PASSWORD 12
check_min_len JWT_SECRET 32

ver_secret=$(get_var VERIFICATION_CODE_SECRET)
if [ -n "$ver_secret" ]; then
  check_min_len VERIFICATION_CODE_SECRET 32
fi

wh_key=$(get_var WEBHOOK_ENCRYPTION_KEY)
if [ -n "$wh_key" ]; then
  check_min_len WEBHOOK_ENCRYPTION_KEY 32
fi

# 4. Domain, HTTPS, and same-origin API consistency
site=$(get_var SITE_ADDRESS)
frontend_url=$(get_var FRONTEND_URL)
api_url=$(get_var NEXT_PUBLIC_API_URL)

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

if [ -n "$frontend_url" ] && [ "$api_url" != "${frontend_url}/api/v1" ]; then
  err "NEXT_PUBLIC_API_URL must match FRONTEND_URL + '/api/v1' for same-origin Caddy routing."
fi

if [ -n "$site" ] && [ "$frontend_url" != "https://${site}" ]; then
  warn "FRONTEND_URL does not equal https://SITE_ADDRESS. Ensure this matches your intended public hostname."
fi

# 5. Security flags
if [ "$(get_var COOKIE_SECURE)" != "true" ]; then
  err "COOKIE_SECURE must be true in production."
fi

if [ "$(get_var SEED_DEMO_USERS)" = "true" ]; then
  warn "SEED_DEMO_USERS is true. Keep it false in production unless demo accounts are explicitly requested."
  demo_pw=$(get_var DEMO_PASSWORD)
  if [ -z "$demo_pw" ] || is_weak_secret "$demo_pw"; then
    err "DEMO_PASSWORD must be strong when SEED_DEMO_USERS=true."
  fi
fi

# 6. Event processing & Flyway
if [ "$(get_var SWIFTDROP_OUTBOX_RELAY_ENABLED)" != "true" ]; then
  err "SWIFTDROP_OUTBOX_RELAY_ENABLED must be true in production."
fi
if [ "$(get_var SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED)" != "true" ]; then
  err "SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED must be true in production."
fi
if [ "$(get_var SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED)" != "true" ]; then
  err "SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED must be true in production."
fi
flyway_ignore=$(get_var FLYWAY_IGNORE_MIGRATION_PATTERNS)
if [ -n "$flyway_ignore" ]; then
  err "FLYWAY_IGNORE_MIGRATION_PATTERNS must be empty in production so missing/future migration discrepancies are detected."
fi

# 7. Proof-of-delivery storage
proof_provider=$(get_var PROOF_STORAGE_PROVIDER)
cloudinary_url=$(get_var CLOUDINARY_URL)
if [ "$proof_provider" != "cloudinary" ]; then
  err "PROOF_STORAGE_PROVIDER must be 'cloudinary' in production (never 'memory' or empty)."
fi
case "$cloudinary_url" in
  cloudinary://*:*@*) ;;
  *) err "CLOUDINARY_URL must have format cloudinary://<api_key>:<api_secret>@<cloud_name>." ;;
esac

# 8. Google OAuth consistency
g_enabled=$(get_var NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED)
g_id=$(get_var GOOGLE_CLIENT_ID)
g_secret=$(get_var GOOGLE_CLIENT_SECRET)
if [ "$g_enabled" = "true" ]; then
  if [ -z "$g_id" ] || [ -z "$g_secret" ]; then
    err "NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true requires both GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET."
  fi
elif [ -n "$g_id" ] || [ -n "$g_secret" ]; then
  warn "GOOGLE_CLIENT_ID or GOOGLE_CLIENT_SECRET is set, but NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED is not true."
fi

# 9. SMTP auth consistency
if [ "$(get_var MAIL_SMTP_AUTH)" = "true" ]; then
  require_non_empty MAIL_USERNAME
  require_non_empty MAIL_PASSWORD
fi

# 10. AI Assistant consistency
if [ "$(get_var ASSISTANT_PROVIDER)" = "gemini" ] && [ -z "$(get_var GEMINI_API_KEY)" ]; then
  warn "ASSISTANT_PROVIDER=gemini but GEMINI_API_KEY is empty; assistant will fall back to built-in rules."
fi

if [ "$errors" -gt 0 ]; then
  echo "Validation FAILED with $errors error(s) and $warnings warning(s)." >&2
  exit 1
fi

echo "Validation PASSED with 0 errors and $warnings warning(s)."
