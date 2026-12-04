# SwiftDrop — AWS EC2 Production Deployment Guide

This guide walks through deploying the full SwiftDrop stack (Next.js frontend, Spring Boot backend, PostgreSQL 17, RabbitMQ 4, and Caddy 2 with automatic HTTPS) on a single Ubuntu AWS EC2 instance using Docker Compose.

> **Conventions used in this guide**
> - Commands marked **`[Windows PowerShell]`** are run on your local Windows laptop.
> - Commands marked **`[Ubuntu EC2]`** are run on the AWS EC2 server over SSH.
> - Values inside angle brackets like `<YOUR_DOMAIN>` or `<EC2_PUBLIC_IP>` are **placeholders** — replace them with your real values (without keeping the `< >` brackets).
> - Never commit `.env.production` or share real secrets in Git, issues, or pull requests.

---

## 1. AWS Account and Billing Safeguards

Before launching any EC2 instance, set up billing protection so you never receive an unexpected bill:

1. Sign in to the AWS Management Console as your IAM administrator user (avoid using the root account for daily work; enable MFA on both root and IAM admin).
2. Open **Billing and Cost Management** → **Budgets** → **Create budget**.
3. Choose **Customize (advanced)** → **Cost budget** → set a monthly limit (for example, `$15` or `$25` USD) and configure email alerts at **50%**, **80%**, and **100%** of actual and forecasted spend.
4. Open **Billing preferences** → enable **Receive AWS Free Tier alerts** and **Receive Billing Alerts**.
5. Pick one AWS Region close to Sri Lanka (for example, **`ap-south-1` (Mumbai)** or **`ap-southeast-1` (Singapore)**) and keep all resources (EC2, Elastic IP, EBS volume) in that same region.

---

## 2. EC2 Instance Creation & Recommended Sizing

### Recommended instance size and storage

| Resource | Recommended Minimum | Comfortable Production | Why |
|---|---|---|---|
| **OS Image (AMI)** | Ubuntu Server 24.04 LTS (64-bit x86) | Ubuntu Server 24.04 LTS (64-bit x86) | Long-term support, native Docker CE packages |
| **Instance Type** | **`t3.medium`** (2 vCPU, 4 GB RAM) | **`t3.large`** (2 vCPU, 8 GB RAM) | Building Spring Boot + Next.js + running JVM, PostgreSQL, RabbitMQ, and Caddy together needs at least 4 GB RAM (1 GB `t3.micro` will OOM during builds or runtime) |
| **Root EBS Volume** | **30 GB `gp3`** | **40–50 GB `gp3`** | Holds Docker images, build cache, PostgreSQL data, RabbitMQ data, and local backup dumps |
| **Swap File** | 2 GB swap file (configured below) | 2 GB swap file | Safety cushion during `docker compose build` |
| **Static IP** | **Elastic IP** attached to EC2 | **Elastic IP** attached to EC2 | Keeps the public IP unchanged across instance stops/starts |

### Launch steps (AWS Console)

1. Open **EC2** → **Instances** → **Launch instances**.
2. **Name**: `swiftdrop-prod`
3. **AMI**: Ubuntu Server 24.04 LTS (HVM), SSD Volume Type (`x86_64`).
4. **Instance type**: `t3.medium` (4 GB RAM) or larger.
5. **Key pair**: Click **Create new key pair** → Name `swiftdrop-prod-key` → Type `RSA` → Format `.pem` → download and save to `C:\Users\<YOUR_WINDOWS_USER>\.ssh\swiftdrop-prod-key.pem`.
6. **Network settings**: Create a new security group named `swiftdrop-prod-sg` (configured in Section 3 below).
7. **Configure storage**: `30` GiB `gp3` (encrypted recommended).
8. Click **Launch instance**.
9. Open **EC2** → **Network & Security** → **Elastic IPs** → **Allocate Elastic IP address** → **Actions** → **Associate Elastic IP address** → select `swiftdrop-prod`. Record this IP as `<EC2_PUBLIC_IP>`.

---

## 3. Security Group Configuration

Only Caddy's HTTP/HTTPS ports and SSH (restricted to your IP) should be open to the internet. **Never open PostgreSQL (5432), RabbitMQ (5672/15672), Backend (8080), Frontend (3000), Mailpit (8025/1025), or Adminer (8081).**

### Inbound rules for `swiftdrop-prod-sg`

