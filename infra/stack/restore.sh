#!/bin/bash
# Puts forum.dump and, if it is there, uploads.tar from the folder $1 into the forum. The dump may come from an older
# version of Discourse or PostgreSQL. It is loaded, compared and migrated beside the present database, and takes its
# place only at the end. The present one is kept as "discourse_before_<time>" until somebody deletes it.
# With KEEP_STOPPED=1 the forum stays off afterwards, to look at the data first.
set -euo pipefail
folder=$(readlink -f "${1:?}")
cd "$(dirname "$(readlink -f "$0")")"
[[ -s $folder/forum.dump ]] || { echo "There is no forum.dump in $folder" >&2; exit 1; }
db() { docker compose exec -T postgres "$@"; }
once() { docker compose run --rm -T --no-deps forum "$@"; }

state='The database was not changed. The forum is off. To start it as it was: docker compose up --detach'
trap '[[ $? == 0 ]] || echo "The restore FAILED. $state" >&2' EXIT

docker compose stop cloudflared forum
docker compose up --detach --wait --wait-timeout 300 postgres redis
db dropdb --if-exists discourse_restore # what a failed attempt left
db new-database discourse_restore
# As the forum's own role: a dump can hold any command, and this role can't do harm outside its database.
db sh -c 'PGPASSWORD=$POSTGRES_PASSWORD exec pg_restore --host=127.0.0.1 --username=discourse --dbname=discourse_restore \
  --no-owner --no-privileges --no-comments --exit-on-error --single-transaction' < "$folder/forum.dump"

rows=$(db pg_restore --data-only --file=- < "$folder/forum.dump" |
  awk '/^COPY / { table = $2; rows = 0; next } table && /^\\\.$/ { print table, rows; table = ""; next } table { rows++ }' | sort)
restored=$(while read -r table _; do echo "select '$table', count(*) from $table;"; done <<< "$rows" |
  db psql -qXAt -F ' ' -v ON_ERROR_STOP=1 discourse_restore)
diff <(echo "$rows") <(echo "$restored") || { echo 'The database has other row counts than the dump' >&2; exit 1; }
echo "$(wc -l <<< "$rows") tables, $(awk '{ n += $2 } END { print n }' <<< "$rows") rows, all as in the dump"

# An older version can't undo the changes of a newer one
newest=$(db psql -qXAt discourse_restore <<< 'select max(version) from schema_migrations')
known=$(once bash -c "find db plugins -path '*migrate/*' -name '[0-9]*_*.rb' -printf '%f\n' | cut -d_ -f1 | sort | tail -1")
[[ ! $newest > $known ]] || { echo "This copy comes from a newer version of the forum ($newest) than this release ($known)" >&2; exit 1; }

if [[ -f $folder/uploads.tar ]]; then
  # Without links: nginx would follow one out of this folder
  once bash -c 'mkdir -p /shared/uploads && tar --extract --directory /shared && find /shared/uploads -type l -print -delete' < "$folder/uploads.tar"
fi
# Waiting jobs, counters and caches belong to the old data. Before the migration, because that adds new jobs.
docker compose exec -T redis redis-cli flushall > /dev/null
docker compose run --rm -T --no-deps --env DISCOURSE_DB_NAME=discourse_restore forum start-forum migrate > /dev/null

before=discourse_before_$(date -u +%Y%m%d_%H%M%S)
db psql -qX -v ON_ERROR_STOP=1 postgres <<< "begin; alter database discourse rename to $before; alter database discourse_restore rename to discourse; commit;"
state="The copy is in place, but the forum is off. The database from before is $before."
echo "The database from before is kept as $before. To delete it: docker compose exec postgres dropdb $before"

if [[ -n ${KEEP_STOPPED:-} ]]; then
  echo 'Restored. The forum is off.'
else
  docker compose up --detach --wait --wait-timeout 900 forum
  docker compose up --detach cloudflared
  echo 'Restored. Pages are rebuilt in the background.'
fi
