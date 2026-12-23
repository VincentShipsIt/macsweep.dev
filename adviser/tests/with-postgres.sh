#!/usr/bin/env bash
# Runs a command against a throwaway Postgres that listens only on a local socket.
set -euo pipefail
unset DATABASE_URL_UNPOOLED
export LC_ALL=C
DIR="$(mktemp -d /tmp/adviser-pg.XXXXXX)"
trap 'pg_ctl -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT
initdb -D "$DIR/data" -U adviser --auth=trust --locale=C --encoding=UTF8 >/dev/null
pg_ctl -D "$DIR/data" -o "-k $DIR -c listen_addresses=''" -l "$DIR/log" -w start >/dev/null || { cat "$DIR/log" >&2; exit 1; }
export DATABASE_URL="postgresql://adviser@localhost/postgres?host=$DIR"
"$@"
