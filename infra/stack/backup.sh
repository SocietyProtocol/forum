#!/bin/bash
# Writes a copy of the database into the folder $1, once a day also the uploads. The server's backup script runs it
# every hour and stores the files elsewhere. Left out: who is signed in, so after a restore everyone signs in again.
set -euo pipefail
folder=${1:?}
cd "$(dirname "$(readlink -f "$0")")"
docker compose exec -T postgres pg_dump --format=custom --exclude-table-data=user_auth_tokens discourse > "$folder/forum.dump"
[[ ${BACKUP_KIND:-daily} == daily ]] || exit 0
# 1 means that somebody uploaded something at the same moment
docker compose exec -T forum tar --create --directory /shared uploads > "$folder/uploads.tar" || [[ $? == 1 ]]