| Type | Protocol | Port | Source | Purpose |
|---|---|---|---|---|
| SSH | TCP | 22 | **My IP** (`<YOUR_IP>/32`) | Admin SSH access only |
| HTTP | TCP | 80 | `0.0.0.0/0` and `::/0` | Let's Encrypt ACME challenge & HTTP → HTTPS redirect |
| HTTPS | TCP | 443 | `0.0.0.0/0` and `::/0` | Public HTTPS web app, API, OAuth, and WSS traffic |
| Custom UDP (optional) | UDP | 443 | `0.0.0.0/0` and `::/0` | HTTP/3 (QUIC) via Caddy |

### Outbound rules

Keep the default **All traffic** outbound (`0.0.0.0/0`) so the backend can reach Google OAuth, SMTP, Cloudinary, Gemini API, merchant HTTPS webhook URLs, and Let's Encrypt.

---

## 4. SSH Connection from Windows PowerShell

### Fix `.pem` key permissions (one-time)

**`[Windows PowerShell]`**
```powershell
$keyPath = "$HOME\.ssh\swiftdrop-prod-key.pem"
icacls $keyPath /inheritance:r
icacls $keyPath /grant:r "$($env:USERNAME):(R)"
```

### Connect to the EC2 instance

**`[Windows PowerShell]`**
```powershell
ssh -i "$HOME\.ssh\swiftdrop-prod-key.pem" ubuntu@<EC2_PUBLIC_IP>
```

Accept the host fingerprint prompt (`yes`) on first login.

### First-boot OS updates, firewall, and 2 GB swap file

**`[Ubuntu EC2]`**
```bash
sudo apt-get update && sudo apt-get upgrade -y
sudo apt-get install -y ca-certificates curl git gnupg ufw postgresql-client

# Add 2 GB swap cushion for Docker builds on 4 GB RAM instances
if [ ! -f /swapfile ]; then
  sudo fallocate -l 2G /swapfile
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
fi

# Configure UFW host firewall (defense-in-depth alongside AWS Security Group)
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw allow 443/udp
sudo ufw --force enable
sudo ufw status
```

---

## 5. Docker and Docker Compose Installation

Install official Docker Engine and the Docker Compose v2 plugin on Ubuntu 24.04:

**`[Ubuntu EC2]`**
```bash
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
  sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# Allow ubuntu user to run docker without sudo, and start Docker automatically on reboot
sudo usermod -aG docker "$USER"
sudo systemctl enable --now docker
```

Log out (`exit`) and SSH back in so your group membership takes effect, then verify:

**`[Ubuntu EC2]`**
```bash
docker --version
docker compose version
systemctl is-enabled docker
```

---

## 6. Cloning the Repositories

Clone all three repositories **side by side** under `/opt/swiftdrop` (or `~/swiftdrop`). `docker-compose.prod.yml` builds `../swiftdrop-backend` and `../swiftdrop-frontend` relative to `swiftdrop-deploy`.

**`[Ubuntu EC2]`**
```bash
sudo mkdir -p /opt/swiftdrop
sudo chown "$USER:$USER" /opt/swiftdrop
cd /opt/swiftdrop

git clone -b main https://github.com/SwiftDrop-Project/swiftdrop-deploy.git
git clone -b main https://github.com/SwiftDrop-Project/swiftdrop-backend.git
git clone -b main https://github.com/SwiftDrop-Project/swiftdrop-frontend.git

ls -la /opt/swiftdrop
```

Expected layout:
```text
/opt/swiftdrop/
├── swiftdrop-deploy/
├── swiftdrop-backend/
└── swiftdrop-frontend/
```

---

## 7. Domain and DNS Configuration

Caddy automatically obtains and renews a free Let's Encrypt TLS certificate as soon as your domain resolves to `<EC2_PUBLIC_IP>`.

1. At your DNS provider (Route 53, Cloudflare, Namecheap, etc.), create an **`A` record**:
   - **Name**: `swiftdrop` (for `swiftdrop.<YOUR_ROOT_DOMAIN>`) or `@` (for `<YOUR_ROOT_DOMAIN>`)
   - **Type**: `A`
   - **Value**: `<EC2_PUBLIC_IP>`
   - **TTL**: `300` seconds
   - If using Cloudflare, set Proxy status to **DNS only (grey cloud)** while issuing certificates and for direct WebSocket/Caddy TLS termination (or configure Cloudflare Full Strict SSL later).
