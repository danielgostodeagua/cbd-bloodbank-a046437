#!/usr/bin/env bash
# Restores a custom-format backup into a NEW database and verifies that row
# counts for every table in schema 'bloodbank' match the source database.
#
# Usage:
#   ./recovery/restore.sh [dump_file] [target_db] [source_db]
#
# Defaults:
#   dump_file  = newest *.dump file in recovery/backups/
#   target_db  = bloodbank_db_restore_test
#   source_db  = bloodbank_db
#
# If restoring onto a completely empty PostgreSQL server (where roles
# bloodbank_app and bloodbank_analyst do not exist yet), run
# sql/00_roles_schema.sql or restore roles.sql first.

set -euo pipefail

PGHOST="${PGHOST:-localhost}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-postgres}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${BACKUP_DIR:-$SCRIPT_DIR/backups}"

DUMP_FILE="${1:-}"
TARGET_DB="${2:-bloodbank_db_restore_test}"
SOURCE_DB="${3:-bloodbank_db}"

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

PSQL="$(find_pg_tool psql)"
PG_RESTORE="$(find_pg_tool pg_restore)"

if [[ -z "$DUMP_FILE" ]]; then
    DUMP_FILE="$(ls -1t "${BACKUP_DIR}"/*.dump 2>/dev/null | head -n 1 || true)"
fi

if [[ -z "$DUMP_FILE" || ! -f "$DUMP_FILE" ]]; then
    echo "Error: backup file not found. Run ./recovery/backup.sh first or pass a dump path." >&2
    exit 1
fi

if [[ "$TARGET_DB" == "$SOURCE_DB" ]]; then
    echo "Error: target_db ('$TARGET_DB') must be different from source_db ('$SOURCE_DB')." >&2
    exit 1
fi

CHECKSUM_FILE="${DUMP_FILE}.sha256"
if [[ -f "$CHECKSUM_FILE" ]]; then
    echo "Verifying SHA-256 checksum..."
    DUMP_DIR="$(dirname "$DUMP_FILE")"
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$DUMP_DIR" && sha256sum -c "$(basename "$CHECKSUM_FILE")")
    elif command -v shasum >/dev/null 2>&1; then
        (cd "$DUMP_DIR" && shasum -a 256 -c "$(basename "$CHECKSUM_FILE")")
    fi
fi

echo "Recreating target database '${TARGET_DB}'..."
"$PSQL" --host="$PGHOST" --port="$PGPORT" --username="$PGUSER" --dbname=postgres \
    -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS \"${TARGET_DB}\";" \
    -c "CREATE DATABASE \"${TARGET_DB}\";"

echo "Restoring '${DUMP_FILE}' into '${TARGET_DB}'..."
"$PG_RESTORE" \
    --host="$PGHOST" \
    --port="$PGPORT" \
    --username="$PGUSER" \
    --dbname="$TARGET_DB" \
    --exit-on-error \
    "$DUMP_FILE"

COUNT_SQL="
SELECT 'audit_log|'           || COUNT(*) FROM bloodbank.audit_log
UNION ALL SELECT 'blood_compatibility|' || COUNT(*) FROM bloodbank.blood_compatibility
UNION ALL SELECT 'blood_groups|'        || COUNT(*) FROM bloodbank.blood_groups
UNION ALL SELECT 'blood_requests|'      || COUNT(*) FROM bloodbank.blood_requests
UNION ALL SELECT 'blood_units|'         || COUNT(*) FROM bloodbank.blood_units
UNION ALL SELECT 'collection_centers|'  || COUNT(*) FROM bloodbank.collection_centers
UNION ALL SELECT 'donations|'           || COUNT(*) FROM bloodbank.donations
UNION ALL SELECT 'donors|'              || COUNT(*) FROM bloodbank.donors
UNION ALL SELECT 'hospitals|'           || COUNT(*) FROM bloodbank.hospitals
UNION ALL SELECT 'request_allocations|' || COUNT(*) FROM bloodbank.request_allocations
UNION ALL SELECT 'storage_units|'       || COUNT(*) FROM bloodbank.storage_units
ORDER BY 1;
"

SRC_COUNTS="$("$PSQL" --host="$PGHOST" --port="$PGPORT" --username="$PGUSER" --dbname="$SOURCE_DB" -At -v ON_ERROR_STOP=1 -c "$COUNT_SQL" | tr -d '\r')"
DST_COUNTS="$("$PSQL" --host="$PGHOST" --port="$PGPORT" --username="$PGUSER" --dbname="$TARGET_DB" -At -v ON_ERROR_STOP=1 -c "$COUNT_SQL" | tr -d '\r')"

echo ""
printf "%-22s %12s %12s %s\n" "TABLE" "SOURCE" "RESTORED" "STATUS"
printf "%-22s %12s %12s %s\n" "----------------------" "------------" "------------" "------"

MISMATCH=0
while IFS='|' read -r tbl src_cnt; do
    dst_cnt="$(echo "$DST_COUNTS" | awk -F'|' -v t="$tbl" '$1 == t {print $2}')"
    if [[ "$src_cnt" == "$dst_cnt" ]]; then
        status="MATCH"
    else
        status="MISMATCH"
        MISMATCH=1
    fi
    printf "%-22s %12s %12s %s\n" "$tbl" "$src_cnt" "$dst_cnt" "$status"
done <<< "$SRC_COUNTS"

echo ""
if [[ "$MISMATCH" -ne 0 ]]; then
    echo "Restore verification FAILED: row counts differ." >&2
    exit 1
fi

echo "Restore verification PASSED: all 11 tables match '${SOURCE_DB}'."
