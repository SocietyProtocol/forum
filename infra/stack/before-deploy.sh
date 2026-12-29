#!/bin/bash
# Runs on the server in the folder of the new release, before its services start.
set -euo pipefail
cd "$(dirname "$0")"
# At the first deploy there is no database yet
[[ -n $(docker compose ps --quiet --status running postgres) ]] || exit 0
db() { docker compose exec -T postgres "$@"; }

# The database learns its password only at its first start. This is for a new password in the settings.
password=$(sed -n 's/^POSTGRES_PASSWORD=//p' env/postgres.env)
db psql --quiet --set ON_ERROR_STOP=1 <<< "alter role discourse password '${password//\'/}'"

# The way back if the new version changes the database so that the old one can't read it: docs/UPGRADE.md, section 14.
# The name says when, which release was live, and the state of the database: its newest migration and their number.
[[ -z ${GOING_BACK:-} ]] || exit 0
umask 077
copies=${STACK_ROOT:?}/before-deploy
live=$(cut -c 8-19 "$STACK_ROOT/current/digest" 2> /dev/null) || live=none
state=$(db psql -qXAt discourse <<< "select max(version) || '-' || count(*) from schema_migrations" 2> /dev/null) || state=empty
copy=$copies/$(date -u +%Y%m%dT%H%M%SZ)_release-${live}_database-$state
mkdir -p "$copies"
rm -rf "$copies"/*.tmp
mkdir "$copy.tmp"
db pg_dump --format=custom discourse > "$copy.tmp/forum.dump"
mv "$copy.tmp" "$copy"

# Keeps the newest copy of each of the last five states. So a second try, after the first one has changed the
# database, leaves the copy from before the change alone.
cd "$copies"
printf '%s\n' * | sort -r | awk -F _database- 'seen[$2]++ || ++states > 5' | xargs --no-run-if-empty rm -rf
