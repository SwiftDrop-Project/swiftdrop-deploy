# SwiftDrop — Neon to Docker PostgreSQL Migration Runbook

This runbook documents the safe, atomic, least-privilege procedure for migrating the shared Neon PostgreSQL database into the production PostgreSQL 17 Docker container on AWS EC2 (`m7i-flex.large`, `ap-south-1`).

> **Mandatory Safety Rules**
> - **Never** drop, truncate, or delete the Neon database during or immediately after cutover. Keep Neon intact (frozen/read-only) until the AWS production deployment passes full acceptance testing.
> - **Always** restore the Neon dump into Docker PostgreSQL **atomically** (`--single-transaction --exit-on-error`) and **before** starting the `backend` container against the target database.
> - **Never** source `.env.production` in Bash (`source` / `.`) — values like `MAIL_FROM=SwiftDrop <team@gmail.com>` are Docker Compose dotenv syntax, not Bash syntax. Always read keys with `./scripts/read-env-var.sh`.
> - **Never** modify historical Flyway migration files, run `flyway repair` blindly, or disable Flyway validation to silence an error.
> - **Never** silently rotate migrated `WEBHOOK_ENCRYPTION_KEY`, `VERIFICATION_CODE_SECRET`, or derived `JWT_SECRET` values — preserve the exact effective encryption keys used on Neon.
> - **Never** send test emails or webhooks to real customer/merchant addresses during rehearsals.

---

## 1. Compatibility, Least-Privilege Roles & Pre-Checks

### PostgreSQL version, extensions, and schemas

- **Target container image**: `postgres:17` (configured in `docker-compose.prod.yml`).
- **Source version check**: Run `pg_dump` using the `postgres:17` Docker image itself (commands below) so client tools match PostgreSQL 17 exactly regardless of host Ubuntu package versions.
- **Required PostgreSQL extensions**: SwiftDrop's 31 Flyway migrations use only standard PostgreSQL built-in features (including built-in `gen_random_uuid()`). No custom or Neon-specific extensions are required.
- **Application schemas (11 total)**:
  `public` (including `flyway_schema_history`, `company_settings`, `delivery_settings`), `customer`, `delivery`, `dispatch`, `identity`, `merchants`, `notifications`, `payments`, `pricing`, `tracking`, `webhooks`.

### Least-privilege database role separation

- **`POSTGRES_USER` (`swiftdrop_admin`)**: PostgreSQL superuser used **only** for `postgres` container administration, `pg_dump`, and `pg_restore`.
- **`DB_APP_USER` (`swiftdrop_app`)**: Non-superuser role (`NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS`) automatically initialized on first `postgres` boot by `postgres/init/01-create-app-user.sh` and used exclusively by the Spring Boot backend and Flyway. Passing `--role="$APP_USER"` to `pg_restore` ensures every restored schema, table, sequence, and index is owned by `DB_APP_USER`.

### Use the DIRECT Neon endpoint (NOT `-pooler`)

In Neon Console → **Connect**:
- Turn **Connection pooling OFF** so the hostname looks like `ep-xxxx-xxxx.<region>.aws.neon.tech` (**without** `-pooler`).
- `pg_dump` requires a direct session connection and fails or produces inconsistent snapshots through PgBouncer transaction pooling.

### Secret & external reference preservation checklist

| Item | Why it must be preserved verbatim |
|---|---|
| `WEBHOOK_ENCRYPTION_KEY` (or Neon `JWT_SECRET` if blank) | `webhooks.subscriptions.secret_ciphertext` is AES-256-GCM encrypted using `HMAC-SHA256(key, "swiftdrop-webhook-secrets")`. Changing the effective key makes existing merchant webhook secrets unreadable. |
| `VERIFICATION_CODE_SECRET` (or Neon `JWT_SECRET` if blank) | `identity.verification_codes` stores HMAC-SHA256 hashes keyed with this value. |
| `CLOUDINARY_URL` & `CLOUDINARY_PROOF_FOLDER` | `delivery.proof_photos` stores Cloudinary `public_id` references. Target backend must use the same Cloudinary cloud and folder so existing proof photos remain downloadable. |

---

## 2. Rehearsal Safeguard (Preventing Accidental External Emails/Webhooks)

If you rehearse this runbook against a **copy** of production data on a disposable database before the live cutover:
- Set **all** outbound workers to `false` in the rehearsal env file:
  - `SWIFTDROP_OUTBOX_RELAY_ENABLED=false`
  - `SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED=false`
  - `SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED=false`
  - `SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED=false`