2. Verify DNS propagation before starting Caddy:

**`[Windows PowerShell]`**
```powershell
Resolve-DnsName <YOUR_DOMAIN> -Type A
```

**`[Ubuntu EC2]`**
```bash
getent ahosts <YOUR_DOMAIN>
```

Confirm the returned IP matches `<EC2_PUBLIC_IP>`.

---

## 8. Production Environment Setup

Create `.env.production` from the template and lock down its file permissions:

**`[Ubuntu EC2]`**
```bash
cd /opt/swiftdrop/swiftdrop-deploy
cp .env.production.example .env.production
chmod 600 .env.production
```

Generate strong secrets (avoiding `$` characters because Docker Compose interpolates `$`):

**`[Ubuntu EC2]`**
```bash
# Run once per secret you need (POSTGRES_PASSWORD, RABBITMQ_PASSWORD, ADMIN_PASSWORD, JWT_SECRET, etc.)
openssl rand -base64 36 | tr -d '=\n'
```

> **CRITICAL FOR NEON DATA MIGRATION**
> If you are migrating existing data from the shared Neon database:
> - Preserve the effective **`WEBHOOK_ENCRYPTION_KEY`** (if it was empty on Neon, it used the Neon environment's `JWT_SECRET`) so existing encrypted merchant webhook signing secrets remain decryptable.
> - Preserve the effective **`VERIFICATION_CODE_SECRET`** (if empty on Neon, it derived from the Neon environment's `JWT_SECRET`).
> - Do not silently rotate these keys without re-encrypting or instructing merchants to rotate webhook secrets.

Edit `.env.production`:

**`[Ubuntu EC2]`**
```bash
nano .env.production
```

Fill in every section carefully:
- `SITE_ADDRESS=<YOUR_DOMAIN>` (example: `swiftdrop.example.com`)
- `CADDY_EMAIL=<YOUR_OPS_EMAIL>`
- `FRONTEND_URL=https://<YOUR_DOMAIN>` (no trailing slash)
- `NEXT_PUBLIC_API_URL=https://<YOUR_DOMAIN>/api/v1` (no trailing slash)
- `POSTGRES_DB=swiftdrop`, `POSTGRES_USER=swiftdrop`, `POSTGRES_PASSWORD=<STRONG_PASSWORD>`
- `RABBITMQ_USER=swiftdrop`, `RABBITMQ_PASSWORD=<STRONG_PASSWORD>`
- `SWIFTDROP_OUTBOX_RELAY_ENABLED=true`
- `SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED=true`
- `SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED=true`
- `JWT_SECRET=<AT_LEAST_32_CHARS>`
- `COOKIE_SECURE=true`
- `ADMIN_EMAIL=<ADMIN_EMAIL>`, `ADMIN_PASSWORD=<STRONG_ADMIN_PASSWORD>`
- `SEED_DEMO_USERS=false`
- `FLYWAY_IGNORE_MIGRATION_PATTERNS=` (leave empty so missing/future migrations fail loudly)
- External integration values from Sections 10–11 below.

Run the preflight validator (never prints secrets):

**`[Ubuntu EC2]`**
```bash
chmod +x scripts/validate-prod-env.sh
./scripts/validate-prod-env.sh .env.production
```

Fix any reported `ERROR` before proceeding.

---

## 9. Caddy HTTPS Configuration

`Caddyfile` is already configured for same-origin HTTPS routing:

| Incoming Path | Upstream Service | Purpose |
|---|---|---|
| `/api/v1` and `/api/v1/*` | `backend:8080` | REST API, multipart proof uploads (up to 10 MB proxy ceiling; backend enforces 5 MB photo / 6 MB multipart), PDF receipt downloads, STOMP WebSockets (`/api/v1/ws` and `/api/v1/ws/public`) |
| `/oauth2/*` | `backend:8080` | Google OAuth2 sign-in initiation (`/oauth2/authorization/google`) |
| `/login/oauth2/*` | `backend:8080` | Google OAuth2 callback (`/login/oauth2/code/google`) |
| `/actuator/health` | `backend:8080` | Minimal `{"status":"UP"}` health probe (details disabled) |
| All other paths (`/*`, including `/login`) | `frontend:3000` | Next.js pages, static assets, `/auth/callback`, role portals |

- Swagger UI (`/swagger-ui*`) and OpenAPI (`/v3/api-docs*`) are disabled in production (`SPRINGDOC_SWAGGER_UI_ENABLED=false`, `SPRINGDOC_API_DOCS_ENABLED=false`) and not routed to the backend.
- TLS certificates are stored persistently in the `caddy_data` Docker named volume.
- Caddy automatically forwards `X-Forwarded-Proto`, `X-Forwarded-For`, and `Host`, and the backend runs with `SERVER_FORWARD_HEADERS_STRATEGY=native` (Tomcat `RemoteIpValve`, trusting only internal Docker RFC 1918 proxy IPs) so OAuth redirect URIs use `https://` and per-IP rate limiters see real client IPs.

---

## 10. Neon Database Backup and Migration

If you are migrating existing data from the shared Neon database into the EC2 Docker PostgreSQL container, **stop here and follow [docs/DATABASE_MIGRATION.md](./DATABASE_MIGRATION.md) BEFORE starting the `backend` container for the first time.**

Summary of safe order when migrating:
1. Start **only** `postgres` and `rabbitmq`.
2. Restore the Neon dump into Docker `postgres` and verify exact row counts.
3. Start `backend` (Flyway validates `public.flyway_schema_history` cleanly against the restored schema).
4. Start `frontend` and `caddy`.

For a **brand-new empty database** (no Neon migration), you can start the full stack directly in Section 13.

---

## 11. External Integrations Configuration

### A. Google OAuth2 (Manual Google Cloud Console Steps)

1. Open [Google Cloud Console](https://console.cloud.google.com) → select the SwiftDrop project.
2. Go to **APIs & Services** → **Credentials** (or **Google Auth Platform** → **Clients**).
3. Create a new **OAuth client ID** of type **Web application** (recommended: separate production client from local dev, or add the production URI to the existing client):
   - **Name**: `SwiftDrop Production`
   - **Authorized JavaScript origins**: `https://<YOUR_DOMAIN>`
   - **Authorized redirect URIs** (must match character-for-character, no trailing slash):
     ```text
     https://<YOUR_DOMAIN>/login/oauth2/code/google
     ```
4. Under **OAuth consent screen / Audience**:
   - While in **Testing** mode, add every test user email under **Test users**.
   - For public users, submit the consent screen for **Production** publishing (SwiftDrop only requests non-sensitive `openid`, `email`, `profile` scopes).
5. Put the credentials into `.env.production`:
   ```env
   NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED=true
   GOOGLE_CLIENT_ID=<YOUR_GOOGLE_CLIENT_ID>
   GOOGLE_CLIENT_SECRET=<YOUR_GOOGLE_CLIENT_SECRET>
   ```
   > Because `NEXT_PUBLIC_GOOGLE_LOGIN_ENABLED` is baked into the Next.js bundle at build time, always rebuild the `frontend` image (`docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build frontend`) after changing it.

### B. SMTP Email (Gmail or Transactional SMTP)

- **Gmail SMTP** (up to ~500 emails/day): Enable 2-Step Verification on the Gmail account, generate a 16-character App Password at https://myaccount.google.com/apppasswords (remove spaces), and set:
  ```env
  MAIL_HOST=smtp.gmail.com
  MAIL_PORT=587
  MAIL_SMTP_AUTH=true
  MAIL_STARTTLS=true
  MAIL_USERNAME=<YOUR_GMAIL_ADDRESS>
  MAIL_PASSWORD=<16_CHAR_APP_PASSWORD_NO_SPACES>
  MAIL_FROM=SwiftDrop <<YOUR_GMAIL_ADDRESS>>
  EMAIL_MX_CHECK=true
  ```
- **Amazon SES / Postmark / SendGrid** (recommended for higher volume): use the provider's SMTP host, port `587`, SMTP credentials, and a verified `MAIL_FROM` domain.
- `MAIL_DEBUG` is locked to `false` in `docker-compose.prod.yml` so SMTP credentials are never logged.

### C. Cloudinary (Proof-of-Delivery Photo Storage)

1. Open [Cloudinary Console](https://console.cloudinary.com) → **Settings** → **API Keys**.
2. Copy the **API Environment variable** (`cloudinary://<API_KEY>:<API_SECRET>@<CLOUD_NAME>`).
3. In `.env.production`:
   ```env
   PROOF_STORAGE_PROVIDER=cloudinary
   CLOUDINARY_URL=cloudinary://<API_KEY>:<API_SECRET>@<CLOUD_NAME>
   CLOUDINARY_PROOF_FOLDER=swiftdrop/proof-of-delivery
   PROOF_PHOTO_ORPHAN_MAX_AGE=24h
   ```
4. **Never** use `memory` in production, and **never** expose `CLOUDINARY_URL` to the frontend. If you migrated from Neon, use the **same Cloudinary cloud account and folder** so existing `delivery.proof_photos` records remain downloadable.

### D. Google Gemini (AI Delivery Assistant)

1. Generate an API key at https://aistudio.google.com/apikey.
2. In `.env.production`:
   ```env
   ASSISTANT_PROVIDER=gemini
   GEMINI_API_KEY=<YOUR_GEMINI_API_KEY>
   GEMINI_MODEL=gemini-3.5-flash
   ASSISTANT_MESSAGES_PER_MINUTE=20
   ```
3. If Gemini is temporarily unreachable or rate-limited, SwiftDrop automatically falls back to its built-in deterministic rules provider. You can verify which provider answered by checking the `"provider"` field (`"gemini"` vs `"rules"`) in `POST /api/v1/assistant/chat`.

---

## 12. Production Build and Startup

From `/opt/swiftdrop/swiftdrop-deploy`:

### Validate configuration

**`[Ubuntu EC2]`**
```bash
cd /opt/swiftdrop/swiftdrop-deploy
./scripts/validate-prod-env.sh .env.production
docker compose --env-file .env.production -f docker-compose.prod.yml config --quiet
```

### Build and start (fresh DB, or after completing Section 10 Neon restore)

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build
```

Watch container status and logs:

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml ps
docker compose --env-file .env.production -f docker-compose.prod.yml logs -f backend caddy
```

Look for:
- `Started SwiftdropBackendApplication` in `backend` logs
- `Proof-of-delivery photos are stored as private Cloudinary assets.` in `backend` logs
- **No** `Outbox relay is off` notice in `backend` logs
- Certificate issuance success in `caddy` logs

---

## 13. Health Verification and End-to-End Smoke Tests

### Verify only ports 80 and 443 are published

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml ps
sudo ss -tulpn | grep -E ':(80|443|5432|5672|15672|8080|3000|8025|8081)\b'
```

Expected: Only ports `80` and `443` appear bound to public interfaces (`0.0.0.0` / `::`).

### Verify HTTPS health, API, and frontend

**`[Ubuntu EC2]`** (or **`[Windows PowerShell]`** using `curl.exe`)
```bash
# Backend health via Caddy HTTPS
curl -fsS https://<YOUR_DOMAIN>/actuator/health
# Expected: {"status":"UP"}

# Public metadata API via Caddy HTTPS
curl -fsS https://<YOUR_DOMAIN>/api/v1/meta/districts | head -c 200

# Frontend login page via Caddy HTTPS
curl -fsSI https://<YOUR_DOMAIN>/login | head -n 10

# Confirm Swagger UI is NOT exposed publicly (should return 404)
curl -s -o /dev/null -w "%{http_code}\n" https://<YOUR_DOMAIN>/swagger-ui.html

# Confirm Google OAuth redirect uses https://<YOUR_DOMAIN>/login/oauth2/code/google (when Google is enabled)
curl -sSI https://<YOUR_DOMAIN>/oauth2/authorization/google | grep -i '^location:'
```

### Verify RabbitMQ queues and consumers

**`[Ubuntu EC2]`**
```bash
docker compose --env-file .env.production -f docker-compose.prod.yml exec rabbitmq \
  rabbitmqctl list_queues name messages consumers durable
```

Expected: `dispatch.q`, `notifications.q`, `webhooks.q`, `notifications.dlq`, and an auto-named tracking queue exist, with active consumers on `dispatch.q`, `notifications.q`, `webhooks.q`, and the tracking queue.

### Post-deploy manual checklist in a browser

1. Open `https://<YOUR_DOMAIN>` — confirm valid padlock icon (HTTPS), no mixed-content errors, and no requests to `localhost` in DevTools Network tab.
2. Log in as Admin (`ADMIN_EMAIL` / `ADMIN_PASSWORD`) → verify `SD_TOKEN` cookie has `HttpOnly`, `Secure`, `SameSite=Lax`.
3. Open **Admin → Settings / System Info** → confirm Database `Connected`, RabbitMQ `Connected`, Outbox Relay `Enabled`.
4. Test **Continue with Google** (if enabled) → confirm redirect to Google and return to `https://<YOUR_DOMAIN>/auth/callback`.
5. Test **Live Tracking** (`/track` and `/dispatcher/tracking`) → confirm WebSocket connects over `wss://<YOUR_DOMAIN>/api/v1/ws/public` and `wss://<YOUR_DOMAIN>/api/v1/ws` (status `101 Switching Protocols`).
6. Test **AI Assistant** → verify `"provider": "gemini"` (when `GEMINI_API_KEY` is configured).
7. Test **Courier proof upload** (on a test parcel) → confirm upload succeeds against Cloudinary and photo downloads via backend.
8. Test **Email delivery** (registration or password reset on your own inbox).

---

## 14. Automated Database Backups and Recovery

### Manual backup

**`[Ubuntu EC2]`**
```bash
mkdir -p /opt/swiftdrop/backups
chmod 700 /opt/swiftdrop/backups

cd /opt/swiftdrop/swiftdrop-deploy
set -a; . ./.env.production; set +a

BACKUP_FILE="/opt/swiftdrop/backups/swiftdrop_$(date -u +%Y%m%dT%H%M%SZ).dump"
docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc --no-owner --no-privileges \
  > "$BACKUP_FILE"
chmod 600 "$BACKUP_FILE"
ls -lh "$BACKUP_FILE"
```

### Daily automated backup via cron (keeps last 14 days)

**`[Ubuntu EC2]`**
```bash
cat <<'EOF' > /opt/swiftdrop/backups/backup.sh
#!/usr/bin/env bash
set -euo pipefail
cd /opt/swiftdrop/swiftdrop-deploy
set -a; . ./.env.production; set +a
TS=$(date -u +%Y%m%dT%H%M%SZ)
OUT="/opt/swiftdrop/backups/swiftdrop_${TS}.dump"
docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc --no-owner --no-privileges > "$OUT"
chmod 600 "$OUT"
find /opt/swiftdrop/backups -name 'swiftdrop_*.dump' -mtime +14 -delete
EOF
chmod 700 /opt/swiftdrop/backups/backup.sh

# Run daily at 02:30 UTC (08:00 Sri Lanka time)
(crontab -l 2>/dev/null; echo "30 2 * * * /opt/swiftdrop/backups/backup.sh >> /opt/swiftdrop/backups/backup.log 2>&1") | crontab -
```

Consider also syncing `/opt/swiftdrop/backups/` to an encrypted private S3 bucket using `aws s3 sync` with an EC2 IAM Instance Profile.

### Restore from a backup

**`[Ubuntu EC2]`**
```bash
cd /opt/swiftdrop/swiftdrop-deploy
set -a; . ./.env.production; set +a

# Stop app containers first so no writes occur during restore
docker compose --env-file .env.production -f docker-compose.prod.yml stop caddy frontend backend

# Restore into a fresh database (or target database)
docker compose --env-file .env.production -f docker-compose.prod.yml exec -T postgres \
  pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner --no-privileges --exit-on-error \
  < /opt/swiftdrop/backups/<BACKUP_FILENAME>.dump

# Restart application stack
docker compose --env-file .env.production -f docker-compose.prod.yml up -d
```

---

## 15. Server Reboot Recovery

Because Docker is enabled via `systemctl enable docker`, every service in `docker-compose.prod.yml` has `restart: unless-stopped`, and PostgreSQL, RabbitMQ, and Caddy use named Docker volumes (`postgres_data`, `rabbitmq_data`, `caddy_data`, `caddy_config`), the entire stack recovers automatically after an EC2 reboot.

Verify after a planned test reboot:

**`[Ubuntu EC2]`**
```bash
sudo reboot
# Wait ~60 seconds, then SSH back in and run:
cd /opt/swiftdrop/swiftdrop-deploy
docker compose --env-file .env.production -f docker-compose.prod.yml ps
curl -fsS https://<YOUR_DOMAIN>/actuator/health
```

---

## 16. Future Deployments and Rollback

### Deploying updates

**`[Ubuntu EC2]`**
```bash
# 1. Always take a database backup first
/opt/swiftdrop/backups/backup.sh

# 2. Record current commits for rollback
for repo in swiftdrop-deploy swiftdrop-backend swiftdrop-frontend; do
  echo "$repo: $(git -C /opt/swiftdrop/$repo rev-parse HEAD)"
done

# 3. Pull latest main
git -C /opt/swiftdrop/swiftdrop-deploy pull --ff-only origin main
git -C /opt/swiftdrop/swiftdrop-backend pull --ff-only origin main
git -C /opt/swiftdrop/swiftdrop-frontend pull --ff-only origin main

# 4. Validate env and rebuild/restart
cd /opt/swiftdrop/swiftdrop-deploy
./scripts/validate-prod-env.sh .env.production
docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build

# 5. Verify health
docker compose --env-file .env.production -f docker-compose.prod.yml ps
curl -fsS https://<YOUR_DOMAIN>/actuator/health
```

### Rolling back

- **Code-only rollback (no new Flyway migrations applied):**
  Checkout the previous commit SHAs recorded in Step 2 and run:
  ```bash
  docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build
  ```
- **Rollback when a new Flyway migration already ran:**
  Never delete rows from `flyway_schema_history` manually. Instead, stop `caddy`, `frontend`, and `backend`, restore the pre-deployment `.dump` backup from Step 1 (Section 14), checkout the previous commit SHAs, and start the stack again.

---

## 17. Common Errors and Troubleshooting

| Symptom | Likely Cause | Fix |
|---|---|---|
| `docker compose` exits immediately with `... must be set in .env.production` | Missing mandatory variable or forgot `--env-file .env.production` | Always pass `--env-file .env.production` and run `./scripts/validate-prod-env.sh .env.production`. |
| Caddy fails to issue TLS certificate | DNS `A` record not pointing to `<EC2_PUBLIC_IP>`, or AWS Security Group / UFW blocking port 80/443 | Verify `Resolve-DnsName <YOUR_DOMAIN>`, check port 80/443 rules, inspect `docker compose --env-file .env.production -f docker-compose.prod.yml logs caddy`. |
| Google OAuth returns `Error 400: redirect_uri_mismatch` | Google Cloud Console redirect URI does not match `https://<YOUR_DOMAIN>/login/oauth2/code/google` | Update Authorized Redirect URI in Google Cloud Console; confirm `SERVER_FORWARD_HEADERS_STRATEGY=native` is set in `docker-compose.prod.yml`. |
| Users logged out immediately after login | `COOKIE_SECURE=true` accessed over plain HTTP, or `FRONTEND_URL` mismatch | Access exclusively via `https://<YOUR_DOMAIN>` matching `FRONTEND_URL` (no trailing slash). |
| WebSocket fails to connect (live tracking falls back to polling) | `NEXT_PUBLIC_API_URL` still points to `http://localhost:8080/api/v1` or `FRONTEND_URL` has a trailing slash | Fix `.env.production` (`NEXT_PUBLIC_API_URL=https://<YOUR_DOMAIN>/api/v1`, `FRONTEND_URL=https://<YOUR_DOMAIN>`) and rebuild `frontend` + recreate `backend`. |
| Courier photo upload returns `503` | `PROOF_STORAGE_PROVIDER` or `CLOUDINARY_URL` misconfigured | Set `PROOF_STORAGE_PROVIDER=cloudinary` and valid `CLOUDINARY_URL=cloudinary://<key>:<secret>@<cloud>` and recreate `backend`. |
| Flyway fails at startup with missing/future migration error | Database schema does not match backend JAR's migrations | Verify you checked out the exact intended `swiftdrop-backend` commit and restored the right Neon dump. Never disable validation or run `flyway repair` blindly. |
| Parcel webhooks / live tracking / pickup queue / parcel emails don't update | One of the worker flags was turned off | Confirm `SWIFTDROP_OUTBOX_RELAY_ENABLED=true`, `SWIFTDROP_NOTIFICATIONS_CONSUMER_ENABLED=true`, `SWIFTDROP_NOTIFICATIONS_EMAIL_WORKER_ENABLED=true`, and `SWIFTDROP_WEBHOOKS_DISPATCHER_ENABLED=true`. |
| AI assistant always returns plain rules replies | `GEMINI_API_KEY` empty/invalid or Gemini quota hit | Check `backend` logs for `Gemini answered HTTP ...`; verify `ASSISTANT_PROVIDER=gemini` and `GEMINI_API_KEY`. |
| Build runs out of memory (exit code 137) | Instance RAM too small (< 4 GB) or no swap | Use `t3.medium` (4 GB RAM) and ensure the 2 GB swap file from Section 4 is active (`free -h`). |
