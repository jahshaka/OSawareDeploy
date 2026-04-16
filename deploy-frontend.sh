#!/bin/bash
#
# deploy-frontend.sh — OSAWARE frontend deploy with backup + rollback
#
# Usage:
#   deploy-frontend.sh /path/to/ngbasic-Alpha-VXX.zip   # deploy a new build
#   deploy-frontend.sh -rollback                        # restore the previous build
#   deploy-frontend.sh -list                            # show backups available
#
# Behaviour:
#   On deploy, the current /srv/osaware-frontend is copied to a timestamped
#   backup under /srv/osaware-frontend-backups/ before the new files are
#   rsync'd in. The most recent 5 backups are kept; older ones are pruned.
#
#   On -rollback, the most recent backup is restored over the live tree.
#   The current (broken) live tree is moved aside as .rollback-discarded-<ts>
#   in case you need to inspect it. It is NOT deleted automatically.
#

set -e

LIVE=/srv/osaware-frontend
BACKUP_DIR=/srv/osaware-frontend-backups
KEEP_BACKUPS=5

# ---------------------------------------------------------------------------
# -list mode
# ---------------------------------------------------------------------------
if [ "$1" = "-list" ]; then
    echo "Backups in $BACKUP_DIR (newest first):"
    if [ ! -d "$BACKUP_DIR" ]; then
        echo "  (no backups yet)"
        exit 0
    fi
    sudo ls -1t "$BACKUP_DIR" 2>/dev/null | sed 's/^/  /'
    exit 0
fi

# ---------------------------------------------------------------------------
# -rollback mode
# ---------------------------------------------------------------------------
if [ "$1" = "-rollback" ]; then
    if [ ! -d "$BACKUP_DIR" ]; then
        echo "ERROR: no backup directory at $BACKUP_DIR — nothing to roll back to."
        exit 1
    fi

    LATEST=$(sudo ls -1t "$BACKUP_DIR" 2>/dev/null | head -1)
    if [ -z "$LATEST" ]; then
        echo "ERROR: backup directory is empty — nothing to roll back to."
        exit 1
    fi

    echo "Rolling back to: $LATEST"
    echo "  (current live tree will be set aside, not deleted)"

    TS=$(date +%Y%m%d-%H%M%S)
    DISCARD="${LIVE}.rollback-discarded-${TS}"

    if [ -d "$LIVE" ]; then
        sudo mv "$LIVE" "$DISCARD"
        echo "  current live tree moved to: $DISCARD"
    fi

    sudo cp -a "$BACKUP_DIR/$LATEST" "$LIVE"
    sudo chown -R ubuntu:www-data "$LIVE"
    sudo chmod -R a+rX "$LIVE"

    echo "Rollback complete. Live tree restored from $LATEST."
    echo "If everything is working, you can clean up the discarded tree with:"
    echo "  sudo rm -rf $DISCARD"
    exit 0
fi

# ---------------------------------------------------------------------------
# Normal deploy mode
# ---------------------------------------------------------------------------
ZIP="${1:?Usage: deploy-frontend.sh /path/to/ngbasic-Alpha-VXX.zip  |  -rollback  |  -list}"

if [ ! -f "$ZIP" ]; then
    echo "ERROR: zip file not found: $ZIP"
    exit 1
fi

EXTRACT=/tmp/osaware-extract-$$
mkdir -p "$EXTRACT"
unzip -oq "$ZIP" -d "$EXTRACT"

# Sanity check: must have an index.html at the root of the extracted tree
if [ ! -f "$EXTRACT/index.html" ]; then
    echo "ERROR: $ZIP does not contain index.html at the root."
    echo "       Aborting deploy. Live tree was NOT touched."
    rm -rf "$EXTRACT"
    exit 1
fi

# Take a backup of the current live tree before touching it
sudo mkdir -p "$BACKUP_DIR"
TS=$(date +%Y%m%d-%H%M%S)
ZIP_BASENAME=$(basename "$ZIP" .zip)
BACKUP_NAME="${TS}_pre_${ZIP_BASENAME}"

if [ -d "$LIVE" ] && [ "$(sudo ls -A "$LIVE" 2>/dev/null)" ]; then
    echo "Backing up current live tree -> $BACKUP_DIR/$BACKUP_NAME"
    sudo cp -a "$LIVE" "$BACKUP_DIR/$BACKUP_NAME"
else
    echo "No existing live tree to back up (first deploy?)"
fi

# Deploy the new build
echo "Deploying $ZIP -> $LIVE"
sudo rsync -a --delete "$EXTRACT/" "$LIVE/"
sudo chown -R ubuntu:www-data "$LIVE"
sudo chmod -R a+rX "$LIVE"
rm -rf "$EXTRACT"

# Prune old backups, keeping the most recent KEEP_BACKUPS
if [ -d "$BACKUP_DIR" ]; then
    OLD_BACKUPS=$(sudo ls -1t "$BACKUP_DIR" 2>/dev/null | tail -n +$((KEEP_BACKUPS + 1)))
    if [ -n "$OLD_BACKUPS" ]; then
        echo "Pruning old backups (keeping most recent $KEEP_BACKUPS):"
        echo "$OLD_BACKUPS" | while read -r old; do
            echo "  removing $old"
            sudo rm -rf "$BACKUP_DIR/$old"
        done
    fi
fi

echo ""
echo "Deployed $ZIP"
echo "If something is broken, run:  deploy-frontend.sh -rollback"
