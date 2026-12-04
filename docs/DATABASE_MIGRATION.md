# SwiftDrop — Neon to Docker PostgreSQL Migration Runbook

This runbook documents the safe, zero-data-loss procedure for migrating the shared Neon PostgreSQL database into the production PostgreSQL 17 Docker container on AWS EC2.

> **Safety Rules (Mandatory)**
> - **Never** drop, truncate, or delete the Neon database during or immediately after cutover. Keep Neon intact (read-only/frozen) until the AWS production deployment passes full acceptance testing.
> - **Always** restore the Neon dump into Docker PostgreSQL **before** starting the `backend` container against the target database.
> - **Never** modify historical Flyway migration files, run `flyway repair` blindly, or disable Flyway validation to silence an error.
> - **Never** pass Neon passwords as inline CLI arguments if avoidable (use `PGPASSWORD` in a subshell or `~/.pgpass` with `chmod 600`), and never commit dump files into Git.
> - **Always** preserve the effective `WEBHOOK_ENCRYPTION_KEY` and `VERIFICATION_CODE_SECRET` (and `JWT_SECRET` if those derived from it) so existing encrypted webhook signing secrets and verification hashes remain readable.

---

## 1. Compatibility & Schema Pre-Checks

### PostgreSQL version & extensions

- **Target container image**: `postgres:17` (configured in `docker-compose.prod.yml`).
- **Source version check**: Verify your Neon project runs PostgreSQL 17 (or <= 17). `pg_dump` should be run with PostgreSQL 17 client tools (`pg_dump --version` >= source server version). If Ubuntu's default `postgresql-client` is older than 17, run `pg_dump` using the `postgres:17` Docker image itself (commands provided below — this guarantees exact version compatibility!).
- **Required PostgreSQL extensions**: SwiftDrop's 31 Flyway migrations use only standard PostgreSQL built-in features (including built-in `gen_random_uuid()`). No third-party or Neon-specific extensions are required.
- **Application schemas**: SwiftDrop stores data across 11 schemas:
  - `public` (including `flyway_schema_history`, `company_settings`, `delivery_settings`)
  - `customer`
  - `delivery`
  - `dispatch`
  - `identity`
  - `merchants`
  - `notifications`
  - `payments`
  - `pricing`
  - `tracking`
  - `webhooks`

### Use the DIRECT Neon endpoint (NOT `-pooler`)

In Neon Console → **Connect**:
- Turn **Connection pooling OFF** so the hostname looks like `ep-xxxx-xxxx.<region>.aws.neon.tech` (**without** `-pooler`).
- `pg_dump` requires a direct session connection and fails or produces inconsistent snapshots through PgBouncer transaction pooling.

### Secret & external reference preservation checklist

Before cutover, confirm you have these exact values ready for `.env.production`:

| Item | Why it must be preserved |
|---|---|
| `WEBHOOK_ENCRYPTION_KEY` (or Neon `JWT_SECRET` if blank) | `webhooks.subscriptions.secret_ciphertext` is encrypted with AES-256-GCM using HMAC-SHA256(key, `"swiftdrop-webhook-secrets"`). Changing the effective key makes all existing merchant webhook secrets unreadable. |
| `VERIFICATION_CODE_SECRET` (or Neon `JWT_SECRET` if blank) | `identity.verification_codes` stores HMAC-SHA256 hashes keyed with this value. |
| `CLOUDINARY_URL` & `CLOUDINARY_PROOF_FOLDER` | `delivery.proof_photos` stores Cloudinary `public_id` references. Target backend must point to the same Cloudinary account/folder so existing delivered parcel proofs remain downloadable. |

---

## 2. Pre-Cutover Inspection (Read-Only on Neon)

Run these read-only checks on the EC2 server (using the `postgres:17` container image so `psql` / `pg_dump` match PostgreSQL 17 exactly).

Set connection variables in your current terminal session only (leading space or unset afterwards to keep out of history):

**`[Ubuntu EC2]`**
```bash
export NEON_HOST="<ep-xxxx.region.aws.neon.tech>"
export NEON_DB="swiftdrop"
export NEON_USER="<neon-role>"
read -s -p "Neon password: " NEON_PASSWORD; echo
export NEON_PASSWORD
```

