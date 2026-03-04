#!/usr/bin/env bash
set -euo pipefail

# Rebind a portal row to an existing Matrix room ID.
# This is a workaround for duplicate rooms after DB/sync state drift.
#
# Usage:
#   scripts/rebind-portal-room.sh <portal_id> <target_room_id> [receiver]
#
# Env overrides:
#   BRIDGE_ID=<optional, auto-detected if unset>
#   DB_PATH=/var/lib/imessage/data/mautrix-imessage.db
#   COMPOSE_SERVICE=imessage

if [ "${1:-}" = "" ] || [ "${2:-}" = "" ]; then
  echo "Usage: $0 <portal_id> <target_room_id> [receiver]" >&2
  exit 1
fi

PORTAL_ID="$1"
TARGET_ROOM="$2"
RECEIVER="${3:-}"
BRIDGE_ID="${BRIDGE_ID:-}"
DB_PATH="${DB_PATH:-/var/lib/imessage/data/mautrix-imessage.db}"
COMPOSE_SERVICE="${COMPOSE_SERVICE:-imessage}"

run_sql() {
  local sql="$1"
  if [ -f "$DB_PATH" ]; then
    sqlite3 "$DB_PATH" "$sql"
  else
    docker compose exec -T "$COMPOSE_SERVICE" sh -lc "sqlite3 '$DB_PATH' \"$sql\""
  fi
}

if [ -z "$RECEIVER" ]; then
  MAP_ROW="$(run_sql "SELECT bridge_id||'|'||receiver FROM portal WHERE id='$PORTAL_ID' LIMIT 1;")"
else
  MAP_ROW="$(run_sql "SELECT bridge_id||'|'||receiver FROM portal WHERE id='$PORTAL_ID' AND receiver='$RECEIVER' LIMIT 1;")"
fi

if [ -z "$MAP_ROW" ]; then
  echo "No portal row found for id=$PORTAL_ID receiver=${RECEIVER:-<auto>}" >&2
  exit 1
fi

FOUND_BRIDGE_ID="${MAP_ROW%%|*}"
FOUND_RECEIVER="${MAP_ROW##*|}"

if [ -z "$BRIDGE_ID" ]; then
  BRIDGE_ID="$FOUND_BRIDGE_ID"
fi
if [ -z "$RECEIVER" ]; then
  RECEIVER="$FOUND_RECEIVER"
fi

echo "Current mapping:"
run_sql "SELECT bridge_id,id,receiver,mxid,name FROM portal WHERE bridge_id='$BRIDGE_ID' AND id='$PORTAL_ID' AND receiver='$RECEIVER';"

EXISTING_BIND="$(run_sql "SELECT id||'|'||receiver FROM portal WHERE bridge_id='$BRIDGE_ID' AND mxid='$TARGET_ROOM' LIMIT 1;")"
if [ -n "$EXISTING_BIND" ]; then
  EXISTING_ID="${EXISTING_BIND%%|*}"
  EXISTING_RECEIVER="${EXISTING_BIND##*|}"
  if [ "$EXISTING_ID" != "$PORTAL_ID" ] || [ "$EXISTING_RECEIVER" != "$RECEIVER" ]; then
    echo "Target room is already bound to another portal: $EXISTING_BIND" >&2
    exit 1
  fi
fi

run_sql "UPDATE portal SET mxid='$TARGET_ROOM' WHERE bridge_id='$BRIDGE_ID' AND id='$PORTAL_ID' AND receiver='$RECEIVER';"

echo "Updated mapping:"
run_sql "SELECT bridge_id,id,receiver,mxid,name FROM portal WHERE bridge_id='$BRIDGE_ID' AND id='$PORTAL_ID' AND receiver='$RECEIVER';"