- Point `MAIL_HOST` to an isolated Mailpit container (never real Gmail/SES SMTP).
- Never connect rehearsal containers to real Neon or live merchant webhook URLs.

---

## 3. Pre-Cutover Inspection (Read-Only on Neon)

Set Neon credentials in your current interactive shell only (never commit or write them into tracked files):

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
export NEON_HOST="<ep-xxxx.region.aws.neon.tech>"
export NEON_DB="swiftdrop"
export NEON_USER="<neon-role>"
read -r -s -p "Neon password: " NEON_PASSWORD; echo
export NEON_PASSWORD
```

Inspect PostgreSQL version, extensions, Flyway history, and pending asynchronous work:

**`[Ubuntu EC2]`**
```bash
docker run --rm \
  -e PGPASSWORD="$NEON_PASSWORD" \
  -e PGSSLMODE="require" \
  postgres:17 \
  psql -v ON_ERROR_STOP=1 -h "$NEON_HOST" -U "$NEON_USER" -d "$NEON_DB" -c "
    SELECT version();
    SELECT extname, extversion FROM pg_extension ORDER BY extname;
    SELECT installed_rank, version, description, success FROM public.flyway_schema_history ORDER BY installed_rank;
    SELECT count(*) AS unpublished_outbox_events FROM delivery.outbox_events WHERE published_at IS NULL;
    SELECT status, count(*) FROM webhooks.deliveries GROUP BY status ORDER BY status;
    SELECT email_status, count(*) FROM notifications.parcel_notification GROUP BY email_status ORDER BY email_status;
  "
```

**STOP if** any row in `public.flyway_schema_history` has `success = f`, or if the migrations in Neon do not match `/opt/swiftdrop/swiftdrop-backend/src/main/resources/db/migration`.

---

## 4. Write Freeze & RabbitMQ Cutover Consistency

Because developer laptops previously ran local RabbitMQ brokers while sharing one Neon database, an outbox event can already be marked `published_at IS NOT NULL` in Neon while still sitting unconsumed/unacknowledged inside a developer's local RabbitMQ queue. Follow this exact sequence so no events are lost or duplicated:

### Step 4.1: Announce maintenance window & freeze writes

1. Announce a 10–15 minute maintenance freeze to the team.
2. Stop all HTTP/API traffic and stop every teammate's local backend instance **except** (temporarily, for 30–60 seconds) the single backend running `SWIFTDROP_OUTBOX_RELAY_ENABLED=true`, if one was active.

### Step 4.2: Inspect and drain active RabbitMQ queues before stopping workers

On the machine running the active outbox relay/RabbitMQ broker (if any):

```bash
# Inspect ready and unacknowledged messages across all queues
docker compose exec rabbitmq rabbitmqctl list_queues \
  name messages_ready messages_unacknowledged consumers durable
```

- Wait until `messages_ready = 0` and `messages_unacknowledged = 0` on `dispatch.q`, `notifications.q`, and `webhooks.q`.
- Check `notifications.dlq`: if non-zero, export/inspect dead-lettered payloads before stopping the broker so they are not silently discarded.
- Check Neon for any remaining unpublished outbox rows, pending webhook deliveries, or pending parcel notification emails:
  - `delivery.outbox_events WHERE published_at IS NULL` (safe — will automatically publish on AWS once `OutboxRelay` starts)
  - `webhooks.deliveries WHERE status IN ('PENDING', 'FAILED')` (safe — `WebhookDispatcher` on AWS picks them up automatically)
  - `notifications.parcel_notification WHERE email_status IN ('PENDING', 'FAILED')` (safe — `ParcelEmailWorker` on AWS picks them up automatically)
  - `notifications.parcel_notification WHERE email_status = 'SENDING'` (wait for in-flight send to finish before stopping the worker).

### Step 4.3: Stop all remaining backends & confirm zero active Neon sessions

Stop the final backend instance and verify zero active connections remain on Neon:

**`[Ubuntu EC2]`**
```bash
docker run --rm \
  -e PGPASSWORD="$NEON_PASSWORD" \
  -e PGSSLMODE="require" \
  postgres:17 \
  psql -v ON_ERROR_STOP=1 -h "$NEON_HOST" -U "$NEON_USER" -d "$NEON_DB" -c "
    SELECT pid, usename, application_name, state, query_start
    FROM pg_stat_activity
    WHERE datname = current_database() AND pid <> pg_backend_pid();
  "
