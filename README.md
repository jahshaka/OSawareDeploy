# OSAWARE Backend

Multi-tenant backend for OSAWARE. Handles user registration, session auth, persistent storage of BASIC programs and text assets via envelopes, and binary asset storage via filesystem. Step 4 of the multi-tenancy plan — see `docs/OSAWARE_Step4_Handoff.md` in the main project for the full architectural rationale.

## Architecture summary

- **Node.js** HTTP server, no framework (`http` module + hand-written router)
- **SQLite** via `better-sqlite3` for users, sessions, envelopes, binary metadata
- **bcrypt** for password hashing (cost 12)
- **Server-side sessions** via HttpOnly cookies, 30-day sliding expiry
- **Binary assets** stored on the filesystem under `data/users/<user_id>/`
- **~1000 lines of code total** across `server.js`, `routes.js`, `auth.js`, `db.js`

## File layout

```
osaware-backend/
├── package.json         npm dependencies
├── schema.sql           SQLite schema (4 tables, runnable)
├── server.js            HTTP entry, body parsing, routing
├── routes.js            9 endpoint handlers
├── auth.js              bcrypt, cookies, PATH SANITISATION (security-critical)
├── db.js                SQLite wrapper, prepared statements
├── test_unit.js         pure-JS unit tests — no network needed
├── test_api.js          integration tests — needs running server
└── README.md            this file
```

## Quick start — local dev

```bash
cd osaware-backend
npm install                    # installs better-sqlite3, bcrypt (~30s)
node server.js                 # listens on port 3000
# in another terminal:
node test_api.js               # runs the full integration suite
```

The server creates a `data/` directory on first run, containing:
- `data/osaware.db` — SQLite database
- `data/users/` — binary asset storage (empty initially)

These are safe to delete between runs for a clean state.

### Environment variables

| Variable             | Default        | Purpose                                          |
|----------------------|----------------|--------------------------------------------------|
| `OSAWARE_PORT`       | `3000`         | HTTP port                                        |
| `OSAWARE_DATA_DIR`   | `./data`       | Where the database and binary assets live       |
| `OSAWARE_PRODUCTION` | unset          | Set to `1` to enable `Secure; SameSite=Strict` cookies (requires HTTPS) |
| `OSAWARE_CORS_ORIGIN`| unset          | Allowed origin for CORS (e.g. `http://localhost:8080`). If unset, no CORS headers sent. |
| `OSAWARE_COOKIE_DOMAIN` | unset       | Set to `.osaware.com` (with leading dot) so the session cookie is shared across www and admin subdomains. Leave unset for local dev. **Required for v1.1 admin panel.** |
| `OSAWARE_IP_HASH_SALT` | unset (warning logged) | Per-deployment random secret used to hash client IPs in the `login_events` table. Generate ONCE with `openssl rand -hex 32` and never change it. Empty value is permitted (logs a warning) but provides no real privacy if the DB leaks. |
| `OSAWARE_LOGIN_EVENT_RETENTION_DAYS` | `30` | How many days of login events to retain before the daily cleanup prunes them. |

#### About the IP hash salt (v1.1+)

The `login_events` table stores hashed client IPs (sha256 of `salt + IP`, truncated to 16 hex chars) so the admin panel can count unique visitors without storing actual IP addresses. The salt is critical: without it, an attacker who obtained a DB dump could trivially reverse the hashes by computing sha256 of every possible IPv4 address.

Generate it once during initial deployment and bake it into the systemd unit:

```bash
openssl rand -hex 32
# Copy the output, paste into the systemd Environment= line below
```

**Never rotate the salt after deployment.** Rotation would invalidate every previously-recorded hash for uniqueness counting purposes (the same IP would suddenly hash to a different value, making "X unique visitors" undercount). If you absolutely must rotate (e.g. you accidentally committed the salt to a public git repo), accept that historical uniqueness counts will be wrong for the next 30 days until the retention cron prunes the old hashes.

### Testing

Two test files:

**`test_unit.js`** — exercises pure-JS functions (path sanitisation, cookie parsing, session id generation, input validators). No database, no network, no bcrypt. Runs in ~100ms. **This is the security-critical test** — 33 of its 77 assertions verify that malicious paths are rejected.

```bash
node test_unit.js
```

**`test_api.js`** — integration test against a running server. Exercises every endpoint via `fetch()`, including multi-user isolation, path traversal rejection, and round-tripping of envelopes and binaries. Target: 50+ assertions.

```bash
# Terminal 1:
node server.js

# Terminal 2:
node test_api.js
```

