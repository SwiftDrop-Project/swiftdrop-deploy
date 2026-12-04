#!/bin/sh
# Initializes the least-privilege non-superuser PostgreSQL application role on first container boot.
# Runs automatically via /docker-entrypoint-initdb.d inside the official postgres:17 image.
# Never prints passwords.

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

psql -v ON_ERROR_STOP=1 \
  --username "$POSTGRES_USER" \
  --dbname "$POSTGRES_DB" \
  -v app_user="$DB_APP_USER" \
  -v app_password="$DB_APP_PASSWORD" \
  -v app_db="$POSTGRES_DB" <<'EOSQL'
SELECT set_config('swiftdrop.app_user', :'app_user', false);
SELECT set_config('swiftdrop.app_password', :'app_password', false);
SELECT set_config('swiftdrop.app_db', :'app_db', false);

DO $$
DECLARE
    v_user text := current_setting('swiftdrop.app_user');
    v_pass text := current_setting('swiftdrop.app_password');
    v_db   text := current_setting('swiftdrop.app_db');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_user) THEN
        EXECUTE format(
            'CREATE ROLE %I LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
            v_user,
            v_pass
        );
    ELSE
        EXECUTE format(
            'ALTER ROLE %I LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
            v_user,
            v_pass
        );
    END IF;

    -- Lock down PUBLIC and grant only the privileges required by SwiftDrop + Flyway migrations
    -- inside this single application database (no superuser, no CREATEDB, no CREATEROLE).
    EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', v_db);
    EXECUTE 'REVOKE CREATE ON SCHEMA public FROM PUBLIC';

    EXECUTE format('GRANT CONNECT, TEMP, CREATE ON DATABASE %I TO %I', v_db, v_user);
    EXECUTE format('ALTER SCHEMA public OWNER TO %I', v_user);
    EXECUTE format('GRANT USAGE, CREATE ON SCHEMA public TO %I', v_user);
END
$$;
EOSQL

echo "Initialized least-privilege non-superuser role '${DB_APP_USER}' for database '${POSTGRES_DB}'."
