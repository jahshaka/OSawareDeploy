#!/bin/bash
# deploy-admin.sh — deploy a new OSAWARE admin panel zip to /srv/osaware-admin
#
# Usage: ./deploy-admin.sh /path/to/osaware-admin-vX.Y.zip
#
# What it does:
#   1. Verifies the zip exists and contains a usable admin panel
#   2. Extracts to a temp directory
#   3. rsyncs the new files into /srv/osaware-admin (with --delete so
#      removed files in the new build go away)
#   4. Fixes ownership and permissions
#   5. Cleans up
#
# No service restart needed — admin panel is static HTML served by nginx,
# and nginx reads files fresh on every request. Hard-refresh the browser
# after deploy to bypass any local cache.
#
# Requires: sudo (for rsync into /srv)

set -e

# ─── Args ──────────────────────────────────────────────────────────────────
ZIP="${1:?Usage: $0 /path/to/osaware-admin-vX.Y.zip}"

if [ ! -f "$ZIP" ]; then
    echo "ERROR: zip not found: $ZIP" >&2
    exit 1
fi

# ─── Paths ────────────────────────────────────────────────────────────────
ADMIN_DIR=/srv/osaware-admin
EXTRACT_DIR=/tmp/osaware-admin-deploy-$$

# Cleanup hook
cleanup() {
    if [ -d "$EXTRACT_DIR" ]; then
        rm -rf "$EXTRACT_DIR"
    fi
}
trap cleanup EXIT

echo "═══════════════════════════════════════════════════════════"
echo "  OSAWARE admin panel deploy"
echo "  Source: $ZIP"
echo "  Target: $ADMIN_DIR"
echo "═══════════════════════════════════════════════════════════"
echo

# ─── Step 1: Verify the zip ───────────────────────────────────────────────
echo "[1/3] Verifying zip contents..."
mkdir -p "$EXTRACT_DIR"
unzip -oq "$ZIP" -d "$EXTRACT_DIR"

# Sanity check — the zip should contain a top-level osaware-admin/ folder
# with at least index.html
SOURCE="$EXTRACT_DIR/osaware-admin"
if [ ! -f "$SOURCE/index.html" ]; then
    echo "ERROR: zip does not contain osaware-admin/index.html" >&2
    echo "Contents of $EXTRACT_DIR:" >&2
    ls -la "$EXTRACT_DIR" >&2
    exit 1
fi

# Quick sanity check on the HTML — must contain the OSAWARE Admin title
if ! grep -q "OSAWARE Admin" "$SOURCE/index.html"; then
    echo "ERROR: index.html does not look like the OSAWARE admin panel" >&2
    exit 1
fi

echo "      ✓ zip contains a valid admin panel"

# ─── Step 2: Deploy ───────────────────────────────────────────────────────
echo "[2/3] Deploying files..."
sudo mkdir -p "$ADMIN_DIR"
sudo rsync -a --delete "$SOURCE/" "$ADMIN_DIR/"
echo "      ✓ files deployed"

# ─── Step 3: Ownership and permissions ────────────────────────────────────
echo "[3/3] Fixing ownership and permissions..."
sudo chown -R ubuntu:www-data "$ADMIN_DIR"
sudo chmod -R a+rX "$ADMIN_DIR"
echo "      ✓ ownership fixed"

echo
echo "═══════════════════════════════════════════════════════════"
echo "  Deploy successful: $(basename "$ZIP")"
echo "  Hard-refresh https://admin.osaware.com/ to see changes"
echo "  (Cmd+Shift+R on Mac, Ctrl+Shift+R elsewhere)"
echo "═══════════════════════════════════════════════════════════"
