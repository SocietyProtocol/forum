#!/bin/bash
# Runs the bookmark search tests inside a built forum image, with a throwaway
# PostgreSQL and Redis. Needs Docker and access to rubygems.org.
#   scripts/test_bookmark_search.sh <image>
set -euo pipefail

image=${1:?usage: test_bookmark_search.sh <image>}
name=${NAME_PREFIX:-forum-test}-$$
here=$(cd "$(dirname "$0")" && pwd)

cleanup() { docker rm -fv "$name-app" "$name-redis" "$name-postgres" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# The three containers share one network namespace, so the tests find both on localhost.
docker run -d --name "$name-postgres" -e POSTGRES_USER=discourse -e POSTGRES_HOST_AUTH_METHOD=trust \
  pgvector/pgvector:pg17 >/dev/null
docker run -d --name "$name-redis" --network "container:$name-postgres" redis:7-alpine >/dev/null
docker create -i --name "$name-app" --network "container:$name-postgres" \
  -e RAILS_ENV=test -e LOAD_PLUGINS=1 -e PGHOST=localhost -e PGUSER=discourse \
  -u discourse -w /var/www/discourse --entrypoint bash "$image" -s >/dev/null
docker cp "$here/bookmark_search_spec.rb" "$name-app:/var/www/discourse/spec/requests/forum_bookmark_search_spec.rb"

docker start -ai "$name-app" <<'IN'
set -euo pipefail
export HOME=/home/discourse
until pg_isready -q; do sleep 1; done
# The image leaves out the test gems.
bundle config set --local without development
bundle install --quiet
bundle exec rake db:create db:migrate >/tmp/migrate.log 2>&1 || { tail -50 /tmp/migrate.log; exit 1; }
# Three runs: Discourse's own specs clear the list of bookmark types that plugins
# registered, and its core specs refuse to run with plugins loaded.
failed=0
bundle exec rspec --format documentation spec/requests/forum_bookmark_search_spec.rb || failed=1
bundle exec rspec \
  plugins/chat/spec/lib/chat/message_bookmarkable_spec.rb \
  plugins/discourse-data-explorer/spec/lib/data_explorer/query_group_bookmarkable_spec.rb || failed=1
LOAD_PLUGINS=0 bundle exec rspec \
  spec/lib/bookmark_query_spec.rb \
  spec/services/post_bookmarkable_spec.rb \
  spec/services/topic_bookmarkable_spec.rb || failed=1
exit "$failed"
IN
