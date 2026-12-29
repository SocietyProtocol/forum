#!/bin/bash
# Runs on the server once the services are up. Fails if this release does not work.
# A gateway or mail server that does not answer only gives a warning: going back to the previous release would not help.
set -euo pipefail
cd "$(dirname "$0")"

# The background jobs start last. Each process writes a sign of life to Redis, which ends after a minute.
alive() {
  docker compose exec -T redis sh -c 'for p in $(redis-cli -n 1 smembers processes); do redis-cli -n 1 exists "$p"; done' | grep --count 1
}
for _ in {1..30}; do ! alive > /dev/null || break; sleep 2; done
alive > /dev/null || { echo 'The background jobs do not run' >&2; exit 1; }

docker compose exec -T forum bash -s <<'SH'
failed=0
# Discourse gives a plain page without scripts to what does not look like a browser
ask() {
  curl --silent --max-time 30 --user-agent 'Mozilla/5.0 Chrome/140.0.0.0' --header "Host: $DISCOURSE_HOSTNAME" \
    --header 'X-Forwarded-Proto: https' "$@"
}
expect() { # expect <what> <path> <text in the answer>
  if ! ask --fail "http://127.0.0.1$2" | grep --quiet --fixed-strings --text -- "$3"; then
    echo "$1: not as expected" >&2
    failed=1
  fi
}
page=$(ask 'http://127.0.0.1/login')
link() { grep --only-matching --max-count=1 --extended-regexp "$1" <<< "$page" | head -1; }
expect 'Status' /srv/status ok
expect 'Login page' /login '<html'
expect 'Style sheet' "$(link '/stylesheets/common_[^"]+\.css[^"]*' | sed 's/&amp;/\&/g')" '{'
expect 'Script' "$(link ' src="/assets/js/discourse-[^"]+\.js' | cut -d '"' -f 2)" ';'
expect 'Wallet script' /plugins/discourse-siwe-auth/javascripts/siwe.iife.js ';'
expect 'Wallet message' '/discourse-siwe/message.json?eth_account=0x0000000000000000000000000000000000000001&chain_id=1' "$DISCOURSE_HOSTNAME wants you to sign in"
gateway=$(curl --silent --max-time 10 --output /dev/null --write-out '%{http_code}' --config - <<< "
url = \"$DISCOURSE_SIWE_SOCIETY_SUBGRAPH_URL\"
header = \"Authorization: Bearer $DISCOURSE_SIWE_SOCIETY_SUBGRAPH_TOKEN\"
json = \"{}\"") || true
[[ $gateway =~ ^(200|400|403)$ ]] || echo "Warning: the query gateway answers $gateway" >&2
# Signs in to the mail server, but sends nothing
curl --silent --show-error --max-time 20 --output /dev/null --ssl-reqd --request NOOP --variable %DISCOURSE_SMTP_USER_NAME \
  --variable %DISCOURSE_SMTP_PASSWORD --expand-user '{{DISCOURSE_SMTP_USER_NAME}}:{{DISCOURSE_SMTP_PASSWORD}}' \
  "smtp://$DISCOURSE_SMTP_ADDRESS:$DISCOURSE_SMTP_PORT" || echo 'Warning: signing in to the mail server failed, so no mail goes out' >&2
exit $failed
SH