```

### Step 4.4: Detect any stranded events (read-only diagnostic)

If a developer stopped their local RabbitMQ earlier while events were already marked `published_at IS NOT NULL`, run this **read-only** diagnostic query to identify any stranded parcels (created/updated with a published outbox event, yet missing downstream pickup queue or customer notification rows):

**`[Ubuntu EC2]`**
```bash
docker run --rm \
  -e PGPASSWORD="$NEON_PASSWORD" \
  -e PGSSLMODE="require" \
  postgres:17 \
  psql -v ON_ERROR_STOP=1 -h "$NEON_HOST" -U "$NEON_USER" -d "$NEON_DB" -c "
    -- 1. Active CREATED parcels missing from dispatch.pickup_queue
    SELECT p.id, p.tracking_number, p.status, p.created_at
    FROM delivery.parcels p
    LEFT JOIN dispatch.pickup_queue q ON q.parcel_id = p.id
    WHERE p.status = 'CREATED' AND q.parcel_id IS NULL
    ORDER BY p.created_at DESC;

    -- 2. Published customer parcel events missing from notifications.parcel_notification
    SELECT o.event_id, o.parcel_id, o.event_type, o.published_at
    FROM delivery.outbox_events o
    JOIN delivery.parcels p ON p.id = o.parcel_id
    LEFT JOIN notifications.parcel_notification n ON n.event_id = o.event_id
    WHERE o.published_at IS NOT NULL
      AND p.customer_id IS NOT NULL
      AND n.event_id IS NULL
    ORDER BY o.published_at DESC
    LIMIT 50;
  "
```

> **NEVER blindly run `UPDATE delivery.outbox_events SET published_at = NULL` across historical rows.** That would replay every past status change and flood customers and merchants with duplicate notifications and duplicate webhooks.
>
> If specific recent `event_id`s are confirmed stranded (for example, a newly booked parcel missing from `dispatch.pickup_queue` right before freeze), reconcile **only those verified `event_id`s** individually *after* cutover — or wait until AWS is up and re-verify whether downstream consumers already processed a newer `parcel_version` (`notifications.parcel_event_progress` deduplicates by `parcel_version`, and `webhooks.deliveries` deduplicates by `(event_id, subscription_id)`).

---

## 5. Record Exact Source Row Counts & Dump Neon (`pg_dump`)

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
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
  psql -v ON_ERROR_STOP=1 -h "$NEON_HOST" -U "$NEON_USER" -d "$NEON_DB" -At -F '|' -f /work/row_counts.sql \
  > /opt/swiftdrop/migration/source_row_counts.txt

cat /opt/swiftdrop/migration/source_row_counts.txt
```

Dump using PostgreSQL 17 custom format (`-Fc`), stripping Neon-specific role ownership and ACLs (`--no-owner --no-privileges`):

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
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
sha256sum "$DUMP_FILE" > "${DUMP_FILE}.sha256"
ls -lh "$DUMP_FILE"
```

### Mandatory Archive Validation

Verify the dump checksum and confirm the archive contains the expected schemas and `flyway_schema_history`:

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
sha256sum -c "${DUMP_FILE}.sha256"

docker run --rm \
  -v /opt/swiftdrop/migration:/work:ro \
  postgres:17 \
  pg_restore --list "/work/$(basename "$DUMP_FILE")" \
  > /opt/swiftdrop/migration/dump_toc.txt

grep -E 'SCHEMA - (customer|delivery|dispatch|identity|merchants|notifications|payments|pricing|tracking|webhooks)|TABLE DATA public flyway_schema_history' \
  /opt/swiftdrop/migration/dump_toc.txt
```

**STOP if** `sha256sum -c` fails, `pg_restore --list` exits non-zero, or any expected schema / `flyway_schema_history` entry is missing.

Clear Neon credentials from your shell environment once the archive is verified:

**`[Ubuntu EC2]`**
```bash
unset NEON_PASSWORD NEON_USER NEON_HOST NEON_DB
```

---

## 6. Start Target Infrastructure Only (`postgres` and `rabbitmq`)

**Do NOT start `backend` yet.** Starting `postgres` first initializes the empty database and runs `postgres/init/01-create-app-user.sh` to create the non-superuser `DB_APP_USER` role cleanly.

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
cd /opt/swiftdrop/swiftdrop-deploy
./scripts/validate-prod-env.sh .env.production

