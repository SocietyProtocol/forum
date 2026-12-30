#!/bin/bash
# Runs once, on an empty disk. Afterwards the superuser has no password, so nobody can sign in with it over the
# network: only from inside this container.
set -euo pipefail
psql --set ON_ERROR_STOP=1 --set password="$POSTGRES_PASSWORD" <<'SQL'
create role discourse login password :'password';
alter role postgres password null;
SQL
new-database discourse