### Check source version, extensions, Flyway history, and in-flight jobs

**`[Ubuntu EC2]`**
```bash
docker run --rm \
  -e PGPASSWORD="$NEON_PASSWORD" \
  -e PGSSLMODE="require" \
  postgres:17 \
  psql -h "$NEON_HOST" -U "$NEON_USER" -d "$NEON_DB" -c "
    SELECT version();
    SELECT extname, extversion FROM pg_extension ORDER BY extname;
    SELECT installed_rank, version, description, success FROM public.flyway_schema_history ORDER BY installed_rank;
    SELECT count(*) AS unpublished_outbox_events FROM delivery.outbox_events WHERE published_at IS NULL;
    SELECT status, count(*) FROM webhooks.deliveries GROUP BY status ORDER BY status;
    SELECT email_status, count(*) FROM notifications.parcel_notification GROUP BY email_status ORDER BY email_status;
  "
```

Review the output carefully:
- Confirm every row in `public.flyway_schema_history` has `success = t`.
- Confirm the highest migration version matches the migrations present in `/opt/swiftdrop/swiftdrop-backend/src/main/resources/db/migration`.
- Note any `unpublished_outbox_events` or `PENDING`/`FAILED` webhook deliveries or parcel notification emails — once the production backend starts with `SWIFTDROP_OUTBOX_RELAY_ENABLED=true`, `SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED=true`, `SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED=true`, and `SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED=true`, pending rows will be processed automatically.

---

## 3. Cutover Write Freeze

To guarantee zero lost writes between dump and cutover:

1. Announce a brief maintenance window (typically 5–10 minutes) to the team and any active testers.
2. Stop all team laptops / existing backend instances connected to the shared Neon database so no new rows are written during `pg_dump`.
3. Wait 10–15 seconds for any active outbox relay or webhook dispatcher batch to finish committing, and verify zero active write sessions on Neon:

**`[Ubuntu EC2]`**
```bash
docker run --rm \
  -e PGPASSWORD="$NEON_PASSWORD" \
  -e PGSSLMODE="require" \
  postgres:17 \
  psql -h "$NEON_HOST" -U "$NEON_USER" -d "$NEON_DB" -c "
    SELECT pid, usename, application_name, state, query_start
    FROM pg_stat_activity
    WHERE datname = current_database() AND pid <> pg_backend_pid();
  "
```

---

## 4. Record Exact Source Row Counts

Capture exact row counts for every table in all application schemas before dumping:

**`[Ubuntu EC2]`**
```bash
mkdir -p /opt/swiftdrop/migration
chmod 700 /opt/swiftdrop/migration

cat <<'SQL' > /opt/swiftdrop/migration/row_counts.sql
DO $$
DECLARE
    r record;
    cnt bigint;
BEGIN
    CREATE TEMP TABLE IF NOT EXISTS _row_counts (
        schema_name text,
        table_name text,
        row_count bigint
    );
    TRUNCATE _row_counts;
    FOR r IN
        SELECT table_schema, table_name
        FROM information_schema.tables
        WHERE table_type = 'BASE TABLE'
          AND table_schema NOT IN ('pg_catalog', 'information_schema')
        ORDER BY table_schema, table_name
    LOOP
        EXECUTE format('SELECT count(*) FROM %I.%I', r.table_schema, r.table_name) INTO cnt;
        INSERT INTO _row_counts VALUES (r.table_schema, r.table_name, cnt);
    END LOOP;
END $$;

SELECT schema_name || '.' || table_name AS relation, row_count
FROM _row_counts
ORDER BY schema_name, table_name;
SQL

docker run --rm \
  -e PGPASSWORD="$NEON_PASSWORD" \
  -e PGSSLMODE="require" \
  -v /opt/swiftdrop/migration:/work:ro \
  postgres:17 \
  psql -h "$NEON_HOST" -U "$NEON_USER" -d "$NEON_DB" -At -F '|' -f /work/row_counts.sql \
  > /opt/swiftdrop/migration/source_row_counts.txt

cat /opt/swiftdrop/migration/source_row_counts.txt
```

---

## 5. Dump the Neon Database (`pg_dump`)

