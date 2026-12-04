#!/bin/sh
# Initializes the least-privilege non-superuser PostgreSQL application role on first container boot.
# Runs automatically via /docker-entrypoint-initdb.d inside the official postgres:17 image.
# Never prints passwords or secrets to stdout, stderr, SQL errors, or PostgreSQL logs.

set -eu

if [ -z "${POSTGRES_DB:-}" ] || [ -z "${POSTGRES_USER:-}" ]; then
  echo "ERROR: POSTGRES_DB and POSTGRES_USER must be set." >&2
  exit 1
fi

if [ -z "${DB_APP_USER:-}" ] || [ -z "${DB_APP_PASSWORD:-}" ]; then
  echo "ERROR: DB_APP_USER and DB_APP_PASSWORD must be set for least-privilege backend access." >&2
  exit 1
fi

if [ "$DB_APP_USER" = "$POSTGRES_USER" ]; then
  echo "ERROR: DB_APP_USER must be distinct from the superuser POSTGRES_USER." >&2
  exit 1
fi

case "$DB_APP_USER" in
  *[!a-zA-Z0-9_]*|[0-9]*)
    echo "ERROR: DB_APP_USER must be a simple PostgreSQL identifier (letters, digits, underscore; not starting with a digit)." >&2
    exit 1
    ;;
esac

# Use psql \getenv (never CLI -v argv for secrets), quiet mode (-q), transaction-local GUCs
# with suppressed statement/error-statement logging, and \o /dev/null around set_config so
# DB_APP_PASSWORD never appears in stdout, stderr, SQL error contexts, or Docker logs.
PGOPTIONS="-c log_statement=none -c log_min_duration_statement=-1 -c log_min_error_statement=fatal" \
psql -X -q --no-psqlrc \
  -v ON_ERROR_STOP=1 \
  --username "$POSTGRES_USER" \
  --dbname "$POSTGRES_DB" <<'EOSQL'
\set QUIET on
\getenv app_user DB_APP_USER
\getenv app_pass DB_APP_PASSWORD
\getenv app_db POSTGRES_DB

BEGIN;

\o /dev/null
SELECT
    (set_config('swiftdrop.app_user', :'app_user', true) IS NOT NULL)
    AND (set_config('swiftdrop.app_password', :'app_pass', true) IS NOT NULL)
    AND (set_config('swiftdrop.app_db', :'app_db', true) IS NOT NULL) AS configured;
\o

DO $$
DECLARE
    v_user text := current_setting('swiftdrop.app_user');
    v_db   text := current_setting('swiftdrop.app_db');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_user) THEN
        EXECUTE format(
            'CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
            v_user
        );
    ELSE
        EXECUTE format(
            'ALTER ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
            v_user
        );
    END IF;

    -- Assign password in an isolated sub-block that never includes the password in error context
    BEGIN
        EXECUTE format(
            'ALTER ROLE %I WITH PASSWORD %L',
            v_user,
            current_setting('swiftdrop.app_password')
        );
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'Failed to set password for application role "%" (SQLSTATE %)', v_user, SQLSTATE
            USING ERRCODE = SQLSTATE;
    END;

    -- Lock down PUBLIC and grant only the privileges required by SwiftDrop + Flyway migrations
    -- inside this single application database (no superuser, no CREATEDB, no CREATEROLE).
    EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', v_db);
    EXECUTE 'REVOKE CREATE ON SCHEMA public FROM PUBLIC';

    EXECUTE format('GRANT CONNECT, TEMP, CREATE ON DATABASE %I TO %I', v_db, v_user);
    EXECUTE format('ALTER SCHEMA public OWNER TO %I', v_user);
    EXECUTE format('GRANT USAGE, CREATE ON SCHEMA public TO %I', v_user);
END
$$;

COMMIT;
EOSQL

echo "Initialized least-privilege non-superuser role '${DB_APP_USER}' for database '${POSTGRES_DB}'."
