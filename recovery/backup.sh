#!/usr/bin/env bash
# Creates a compressed PostgreSQL custom-format backup (-Fc) of bloodbank_db,
# verifies the archive table of contents, and stores a SHA-256 checksum.
#
# Usage:
#   ./recovery/backup.sh
#   PGDATABASE=bloodbank_db PGUSER=postgres ./recovery/backup.sh
#
# Authentication uses PGPASSWORD, ~/.pgpass, or an interactive password prompt.
# No passwords are stored in this script.

set -euo pipefail

PGHOST="${PGHOST:-localhost}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-postgres}"
PGDATABASE="${PGDATABASE:-bloodbank_db}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${BACKUP_DIR:-$SCRIPT_DIR/backups}"

find_pg_tool() {
    local tool="$1"
    if command -v "$tool" >/dev/null 2>&1; then
        command -v "$tool"
        return 0
    fi
    for ver in 18 17 16; do
        local candidate="/c/Program Files/PostgreSQL/${ver}/bin/${tool}.exe"
        if [[ -x "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    echo "Error: $tool not found in PATH or standard Windows PostgreSQL directories." >&2
    exit 1
}

PG_DUMP="$(find_pg_tool pg_dump)"
PG_RESTORE="$(find_pg_tool pg_restore)"

mkdir -p "$BACKUP_DIR"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
DUMP_FILE="${BACKUP_DIR}/${PGDATABASE}_${TIMESTAMP}.dump"
CHECKSUM_FILE="${DUMP_FILE}.sha256"

echo "Starting backup of '${PGDATABASE}' on ${PGHOST}:${PGPORT} as '${PGUSER}'..."
"$PG_DUMP" \
    --host="$PGHOST" \
    --port="$PGPORT" \
    --username="$PGUSER" \
    --format=custom \
    --compress=6 \
    --blobs \
    --file="$DUMP_FILE" \
    "$PGDATABASE"

echo "Checking archive contents with pg_restore --list..."
ENTRY_COUNT="$("$PG_RESTORE" --list "$DUMP_FILE" | grep -cv '^[[:space:]]*;')"

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$BACKUP_DIR" && sha256sum "$(basename "$DUMP_FILE")" > "$(basename "$CHECKSUM_FILE")")
elif command -v shasum >/dev/null 2>&1; then
    (cd "$BACKUP_DIR" && shasum -a 256 "$(basename "$DUMP_FILE")" > "$(basename "$CHECKSUM_FILE")")
else
    echo "Warning: sha256sum/shasum not found; skipping checksum file." >&2
fi

FILE_SIZE="$(du -h "$DUMP_FILE" | awk '{print $1}')"

echo "Backup finished successfully."
echo "  File:     $DUMP_FILE"
echo "  Size:     $FILE_SIZE"
echo "  Entries:  $ENTRY_COUNT"
if [[ -f "$CHECKSUM_FILE" ]]; then
    echo "  Checksum: $CHECKSUM_FILE"
fi
echo "Note: pg_dump backs up a single database. For a brand-new server, also export"
echo "cluster roles with: pg_dumpall --roles-only -f recovery/backups/roles.sql"
echo "or run sql/00_roles_schema.sql before restoring."