Dump using PostgreSQL 17 custom format (`-Fc`), stripping Neon-specific role ownership/ACL statements (`--no-owner --no-privileges`) so everything restores cleanly under the production `POSTGRES_USER` role while preserving all schemas, tables, constraints, indexes, sequences, primary/foreign keys, and `public.flyway_schema_history`:

**`[Ubuntu EC2]`**
```bash
DUMP_FILE="/opt/swiftdrop/migration/neon_swiftdrop_$(date -u +%Y%m%dT%H%M%SZ).dump"

docker run --rm \
  -e PGPASSWORD="$NEON_PASSWORD" \
  -e PGSSLMODE="require" \
  postgres:17 \
  pg_dump \
    -h "$NEON_HOST" \
    -U "$NEON_USER" \
    -d "$NEON_DB" \
    -Fc \
    --no-owner \
    --no-privileges \
    --verbose \
  > "$DUMP_FILE"

chmod 600 "$DUMP_FILE"
sha256sum "$DUMP_FILE" | tee "${DUMP_FILE}.sha256"
ls -lh "$DUMP_FILE"
```

### Verify dump integrity before restoring

**`[Ubuntu EC2]`**
```bash
docker run --rm \
  -v /opt/swiftdrop/migration:/work:ro \
  postgres:17 \
  pg_restore --list "/work/$(basename "$DUMP_FILE")" | head -n 40
```

Confirm the archive lists your schemas (`customer`, `delivery`, `dispatch`, `identity`, `merchants`, `notifications`, `payments`, `pricing`, `tracking`, `webhooks`) and `TABLE DATA` entries without errors.

Clear Neon credentials from your shell environment once the dump is verified:

**`[Ubuntu EC2]`**
```bash
unset NEON_PASSWORD NEON_USER NEON_HOST NEON_DB
```

---

## 6. Start Target Infrastructure Only (`postgres` and `rabbitmq`)

**Do NOT start `backend` yet.** Start only `postgres` and `rabbitmq` so the target database is initialized empty and ready to receive the restore:

**`[Ubuntu EC2]`**
```bash
cd /opt/swiftdrop/swiftdrop-deploy
./scripts/validate-prod-env.sh .env.production

docker compose --env-file .env.production -f docker-compose.prod.yml up -d postgres rabbitmq
docker compose --env-file .env.production -f docker-compose.prod.yml ps
```

Wait until both `postgres` and `rabbitmq` show `(healthy)`.

Confirm the target database is empty (no `flyway_schema_history` yet):

**`[Ubuntu EC2]`**
```bash
set -a; . ./.env.production; set +a
docker compose --env-file .env.production -f docker-compose.prod.yml exec postgres \
  psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "\dn"
```

---

## 7. Restore the Dump into Docker PostgreSQL (`pg_restore`)

**`[Ubuntu EC2]`**
```bash
cd /opt/swiftdrop/swiftdrop-deploy
set -a; . ./.env.production; set +a

docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  pg_restore \
    -U "$POSTGRES_USER" \
    -d "$POSTGRES_DB" \
    --no-owner \
    --no-privileges \
    --role="$POSTGRES_USER" \
    --exit-on-error \
    --verbose \
  < "$DUMP_FILE"
```

If `pg_restore` exits `0`, run `ANALYZE` so PostgreSQL's query planner has fresh statistics immediately:

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml exec postgres \
  psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "ANALYZE;"
```

---

## 8. Validate Exact Row Counts, Constraints, Sequences, and Ownership

### Compare exact source vs. target row counts

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -F '|' \
  < /opt/swiftdrop/migration/row_counts.sql \
  > /opt/swiftdrop/migration/target_row_counts.txt

diff -u /opt/swiftdrop/migration/source_row_counts.txt /opt/swiftdrop/migration/target_row_counts.txt
```

**Expected**: `diff` outputs **nothing** (exit code `0`) — every table in every schema has the exact same row count as Neon.