The test uses random usernames (prefixed with `test_<timestamp>_`) so repeat runs don't collide. If you want a completely clean database between test runs, delete `data/osaware.db` and restart the server.

## API reference

See `docs/OSAWARE_Step4_Handoff.md` section "Decision 5 — API surface" for the canonical spec. Summary:

| Method | Path                  | Purpose                               | Auth   |
|--------|-----------------------|---------------------------------------|--------|
| POST   | `/api/register`       | Create account, auto-login            | none   |
| POST   | `/api/login`          | Log in, set session cookie            | none   |
| POST   | `/api/logout`         | Clear session, clear cookie           | cookie |
| GET    | `/api/whoami`         | Return current user or null           | none   |
| POST   | `/api/password`       | Change own password (v1.3+)           | cookie |
| POST   | `/api/archive-self`   | Self-archive own account (v1.3+)      | cookie |
| GET    | `/api/storage`        | Return envelopes + binary manifest    | cookie |
| POST   | `/api/storage`        | Update one or more envelope slots     | cookie |
| GET    | `/api/blob/:path`     | Download a binary asset               | cookie |
| PUT    | `/api/blob/:path`     | Upload a binary asset                 | cookie |
| DELETE | `/api/blob/:path`     | Delete a binary asset                 | cookie |
| GET    | `/api/health`         | Health check                          | none   |

Admin endpoints (gated by `requireAdmin`, available only on the admin subdomain):

| Method | Path                                       | Purpose                            |
|--------|--------------------------------------------|------------------------------------|
| GET    | `/api/admin/whoami`                        | Verify session is admin            |
| GET    | `/api/admin/stats`                         | Dashboard stats                    |
| GET    | `/api/admin/users?archived=live\|archived\|all` | Paginated user list with filter |
| GET    | `/api/admin/events`                        | Paginated event list               |
| GET    | `/api/admin/users/:id`                     | User detail (identity + activity)  |
| GET    | `/api/admin/users/:id/binaries`            | Paginated binary asset list        |
| GET    | `/api/admin/users/:id/events`              | Paginated user event list          |
| DELETE | `/api/admin/users/:id`                     | Hard delete (no recovery)          |
| POST   | `/api/admin/users/:id/reset-password`      | Reset password                     |
| POST   | `/api/admin/users/:id/archive`             | Soft delete (v1.3+, frees username)|

### v1.3 schema migration

v1.3 adds two columns to the `users` table to support account archival:
- `archived_at INTEGER` — epoch seconds when archived, NULL for live accounts
- `original_username TEXT` — preserved name; live `username` becomes a tombstone like `[archived 42 @ 1712743200]` so the original name is freed for re-registration

The migration runs automatically on first startup after the v1.3 deploy. It's idempotent (uses `PRAGMA table_info` to check before running `ALTER TABLE`) and backward-compatible — existing rows get NULL in the new columns and continue to work unchanged.

All JSON except `GET /api/blob` (raw bytes) and `PUT /api/blob` (accepts raw bytes).

## Manual curl testing

Once the server is running, you can exercise it by hand. Note the `-c cookies.txt` / `-b cookies.txt` for session cookie persistence.

```bash
# Register
curl -i -c cookies.txt -H 'Content-Type: application/json' \
  -d '{"username":"alice","password":"hunter2"}' \
  http://localhost:3000/api/register

# Whoami (should show alice)
curl -b cookies.txt http://localhost:3000/api/whoami

# Write an envelope
curl -i -b cookies.txt -H 'Content-Type: application/json' \
  -d '{"slot_name":"files_committed","envelope_json":"{\"v\":1,\"crc\":\"deadbeef\",\"ts\":1,\"data\":[]}"}' \
  http://localhost:3000/api/storage

# Read it back
curl -b cookies.txt http://localhost:3000/api/storage

# Upload a binary
echo "fake image bytes" > test.png
curl -i -b cookies.txt -H 'Content-Type: image/png' \
  --data-binary @test.png \
  http://localhost:3000/api/blob/test.png

# Download it
curl -b cookies.txt http://localhost:3000/api/blob/test.png -o downloaded.png

# Delete it
curl -X DELETE -b cookies.txt http://localhost:3000/api/blob/test.png

# Logout
curl -i -X POST -b cookies.txt http://localhost:3000/api/logout
```

## Security considerations

See `docs/OSAWARE_Step4_Handoff.md` section "Security — non-negotiable" for the full security posture. The key invariants enforced by this codebase:

