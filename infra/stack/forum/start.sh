#!/bin/bash
# Starts the forum as the user "discourse": database migrations, then nginx and the web workers.
# It replaces /sbin/boot, which needs root for cron, syslog and log files. Here Docker keeps the
# logs, and the container ends when nginx or the web workers end, so Docker starts it again.
# "start-forum migrate" ends after the migrations. restore.sh uses it.
set -euo pipefail
cd /var/www/discourse

# The rest of the container is read-only. Discourse rewrites these two folders at every start, so they
# are volumes, filled with what this image was built with.
for dir in tmp app/assets/generated; do find "$dir" -mindepth 1 -delete; done
tar --extract --file /opt/forum/writable.tar

mkdir -p /shared/{uploads,backups,log/rails,tmp/backups,tmp/restores}
for log in production production_errors sidekiq unicorn.stdout unicorn.stderr; do
  ln -sf /dev/stdout "/shared/log/rails/$log.log"
done
ln -sf /dev/stdout /var/log/nginx/access.log
# Site logo and other files the settings refer to, for a forum that starts with an empty folder
cp --archive --no-clobber /opt/discourse-seed-uploads/. /shared/uploads/

bundle exec rake db:migrate
[[ ${1:-} != migrate ]] || exit 0

nginx -c /etc/nginx/forum.conf &
nginx=$!
LD_PRELOAD=$RUBY_ALLOCATOR thpoff bundle exec pitchfork -E production -c config/pitchfork.conf.rb &
web=$!
# QUIT lets running requests finish
stop() { kill -QUIT "$nginx" "$web" 2> /dev/null || true; }
trap stop TERM INT
wait -n || true
stop
wait || true
exit 1
