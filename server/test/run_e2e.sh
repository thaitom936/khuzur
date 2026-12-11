#!/bin/sh
# Boots the whole server and plays real games over WebSocket.
# Usage: server/test/run_e2e.sh
# Needs a built skynet, plus Redis and MySQL reachable as set in
# etc/config.test and etc/config.botrooms (local dev defaults; see
# compose.yaml). It WIPES the khuzur test data it uses: Redis db 2 and every
# table of the configured MySQL database. Never point those configs at a
# server that holds real players.
set -e
cd "$(dirname "$0")/.."
: "${MYSQL_ROOT_PASSWORD:?set MYSQL_ROOT_PASSWORD to the local test MySQL root password}"
REDIS_PORT="${REDIS_PORT:-6379}"
MYSQL_PORT="${MYSQL_PORT:-3306}"

reset() {
  redis-cli -h 127.0.0.1 -p "$REDIS_PORT" -n 2 flushdb >/dev/null
  MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql --protocol=TCP -h 127.0.0.1 -P "$MYSQL_PORT" -u root \
    -e "DROP DATABASE IF EXISTS khuzur; CREATE DATABASE khuzur CHARACTER SET utf8mb4;"
}

run() {
  reset
  log=$(mktemp)
  if ! timeout 180 ./skynet/skynet "etc/$1" >"$log" 2>&1; then
    cat "$log"
    echo "E2E FAIL: $1"
    exit 1
  fi
  # Without MySQL the server silently runs from memory and skips the
  # database paths these tests are here to cover.
  if ! grep -q "MySQL connected" "$log"; then
    cat "$log"
    echo "E2E FAIL: $1 ran without MySQL"
    exit 1
  fi
  grep -E "E2E .* OK|PASS" "$log" || true
  rm -f "$log"
}

run config.test
run config.botrooms
echo "E2E PASS"