1. **Path traversal**: every filesystem path from the client goes through `sanitiseAssetPath()` in `auth.js`. Rejects `..`, absolute paths, null bytes, backslashes, colons, newlines, unicode, anything outside `[A-Za-z0-9._-]`, more than 8 segments, segments longer than 64 chars, total paths over 512 chars. 33 unit tests cover this.

2. **Per-user isolation**: `user_id` is always read from the server-side session, never from the client. Even if a malicious client knows another user's asset path, they can't access it because the filesystem path is built from `session.user_id`, not from user input.

3. **Password hashing**: bcrypt cost 12, constant-time compare, malformed hashes treated as "wrong password" rather than crashes.

4. **Session entropy**: 32 random bytes from `crypto.randomBytes`, base64url encoded. Resistant to brute force.

5. **Cookie flags**: `HttpOnly` always; `Secure; SameSite=Strict` in production. Dev mode relaxes to `SameSite=Lax` so local frontend can send cookies across origins.

6. **Input size limits**: envelopes max 1 MB, binaries max 10 MB, request bodies max 15 MB, usernames 3-32 chars, passwords 6-128 chars.

## Deploying to AWS Lightsail

Proven runbook — this is exactly how the production instance at `https://www.osaware.com/` was set up. Runs on the $5/month Ubuntu 22.04 tier. Roughly 30-45 minutes end-to-end for a fresh box.

### Phase 1 — prerequisites

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y curl ca-certificates gnupg build-essential python3 \
                    git unzip nginx ufw dnsutils sqlite3