docker compose --env-file .env.production -f docker-compose.prod.yml up -d postgres rabbitmq
docker compose --env-file .env.production -f docker-compose.prod.yml ps
```

Wait until both `postgres` and `rabbitmq` report `(healthy)`.

Safely read the database names/roles without sourcing `.env.production` and verify the target database is empty and `DB_APP_USER` is non-superuser:

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
cd /opt/swiftdrop/swiftdrop-deploy
PG_ADMIN=$(./scripts/read-env-var.sh .env.production POSTGRES_USER)
PG_DB=$(./scripts/read-env-var.sh .env.production POSTGRES_DB)
APP_USER=$(./scripts/read-env-var.sh .env.production DB_APP_USER)

docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  psql -v ON_ERROR_STOP=1 -U "$PG_ADMIN" -d "$PG_DB" -c "
    SELECT rolname, rolsuper, rolcreatedb, rolcreaterole, rolbypassrls
    FROM pg_roles
    WHERE rolname IN ('$PG_ADMIN', '$APP_USER')
    ORDER BY rolname;

    SELECT schema_name
    FROM information_schema.schemata
    WHERE schema_name NOT LIKE 'pg_%' AND schema_name <> 'information_schema'
    ORDER BY schema_name;
  "
```

**STOP if** `$APP_USER` does not exist, has `rolsuper = t` / `rolcreatedb = t` / `rolcreaterole = t`, or if application schemas already exist in the target database.

*(Note: If you are migrating onto an existing `postgres_data` volume created before `01-create-app-user.sh` existed, run `01-create-app-user.sh` manually inside the `postgres` container first so `$APP_USER` exists with least-privilege permissions.)*

---

## 7. Atomic Restore into Docker PostgreSQL (`pg_restore --single-transaction`)

`--single-transaction` (`-1`) combined with `--exit-on-error` wraps the entire restore in a single PostgreSQL transaction: if **any** DDL or `COPY` statement fails, PostgreSQL rolls back the entire restore automatically so no partial schema or half-loaded data is ever left behind. Passing `--role="$APP_USER"` assigns ownership of every restored schema, table, sequence, and index directly to the non-superuser application role.

*(Note: `--single-transaction` is intentionally used without `-j` parallel jobs or `--create` because PostgreSQL requires sequential execution inside a single transaction.)*

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
cd /opt/swiftdrop/swiftdrop-deploy
PG_ADMIN=$(./scripts/read-env-var.sh .env.production POSTGRES_USER)
PG_DB=$(./scripts/read-env-var.sh .env.production POSTGRES_DB)
APP_USER=$(./scripts/read-env-var.sh .env.production DB_APP_USER)

docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  pg_restore \
    -U "$PG_ADMIN" \
    -d "$PG_DB" \
    --single-transaction \
    --exit-on-error \
    --no-owner \
    --no-privileges \
    --role="$APP_USER" \
    --verbose \
  < "$DUMP_FILE"

docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  psql -v ON_ERROR_STOP=1 -U "$PG_ADMIN" -d "$PG_DB" -c "ANALYZE;"
```

**STOP if** `pg_restore` exits with a non-zero exit code. Because `--single-transaction` rolled back automatically, inspect the error, fix the root cause (never ignore errors), and retry cleanly.

---

## 8. Mandatory Post-Restore Validation & Stop Conditions

### Compare exact source vs. target row counts

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
cd /opt/swiftdrop/swiftdrop-deploy
PG_ADMIN=$(./scripts/read-env-var.sh .env.production POSTGRES_USER)
PG_DB=$(./scripts/read-env-var.sh .env.production POSTGRES_DB)
APP_USER=$(./scripts/read-env-var.sh .env.production DB_APP_USER)

docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  psql -v ON_ERROR_STOP=1 -U "$PG_ADMIN" -d "$PG_DB" -At -F '|' \
  < /opt/swiftdrop/migration/row_counts.sql \
  > /opt/swiftdrop/migration/target_row_counts.txt

diff -u /opt/swiftdrop/migration/source_row_counts.txt /opt/swiftdrop/migration/target_row_counts.txt
```

### Verify Flyway history, constraints, indexes, and non-superuser ownership

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  psql -v ON_ERROR_STOP=1 -U "$PG_ADMIN" -d "$PG_DB" -c "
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

### Mandatory STOP Conditions (Do NOT start `backend` unless ALL are true)

1. `pg_restore` exited `0`.
2. `diff -u source_row_counts.txt target_row_counts.txt` produced **zero output** (exit code `0`).
3. `all_succeeded = t` on `public.flyway_schema_history`.
4. Every schema's `owners` column equals `$APP_USER` (not `$PG_ADMIN`).
5. `$APP_USER` has `rolsuper = f`, `rolcreatedb = f`, `rolcreaterole = f`.

---

## 9. Safe Application Startup & Controlled-Access Acceptance Testing

### Step 9.1: Start `backend` first and verify strict Flyway validation

