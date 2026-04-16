#!/bin/bash
# deploy-backend.sh — deploy a new OSAWARE backend zip to /srv/osaware
#
# Usage: ./deploy-backend.sh /path/to/osaware-backend-vX.Y.Z.zip
#
# What it does:
#   1. Verifies the zip exists and contains a usable backend
#   2. Backs up the current /srv/osaware to /srv/backups/osaware-prev/
#   3. Stops the systemd service
#   4. Extracts the new zip and rsyncs it into /srv/osaware
#   5. Runs npm install --omit=dev (no-op if package.json unchanged)
#   6. Starts the service and waits for /api/health to respond
#   7. If health check fails, automatically rolls back to the previous version
#      and restarts. Production stays up.
#
# Rollback is the safety net — if the new build has a bug that prevents
# startup, you don't end up with a crash-looped service. You get the
# previous working version back automatically and a non-zero exit code.
#
# Requires: sudo (for systemctl, rsync into /srv, npm install as osaware)

set -e

# ─── Args ──────────────────────────────────────────────────────────────────
ZIP="${1:?Usage: $0 /path/to/osaware-backend-vX.Y.Z.zip}"

if [ ! -f "$ZIP" ]; then
    echo "ERROR: zip not found: $ZIP" >&2
    exit 1
fi

# ─── Paths ────────────────────────────────────────────────────────────────
BACKEND_DIR=/srv/osaware
BACKUP_DIR=/srv/backups/osaware-prev
EXTRACT_DIR=/tmp/osaware-backend-deploy-$$
HEALTH_URL=http://localhost:3000/api/health
HEALTH_TIMEOUT=15   # seconds to wait for the service to come up

# Cleanup hook — runs even if the script fails partway
cleanup() {
    if [ -d "$EXTRACT_DIR" ]; then
        rm -rf "$EXTRACT_DIR"
    fi
}
trap cleanup EXIT

echo "═══════════════════════════════════════════════════════════"
echo "  OSAWARE backend deploy"
echo "  Source: $ZIP"
echo "  Target: $BACKEND_DIR"
echo "═══════════════════════════════════════════════════════════"
echo

# ─── Step 1: Verify the zip ───────────────────────────────────────────────
echo "[1/7] Verifying zip contents..."
mkdir -p "$EXTRACT_DIR"
unzip -oq "$ZIP" -d "$EXTRACT_DIR"

# Sanity check — the zip should contain a top-level osaware-backend/ folder
# with at least server.js, package.json, and schema.sql
SOURCE="$EXTRACT_DIR/osaware-backend"
if [ ! -f "$SOURCE/server.js" ] || [ ! -f "$SOURCE/package.json" ] || [ ! -f "$SOURCE/schema.sql" ]; then
    echo "ERROR: zip does not contain a valid backend (missing server.js, package.json, or schema.sql)" >&2
    echo "Contents of $EXTRACT_DIR:" >&2
    ls -la "$EXTRACT_DIR" >&2
    exit 1
fi

# Optional: parse-check the new server.js. If this fails, the new build
# has a syntax error and we shouldn't even try to deploy it.
if ! node --check "$SOURCE/server.js" 2>/dev/null; then
    echo "ERROR: server.js in the new build has a syntax error" >&2
    node --check "$SOURCE/server.js" >&2
    exit 1
fi

echo "      ✓ zip contains a valid backend"

# ─── Step 2: Backup the current backend ───────────────────────────────────
echo "[2/7] Backing up current backend..."
sudo mkdir -p /srv/backups
sudo rm -rf "$BACKUP_DIR"
sudo cp -a "$BACKEND_DIR" "$BACKUP_DIR"
echo "      ✓ backed up to $BACKUP_DIR"

# ─── Step 3: Stop the service ─────────────────────────────────────────────
echo "[3/7] Stopping service..."
sudo systemctl stop osaware
echo "      ✓ stopped"

# ─── Step 4: Deploy new files ─────────────────────────────────────────────
echo "[4/7] Deploying new files..."
# rsync without --delete so node_modules stays in place. npm install in
# step 5 will reconcile any dependency changes.
sudo rsync -a "$SOURCE/" "$BACKEND_DIR/"
sudo chown -R osaware:osaware "$BACKEND_DIR"
echo "      ✓ files deployed"

# ─── Step 5: npm install (no-op if package.json unchanged) ────────────────
echo "[5/7] Running npm install --omit=dev..."
cd "$BACKEND_DIR"
sudo -u osaware npm install --omit=dev 2>&1 | tail -5
echo "      ✓ dependencies up to date"

# ─── Step 6: Start the service ────────────────────────────────────────────
echo "[6/7] Starting service..."
sudo systemctl start osaware

# ─── Step 7: Health check with auto-rollback ──────────────────────────────
echo "[7/7] Waiting for health check..."

# Poll /api/health for up to HEALTH_TIMEOUT seconds. As soon as it responds
# with HTTP 200 we declare success. If it never responds, roll back.
WAITED=0
HEALTHY=0
while [ "$WAITED" -lt "$HEALTH_TIMEOUT" ]; do
    sleep 1
    WAITED=$((WAITED + 1))
    if curl -fsS -o /dev/null -m 2 "$HEALTH_URL" 2>/dev/null; then
        HEALTHY=1
        break
    fi
done

if [ "$HEALTHY" -eq 1 ]; then
    echo "      ✓ healthy after ${WAITED}s"
    echo
    echo "═══════════════════════════════════════════════════════════"
    echo "  Deploy successful: $(basename "$ZIP")"
    echo "  Previous version backed up at: $BACKUP_DIR"
    echo "═══════════════════════════════════════════════════════════"
    exit 0
fi

# ─── Failure path: roll back ──────────────────────────────────────────────
echo "      ✗ service did not respond on $HEALTH_URL within ${HEALTH_TIMEOUT}s"
echo
echo "═══════════════════════════════════════════════════════════"
echo "  ROLLBACK: deploy failed, reverting to previous version"
echo "═══════════════════════════════════════════════════════════"

sudo systemctl stop osaware || true
sudo rsync -a --delete "$BACKUP_DIR/" "$BACKEND_DIR/"
sudo chown -R osaware:osaware "$BACKEND_DIR"
sudo systemctl start osaware

# Verify the rollback actually worked
WAITED=0
HEALTHY=0
while [ "$WAITED" -lt "$HEALTH_TIMEOUT" ]; do
    sleep 1
    WAITED=$((WAITED + 1))
    if curl -fsS -o /dev/null -m 2 "$HEALTH_URL" 2>/dev/null; then
        HEALTHY=1
        break
    fi
done

if [ "$HEALTHY" -eq 1 ]; then
    echo
    echo "═══════════════════════════════════════════════════════════"
    echo "  Rollback successful — previous version is running again"
    echo "  The failed build was: $(basename "$ZIP")"
    echo "  Check service logs:   sudo journalctl -u osaware -n 50"
    echo "═══════════════════════════════════════════════════════════"
    exit 1
fi

# Worst case — both the new build AND the rollback failed. Service is down.
echo
echo "═══════════════════════════════════════════════════════════"
echo "  CRITICAL: rollback also failed — service is DOWN"
echo "  Manual recovery required:"
echo "    sudo journalctl -u osaware -n 100"
echo "    sudo systemctl status osaware"
echo "    Backup of previous version: $BACKUP_DIR"
echo "═══════════════════════════════════════════════════════════"
exit 2