```

### Phase 2 — Node.js 20 LTS via NodeSource

```bash
curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
sudo apt install -y nodejs
node --version   # v20.x
```

### Phase 3 — service user (nologin, no SSH)

```bash
sudo useradd --system --shell /usr/sbin/nologin --home /srv/osaware --create-home osaware
```

To run commands as this user later: `sudo -u osaware <command>` (since it has no shell, you can't `su` into it normally).

### Phase 4 — directory layout

```bash
sudo mkdir -p /srv/osaware /srv/osaware-data/users /srv/backups /var/log/osaware
sudo chown -R osaware:osaware /srv/osaware /srv/osaware-data /var/log/osaware
sudo chmod 755 /srv/osaware /srv/osaware-data /srv/osaware-data/users
# 755 on the top-level dirs lets ubuntu `cd` in and `ls` for inspection,
# but files inside are still owned by osaware:osaware so they're write-protected.
```

### Phase 5 — upload backend code

From your local machine:

```bash
scp -i lightsail-key.pem osaware-backend-v0.1.zip ubuntu@YOUR_LIGHTSAIL_IP:/tmp/
```

On the Lightsail box:

```bash
sudo unzip /tmp/osaware-backend-v0.1.zip -d /tmp/
sudo cp -r /tmp/osaware-backend/* /srv/osaware/
sudo chown -R osaware:osaware /srv/osaware
rm -rf /tmp/osaware-backend /tmp/osaware-backend-v0.1.zip
```

### Phase 6 — install dependencies

```bash
cd /srv/osaware
sudo -u osaware npm install --omit=dev
```

Should take 30-60 seconds. If `better-sqlite3` or `bcrypt` try to build from source rather than using a prebuilt binary, the `build-essential` + `python3` from Phase 1 cover it.

### Phase 7 — unit test + first-boot smoke test

```bash
sudo -u osaware node /srv/osaware/test_unit.js
# Expected: === 77 passed, 0 failed ===

# One-time manual boot to verify it comes up
sudo -u osaware OSAWARE_DATA_DIR=/srv/osaware-data node /srv/osaware/server.js
# In another SSH session:
curl http://localhost:3000/api/health
# Expected: {"ok":true,"name":"osaware-backend"}
# Then Ctrl+C the server — systemd will manage it from here on.
```

### Phase 8 — systemd service

```bash
sudo tee /etc/systemd/system/osaware.service > /dev/null <<'EOF'
[Unit]
Description=OSAWARE Backend
After=network.target

[Service]
Type=simple
User=osaware
Group=osaware
WorkingDirectory=/srv/osaware
ExecStart=/usr/bin/node /srv/osaware/server.js

Environment=NODE_ENV=production
Environment=OSAWARE_PORT=3000
Environment=OSAWARE_DATA_DIR=/srv/osaware-data
Environment=OSAWARE_PRODUCTION=1
Environment=OSAWARE_COOKIE_DOMAIN=.osaware.com
Environment=OSAWARE_IP_HASH_SALT=REPLACE_ME_GENERATE_WITH_OPENSSL
Environment=OSAWARE_LOGIN_EVENT_RETENTION_DAYS=30

NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/srv/osaware-data /var/log/osaware

Restart=on-failure
RestartSec=5
StandardOutput=append:/var/log/osaware/server.log
StandardError=append:/var/log/osaware/server-error.log

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable osaware
sudo systemctl start osaware
sudo systemctl status osaware      # should show active (running)
curl http://localhost:3000/api/health
```

**Note:** `OSAWARE_PRODUCTION=1` enables the `Secure; SameSite=Strict` cookie flags, which means session cookies won't work over plain HTTP. Until HTTPS is set up in Phase 11, you can still exercise the API with curl's explicit cookie jar (`-c cookies.txt -b cookies.txt`), but browser logins will fail. That's expected — don't troubleshoot until after HTTPS.

### Phase 9 — nginx reverse proxy (same-server hosting: frontend + API)

```bash
sudo mkdir -p /srv/osaware-frontend
sudo chown -R ubuntu:www-data /srv/osaware-frontend
sudo chmod 755 /srv/osaware-frontend

# Upload the OSAWARE frontend (V7B20.zip)
# From your local machine:
# scp ngbasic-Alpha-V7B20.zip ubuntu@LIGHTSAIL_IP:/tmp/
# Then on Lightsail:
cd /tmp
unzip ngbasic-Alpha-V7B20.zip -d /tmp/osaware-extract
cp -r /tmp/osaware-extract/* /srv/osaware-frontend/
rm -rf /tmp/osaware-extract /tmp/ngbasic-Alpha-V7B20.zip
```

nginx site config:

```bash
sudo tee /etc/nginx/sites-available/osaware > /dev/null <<'EOF'
server {
    listen 80;
    listen [::]:80;
    server_name www.your-domain.com your-domain.com;

    root /srv/osaware-frontend;
    index index.html;

    client_max_body_size 15M;

    location = /api/health {
        proxy_pass http://127.0.0.1:3000;
        access_log off;
    }

    location /api/ {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_buffering off;
        proxy_read_timeout 60s;
    }

    location / {
        try_files $uri $uri/ =404;

        location ~* \.(js|css|png|jpg|jpeg|gif|svg|woff2?|ttf|otf|ico)$ {
            add_header Cache-Control "public, immutable, max-age=31536000";
        }
        location ~* \.html?$ {
            add_header Cache-Control "no-cache, no-store, must-revalidate";
        }
    }

    location ~ /\. {
        deny all;
    }
}
EOF

sudo ln -sf /etc/nginx/sites-available/osaware /etc/nginx/sites-enabled/osaware
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl reload nginx
```

**Important:** the nginx `expires` directive and `add_header Cache-Control` are mutually exclusive — using both emits duplicate `Cache-Control` headers. The runbook uses only `add_header` for clean output.

### Phase 10 — firewalls (UFW + Lightsail web console)

```bash
sudo ufw allow OpenSSH
sudo ufw allow 'Nginx Full'     # covers 80 and 443
sudo ufw --force enable
sudo ufw status
```

**Then open port 443 in the Lightsail web console firewall as well.** Lightsail has its own firewall layer on top of UFW — UFW allowing traffic doesn't matter if the Lightsail firewall blocks it. Go to your instance in the Lightsail web UI → Networking tab → IPv4 Firewall → Add rule: HTTPS (port 443). Port 80 is usually already open from instance creation; confirm it.

### Phase 11 — HTTPS via Let's Encrypt

Prerequisite: DNS A record pointing `www.your-domain.com` and `your-domain.com` at the Lightsail static IP. Verify with `dig +short www.your-domain.com` before running certbot — if it returns the wrong IP (or nothing), fix DNS first and wait for propagation, or Let's Encrypt will burn a rate-limit attempt.

```bash
sudo apt install -y certbot python3-certbot-nginx
sudo certbot --nginx -d www.your-domain.com -d your-domain.com
```

Answer prompts:
- Email: your real email (Let's Encrypt uses it for expiry warnings)
- Terms of service: agree
- Share email with EFF: your call
- **Redirect HTTP to HTTPS: YES** (option 2)

Certbot rewrites the nginx config in place to add a port 443 server block with the cert paths, and sets up an auto-renewal systemd timer. Verify:

```bash
curl -I https://www.your-domain.com/api/health
sudo systemctl status certbot.timer
sudo certbot renew --dry-run
```

### Phase 12 — verify with the integration test

```bash
sudo -u osaware OSAWARE_BASE=https://www.your-domain.com node /srv/osaware/test_api.js
```

Expected: **=== 63 passed, 0 failed ===** (or similar). This proves the backend is fully functional in production.

### Phase 13 — nightly backup

```bash
sudo tee /etc/cron.daily/osaware-backup > /dev/null <<'EOF'
#!/bin/bash
set -e

DATE=$(date +%Y%m%d)
BACKUP_DIR=/srv/backups
SOURCE_DB=/srv/osaware-data/osaware.db
SOURCE_USERS=/srv/osaware-data/users

mkdir -p "$BACKUP_DIR"

# SQLite online backup — safe even if the server is running
sqlite3 "$SOURCE_DB" ".backup '$BACKUP_DIR/osaware-$DATE.db'"

# Binary assets
rsync -a --delete "$SOURCE_USERS/" "$BACKUP_DIR/users-$DATE/"

# Retain 14 days
find "$BACKUP_DIR" -maxdepth 1 -name 'osaware-*.db' -mtime +14 -delete
find "$BACKUP_DIR" -maxdepth 1 -name 'users-*' -type d -mtime +14 -exec rm -rf {} +
EOF

sudo chmod +x /etc/cron.daily/osaware-backup

# Test-run it to make sure it works
sudo /etc/cron.daily/osaware-backup
ls -la /srv/backups/
```

### Day-to-day operations

```bash
# Status
sudo systemctl status osaware

# Live logs
sudo journalctl -u osaware -f
sudo tail -f /var/log/osaware/server.log

# Restart after a backend code update
sudo systemctl restart osaware

# Deploy a new frontend build
# (assumes you've saved a deploy-frontend.sh helper — see below)
~/deploy-frontend.sh /tmp/ngbasic-Alpha-V7B21.zip

# Inspect the database
sudo -u osaware sqlite3 -readonly /srv/osaware-data/osaware.db
> SELECT id, username, created_at FROM users;
> .quit

# Pull a backup to your laptop
scp -i lightsail-key.pem ubuntu@LIGHTSAIL_IP:/srv/backups/osaware-$(date +%Y%m%d).db .
```

Helper script for future frontend deploys — save on the Lightsail box as `~/deploy-frontend.sh`:

```bash
#!/bin/bash
set -e
ZIP="${1:?Usage: deploy-frontend.sh /path/to/ngbasic-Alpha-VXX.zip}"
EXTRACT=/tmp/osaware-extract-$$
mkdir -p "$EXTRACT"
unzip -oq "$ZIP" -d "$EXTRACT"
sudo rsync -a --delete "$EXTRACT/" /srv/osaware-frontend/
sudo chown -R ubuntu:www-data /srv/osaware-frontend/
sudo chmod -R a+rX /srv/osaware-frontend/
rm -rf "$EXTRACT"
echo "Deployed $ZIP"
```

Make it executable with `chmod +x ~/deploy-frontend.sh`. Future frontend deploys are one command.

## Known limitations (deliberate, v1)

- No email verification. Register creates an active account immediately.
- No password reset. Forgotten passwords require manual DB intervention.
- No rate limiting beyond what the hosting platform provides.
- No data export API (GDPR). Manual DB dump only.
- No account deletion API. Manual DB intervention only.
- No sharing between users. Users are fully isolated.
- No quotas. Unlimited storage per user.
- No 2FA.
- No OAuth / third-party login.

All of these are deliberate scope limits for v1 and can be added later as additive features. See the handoff doc's "out of scope" section.

## Troubleshooting

**`npm install` fails building `better-sqlite3` or `bcrypt`**: these modules have native code. You need `build-essential` and `python3` on Linux. On macOS, Xcode command-line tools. On Windows, either use WSL or install the Visual Studio build tools via `npm install --global windows-build-tools` (deprecated but sometimes still works).

**Server won't start with "EADDRINUSE"**: port 3000 is already in use. Set `OSAWARE_PORT` to a different port or kill whatever's using 3000.

**Test suite hangs waiting for a response**: the server isn't running, or `OSAWARE_BASE` is pointing at the wrong URL. Default is `http://localhost:3000`.

**CORS errors in the browser**: set `OSAWARE_CORS_ORIGIN=http://localhost:xxxx` where xxxx is whatever port your frontend is on. Restart the server for it to take effect.

**Session cookie doesn't persist**: check browser devtools → Application → Cookies. If the cookie isn't there at all, CORS config is wrong. If it's there but not being sent, the frontend isn't using `credentials: 'include'` on its fetch calls.

## Contributing / modifying

Before changing anything in `auth.js`, especially `sanitiseAssetPath`, run `node test_unit.js` and verify all 77 tests still pass. Any security regression in path sanitisation is a serious bug.

Before shipping changes, run `node test_api.js` against a local server and verify all 50+ integration tests pass.