**`[Ubuntu EC2]`**
```bash
set -euo pipefail
cd /opt/swiftdrop/swiftdrop-deploy
docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build backend
docker compose --env-file .env.production -f docker-compose.prod.yml logs -f backend
```

Confirm in logs:
- Connected as non-superuser `DB_APP_USER`
- `Successfully validated 31 migrations` (with `FLYWAY_IGNORE_MIGRATION_PATTERNS=` empty)
- `Started SwiftdropBackendApplication`
- **Zero** `A webhook secret could not be decrypted` errors

### Step 9.2: Start `frontend` and `caddy` under controlled access

Before opening public traffic:
1. Optionally restrict AWS Security Group port `443` temporarily to `<YOUR_IP>/32` (after Caddy completes initial Let's Encrypt issuance over port `80`).
2. Start `frontend` and `caddy`:
   ```bash
   docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build frontend caddy
   docker compose --env-file .env.production -f docker-compose.prod.yml ps
   ```
3. Run controlled acceptance checks (using admin/internal test accounts only):
   - Existing users log in with existing passwords.
   - Existing parcels, histories, PDF receipts, and customer addresses load properly.
   - Existing delivered parcel proof photos still render from Cloudinary.
   - Existing merchant webhook subscriptions decrypt cleanly (trigger a test ping only on an authorized internal receiver).
   - Pending `delivery.outbox_events` (`published_at IS NULL`) drain to `0`.
4. Once acceptance testing passes, open Security Group port `443` to `0.0.0.0/0` and `::/0` (and switch public DNS if not already pointing to `<EC2_PUBLIC_IP>`).

---

## 10. Rollback Safety & Recovery Procedures

Rollback strategy depends strictly on whether **real production writes** have occurred on AWS PostgreSQL.

### Phase A: Rollback BEFORE production writes (maintenance window / controlled access)

If a defect is found **before** public users, merchants, or couriers have written new records to AWS PostgreSQL:
1. Stop AWS application containers (`docker compose --env-file .env.production -f docker-compose.prod.yml stop caddy frontend backend`).
2. Because Neon was frozen and untouched and zero production writes occurred on AWS, re-enabling the previous Neon environment is **lossless**.
3. **Guarded retry on a confirmed-unused target DB**: Only if you explicitly confirm zero production writes exist on the AWS database (e.g., Caddy was never opened to public traffic and `SELECT max(created_at) FROM delivery.parcels;` matches the Neon dump timestamp), you may reset the unused target volume before retrying Sections 6–8:
   ```bash
   # SAFETY CHECK: Confirm caddy is stopped and no production writes exist before resetting!
   cd /opt/swiftdrop/swiftdrop-deploy
   PG_ADMIN=$(./scripts/read-env-var.sh .env.production POSTGRES_USER)
   PG_DB=$(./scripts/read-env-var.sh .env.production POSTGRES_DB)
   docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
     psql -v ON_ERROR_STOP=1 -U "$PG_ADMIN" -d "$PG_DB" -c \
     "SELECT max(created_at) AS latest_parcel, count(*) AS total_parcels FROM delivery.parcels;"

   # ONLY after verifying this is a disposable/unused target database:
   docker compose --env-file .env.production -f docker-compose.prod.yml down
   # Inspect volume name first; never delete a volume with live production data:
   docker volume ls --filter name=postgres_data
   # docker volume rm <EXACT_CONFIRMED_UNUSED_VOLUME_NAME>
   ```

### Phase B: Rollback AFTER production writes (post-cutover live traffic)

Once live users, merchants, or couriers have created or updated records on AWS PostgreSQL, **reverting blindly to the frozen Neon database is NOT lossless** — any bookings, status updates, payments, user registrations, or webhook configs written after cutover would be lost or diverged.

Required procedure if an incident happens after live writes begin:
1. **Prefer forward-fix or code-only rollback** (keeping AWS PostgreSQL intact with all live writes).
2. **If you must freeze and recover**:
   - Stop `caddy`, `frontend`, and `backend` immediately to prevent further writes.
   - Take a full `pg_dump` backup of AWS PostgreSQL first (`/opt/swiftdrop/backups/backup.sh`) and verify its SHA-256 checksum.
   - Only revert to Neon if the team explicitly accepts exporting and reconciling post-cutover rows (`created_at >= <CUTOVER_UTC>`) from the AWS dump into Neon before reopening traffic.
3. Keep the frozen Neon database intact for at least 7 days of clean AWS operation, and store the verified cutover dump securely under `/opt/swiftdrop/backups/` (mode `600`).