### Verify Flyway history, indexes, constraints, and ownership

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml exec postgres \
  psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
    SELECT count(*) AS flyway_migrations, bool_and(success) AS all_succeeded
    FROM public.flyway_schema_history;

    SELECT schemaname, count(*) AS table_count, string_agg(DISTINCT tableowner, ',') AS owners
    FROM pg_tables
    WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
    GROUP BY schemaname
    ORDER BY schemaname;

    SELECT count(*) AS total_indexes
    FROM pg_indexes
    WHERE schemaname NOT IN ('pg_catalog', 'information_schema');

    SELECT count(*) AS total_constraints
    FROM pg_constraint c
    JOIN pg_namespace n ON n.oid = c.connamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema');
  "
```

Confirm all tables are owned by `$POSTGRES_USER` and all Flyway rows succeeded.

---

## 9. Safe Application Startup Order

1. **Start `backend` first** and watch Flyway validate the restored schema (with `FLYWAY_IGNORE_MIGRATION_PATTERNS=` left empty in `.env.production`):

**`[Ubuntu EC2]`**
```bash
cd /opt/swiftdrop/swiftdrop-deploy
docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build backend
docker compose --env-file .env.production -f docker-compose.prod.yml logs -f backend
```

Look for:
- `Successfully validated <N> migrations`
- `Schema "public" is up to date. No migration necessary.` (or only expected new migrations applied)
- `Started SwiftdropBackendApplication`
- **No** `A webhook secret could not be decrypted` errors (confirms `WEBHOOK_ENCRYPTION_KEY` matches Neon)

2. **Start `frontend` and `caddy`**:

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build frontend caddy
docker compose --env-file .env.production -f docker-compose.prod.yml ps
```

3. **Run full acceptance checks** (see [AWS_DEPLOYMENT.md Section 13](./AWS_DEPLOYMENT.md#13-health-verification-and-end-to-end-smoke-tests)), specifically checking:
   - Existing users can log in with their existing passwords.
   - Existing parcels, histories, receipts, and customer addresses are visible.
   - Existing delivered parcels with proof-of-delivery photos still load images from Cloudinary.
   - Existing merchant webhook subscriptions can successfully trigger a **Send test** ping (verifies `WEBHOOK_ENCRYPTION_KEY` decrypted existing secrets).
   - Pending outbox events publish cleanly to RabbitMQ (`SELECT count(*) FROM delivery.outbox_events WHERE published_at IS NULL;` drains to `0`).

---

## 10. Pending Outbox Events, RabbitMQ, and Webhook Jobs Notes

- **Outbox events (`delivery.outbox_events`)**: Because RabbitMQ queues on the new EC2 host start empty, any unpublished outbox rows migrated from Neon (`published_at IS NULL`) will automatically be picked up by `OutboxRelay` once `backend` starts and published to `parcel.events`.
- **In-flight RabbitMQ messages from developer laptops**: Developer laptops ran local RabbitMQ containers not shared across the team. Stop any active outbox relay before the freeze so no half-processed events sit exclusively in a laptop's local RabbitMQ.
- **Pending webhook deliveries (`webhooks.deliveries`)**: Any rows with `status = 'PENDING'` will automatically be claimed (`FOR UPDATE SKIP LOCKED`) and delivered by `WebhookDispatcher` on EC2.
- **Pending parcel email notifications (`notifications.parcel_notification`)**: Any rows with `email_status IN ('PENDING', 'FAILED')` and attempts < 3 will be picked up by `ParcelEmailWorker` every 30 seconds.

---

## 11. Rollback & Recovery Procedure

If any issue is discovered during restore or acceptance testing:

1. **Neon is untouched**: Because Neon was only read via `pg_dump` and never dropped or modified, you can revert DNS or re-enable Neon access immediately with zero data loss.
2. **To retry the EC2 restore cleanly** (only on the new EC2 instance, **before** real production traffic has written new data):
   ```bash
   cd /opt/swiftdrop/swiftdrop-deploy
   docker compose --env-file .env.production -f docker-compose.prod.yml down
   docker volume rm swiftdrop-deploy_postgres_data
   # Fix the root cause (e.g. wrong secret or migration mismatch), then repeat Sections 6–9.
   ```
3. **Retain the dump file securely**: Move `$DUMP_FILE` to `/opt/swiftdrop/backups/` (mode `600`) and keep Neon intact until at least 7 days of clean production operation on AWS.
