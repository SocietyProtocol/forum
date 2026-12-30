# Forum upgrade and ownership runbook

Applies to the Discourse forum built from this repo (`society-forum:staging`
and `society-forum:prod`, deployed by `.github/workflows/deploy-aws.yml`).
Names below come from the repo and from earlier inspection of the AWS box. Items
marked **verify** were not confirmed against the live box when this was written.

The decided production configuration for the plugin release (badge to group mapping,
group sync, gating, badge mirror, env vars, GitHub environments) is in
[`docs/PRODUCTION_SETTINGS.md`](PRODUCTION_SETTINGS.md).

## 1. Who owns what

| Area | Owner |
| --- | --- |
| Docker image, Discourse version, plugin pin, deploy pipeline, backups, rollback | August |
| Site settings (admin UI), moderation, content, verifying behaviour on staging | Fritz |
| Production deploys | August (the `production` GitHub environment should require his approval, and only counts once the AWS role trust policy is narrowed, section 12) |

Both subscribe to Discourse security announcements: watch the Announcements
and Security categories on meta.discourse.org and the security advisories of
`discourse/discourse` on GitHub.

## 2. Cadence

- Monthly: bump to the latest stable Discourse tag.
- Security releases: ship to staging the same day and to prod within 72 hours.
- A plugin change ships when a deploy is triggered (section 5), not on the monthly clock.

## 3. The upgrade flow

1. **Staging branch.** On `staging`, change the `FROM` line in `Dockerfile` to the new tag, pinned by digest:
   `FROM discourse/discourse:<tag>@sha256:<digest>`. Get the digest with
   `docker buildx imagetools inspect discourse/discourse:<tag>` (or `docker pull`
   then `docker image inspect --format '{{index .RepoDigests 0}}'`).
   Update the two `<tag>` labels at the bottom of the `Dockerfile` to the same tag
   (`scripts/test_placeholders.py` fails if they differ). Then go through section 13.
2. **Push to `staging`.** The workflow runs the `test` job, then `deploy-staging`:
   builds on the box, recreates `staging-forum`, and fails the job if the health
   check or the plugin assertion fails (section 6).
3. **Smoke.** Run the checklist in section 8 against staging, then the Sepolia
   e2e (`web3-app-client/scripts/e2e`, step `A14b` once it exists).
4. **Fritz checks settings.** Compare staging's overridden settings with the
   baseline (section 10) and click through login, a gated category and admin > Plugins.
5. **Merge `staging` into `main`** (PR). The `deploy-prod` job waits for the
   `production` environment approval (one-time GitHub setup, section 12).
6. **Before approving prod: back up the database (section 4).** The pipeline
   does not take the backup for you. When the Discourse version changes, do it on staging too,
   before step 2: without that copy there is no complete way back (section 7).
7. **Approve.** The job builds, recreates `prod-forum`, waits up to 10 minutes for
   `/srv/status` and checks the plugin SHA. Only when all of that passes does it tag the
   new image `society-forum:prod-good` (the old `-good` becomes `-prev`, section 7).
8. **Smoke prod** (section 8, read-only checks only).

Deploys queue, they never overlap. Staging and prod run on the same box, so
both deploy jobs share one GitHub concurrency group (`aws-outpost-forum`): a
staging push that arrives while a prod deploy runs waits for it, and the other
way round. GitHub keeps only one waiting run per group, so a newer waiting run
replaces an older waiting one (the older shows as "Canceled"; re-run it, which
matters most for a waiting prod rollback). A second guard runs on the box: the
remote script takes an exclusive `flock` on `/tmp/society-build.lock` for the whole
build, recreate and health wait (waits up to 30 minutes, then fails without touching
docker) and works in its own `mktemp -d` directory, so even a manual overlap cannot
delete another run's build context. The web client and subgraph deploy scripts
are copies of this one and must use the same lock file to be covered.

Downtime: `--force-recreate` stops the single container; expect a few minutes
of unavailability while Discourse boots. The build also runs on the live
instance (`docker build --network=host` over SSM) and competes with the running
forum for CPU and memory, so deploy prod at a quiet time.

Migrations run at every start, before the web workers: the image sets `MIGRATE_ON_BOOT=1` and
`/etc/service/unicorn/run` acts on it, so `POST_DEPLOY_CMD` in the workflow is not needed. After any bump,
`docker exec -u discourse -w /var/www/discourse society-staging-forum-1 bundle exec rake db:migrate:status | grep -c '^ *down'`
must print 0.

## 4. Pre-deploy backup

The forum database lives in its own Postgres container (compose project
`society-db`, **verify** with `docker ps --format '{{.Names}}' | grep forum-postgres`):
`society-db-prod-forum-postgres-1` (prod) and `society-db-staging-forum-postgres-1`
(staging). Database `discourse`, user `discourse`. Run on the box (SSM):

```bash
sudo mkdir -p /data/prod/backups && df -h /data | tail -1
docker exec society-db-prod-forum-postgres-1 pg_dump -U discourse -d discourse -Fc \
  > /data/prod/backups/forum-$(date -u +%Y%m%dT%H%M%SZ).dump
ls -lh /data/prod/backups | tail -3
docker exec -i society-db-prod-forum-postgres-1 pg_restore --list < "$(ls -t /data/prod/backups/forum-*.dump | head -1)" | head -5
```

It runs inside the Postgres container, so the client version always matches the
server and no password is needed (local socket). Uploads are not in the dump;
they live on the forum volume (`persist-uploads.sh`). An EBS snapshot of the
instance is the alternative if the dump is too slow.

For staging use the staging container and a folder of its own. The staging forum has no volume, so every new
container starts with the seed uploads only: after a deploy, also a failed one, and after a way back (section 7).
To keep the others, copy them out before and back after it, always from the same directory. The `/.` matters:
without it a second copy lands in `staging-uploads/uploads`, and the forum does not find those files. The folder
keeps the files of earlier copies, so a second try after a failed deploy loses nothing.

```bash
mkdir -p staging-uploads
docker cp society-staging-forum-1:/shared/uploads/. ./staging-uploads/
# after the deploy or the way back
docker cp ./staging-uploads/. society-staging-forum-1:/shared/uploads/
docker exec society-staging-forum-1 chown -R discourse:www-data /shared/uploads
```

## 5. How a plugin change ships

The image pins the plugin by commit: the deploy script resolves the tip of the
plugin branch (`main` for prod, `staging` for staging) with `git ls-remote` and
builds with `--build-arg SIWE_REF=<sha>`. A new SHA busts the cache, so a plugin
push now really ships once a deploy runs. A plugin push alone does not start a deploy. Either:

- run **Actions > Deploy to AWS > Run workflow**, choose `staging` or `main`,
  optionally paste a 40-char plugin commit (`plugin_sha`); or
- have the plugin repo send a `repository_dispatch`:
  `POST /repos/SocietyProtocol/forum/dispatches` with
  `{"event_type":"plugin-updated","client_payload":{"env":"staging","sha":"<optional>"}}`.
  The plugin repo needs a fine-grained token with Contents + Actions write on the forum
  repo stored as its own secret (August to create; nothing is stored in this repo).
  Wire `env: staging` from the plugin's `staging` branch first. Do not wire `env: prod`
  until the release path in `docs/RELEASE_SEQUENCING.md` is decided.

**Pins.** What a build uses for the plugin, first match wins: the `plugin_sha` workflow input or
dispatch `sha` (that run only), the SHA in `.plugin-pin` at the root of the deployed branch (see
below), the tip of the plugin branch. `plugin_sha` alone is **one-shot**: the next push to
the branch re-resolves the tip. To hold a plugin commit across pushes, commit it to `.plugin-pin`
(one full lowercase SHA, nothing else). The test job checks the file's format, a malformed file
fails the deploy even when `plugin_sha` is given, and the post-deploy check asserts the container
runs that commit.

- **Staging** has `.plugin-pin` committed (the plugin `staging` commit it runs). Empty
  or absent would mean "follow the tip of plugin `staging`"; that is how staging picked up a
  broken wallet bundle, so keep the file and move it on purpose: a plugin change ships to staging
  by a forum PR that updates `.plugin-pin`.
- **Prod refuses to build without it.** The `deploy-prod` job sets `PIN_REQUIRED=1`, and the test
  job applies the same rule for prod runs: with `.plugin-pin` missing or empty on `main` the run
  fails before anything is uploaded or built, also when `plugin_sha` is given. Prod never builds
  the tip of plugin `main`.
- **The file rides along when `staging` is merged into `main`.** Staging's pin is a plugin
  `staging` commit, which may hold work that must not reach prod yet (see
  `docs/RELEASE_SEQUENCING.md`). Every staging-to-main PR must set `.plugin-pin` on `main` to the
  plugin commit approved for prod, and the reviewer checks that line of the diff.

Dispatch inputs are untrusted text. `.github/scripts/prepare-target.sh` accepts only
`ref` exactly `main` or `staging`, `env` exactly `staging` or `prod`, and a plugin SHA of
exactly 40 lowercase hex characters (length and charset, so a value with a newline cannot
pass), and writes only validated values to `$GITHUB_OUTPUT`. `deploy-outpost.sh` and the
`Dockerfile` repeat the SHA check. `scripts/test_deploy_pipeline.py` covers multi-line,
short, long, uppercase and injected values.

`workflow_dispatch` and `repository_dispatch` only work once this workflow file is on the
default branch.

## 6. Health check, and what a failed deploy looks like

After the container is recreated the script polls inside the container
(`docker exec <container> curl http://localhost/srv/status`, with
`X-Forwarded-Proto: https` so `FORCE_HTTPS` does not redirect) until the body is
exactly `ok`, for up to `HEALTH_TIMEOUT_SECONDS` (600). It then asserts that the
plugin checkout in the container (`git rev-parse HEAD`) and the image label
`io.societyprotocol.siwe-auth.ref` both equal the SHA that was built, and prints the
`# version:` line of `plugin.rb`. On any failure the job exits non-zero and prints the last 50 log lines
(credentials masked) plus the exact rollback command, which restores `society-forum:<env>-good`. Other services opt in by setting
`HEALTH_URL_PATH`; without it the script behaves as before.

**Public wallet bundle check.** The check above runs inside the container, so it cannot see
what browsers get. Discourse serves `/plugins/discourse-siwe-auth/javascripts/siwe.iife.js`
with `cache-control: public, max-age=31536000, immutable` and Cloudflare caches it, so an older
copy at the same URL keeps being served after a deploy. After the health check the box
therefore fetches the bundle from the public host (`PUBLIC_BUNDLE_URL`, through Cloudflare,
with browser headers), at the URL the page loads:

- when the plugin has `assets/javascripts/discourse/lib/siwe-bundle-version.js` (plugin
  `staging` does, `main` does not yet), `siwe.iife.js?v=<SIWE_BUNDLE_VERSION>`. The version must
  be the start of the bundle's sha256, or the deploy fails;
- otherwise the plain URL, the one the older plugin loads.

The deploy fails, and `-good` does not move, when the public copy's sha256 differs from
`/var/www/discourse/public/plugins/discourse-siwe-auth/javascripts/siwe.iife.js` in the new
container, or when either copy holds a `Could not resolve "<pkg>"` (or
`__vite-optional-peer-dep`) stub. Only a non-200 answer is retried (`PUBLIC_BUNDLE_ATTEMPTS`,
default 6, 10 s apart); a wrong body is not, because a cached copy does not change by waiting.
The output shows both sha256 values and the `cf-cache-status` / `age` headers.

When it fails on a mismatch, the new container is already serving and the rollback command
does not help (the stale copy is at the CDN, not in the image). Purge
`/plugins/discourse-siwe-auth/*` for that host in Cloudflare (owner), then re-run the deploy. A
plugin that loads the versioned URL avoids this for new bundles. Do not fetch a new `?v=` URL by
hand before the deploy that ships it: the old container would answer it with the old bundle
and Cloudflare would keep that answer under the new URL.

## 7. Rollback

Every build is tagged `society-forum:<env>-<forum sha12>[-p<plugin sha7>]` (the newest 5 are kept).
Two more tags are the rollback targets, and they move **only after a deploy has passed its checks**:

- `society-forum:<env>-good`: the last release whose container passed the health check and the
  plugin assertion (or, for a service without a health check, whose `docker compose up` succeeded).
- `society-forum:<env>-prev`: the `-good` before that one.

On success the job first tags the old `-good` as `-prev`, then tags the new image as `-good`.
A failed build, a failed `compose up` or a failed health check never touches either tag, so
`-good` is the release to return to even after several failed attempts in a row. A re-run of the
build that is already `-good` leaves `-prev` alone. Pruning of the old SHA tags skips anything that
is `-good`, `-prev`, the current `society-forum:<env>` or used by a running container.
`society-forum:<env>-good` was created by hand on the box from the image running when this
pipeline was introduced, so the first deploy finds it (if `-good` is missing the failure
output says so and the first healthy deploy creates it).

```bash
# on the box, prod shown; for staging use staging-forum / society-forum:staging
docker image ls society-forum
docker tag society-forum:prod-good society-forum:prod
cd /opt/society && docker compose -f apps.yml up -d --no-deps --force-recreate prod-forum
```

**Rolling back a plugin pin:** if the bad release was a plugin commit chosen with `plugin_sha`,
rolling back by re-running with the old SHA only lasts until the next push; commit the old SHA
to `.plugin-pin` too (section 5), or use the `-good` image above, which the next push to the branch
will also replace by a fresh build of whatever the branch and pin resolve to.

This is the command a failed deploy prints. Nothing rolls back automatically: a failed prod
health check leaves the broken container running until someone runs it. After the rollback
the live tag is `-good` again; the next healthy deploy advances `-good`/`-prev` as above.

To go further back, use `society-forum:prod-prev` or `docker tag society-forum:prod-<sha> society-forum:prod`.

**Staging uploads:** every way back in this section makes a new container. On staging, copy the uploads out before
it and back after it (section 4), or all but the seed files are gone.

### Way back after a change of the Discourse version

The command above is not enough here. The new version changes the database at its first start, also when a
check fails after that. In a rehearsal 2026.8.0 started on a database changed by 2027.1.0 and passed the health
check, and people could sign in, read and write. But a member's own profile, their notifications page and
saving preferences answered with error 500, because the new version had removed a column. So the old image needs
the old database: the dump of section 4. **What was written since the dump is lost for the forum.** It stays
in the database that is set aside.

Save this as a file, fill in the first lines and run it with `bash`:

```bash
set -e
E=prod                          # or staging
DUMP=<the dump of section 4>
FORUM=society-$E-forum-1; PG=society-db-$E-forum-postgres-1; REDIS=society-$E-redis-1
cd /opt/society
docker exec -i $PG pg_restore --list < "$DUMP" > /dev/null
docker compose -f apps.yml stop $E-forum

# Set the changed database aside and load the dump into an empty one.
docker exec $PG psql -U discourse -d postgres -v ON_ERROR_STOP=1 \
  -c "ALTER DATABASE discourse RENAME TO discourse_failed_$(date -u +%Y%m%d%H%M)" -c "CREATE DATABASE discourse"
docker exec -i $PG pg_restore -U discourse -d discourse --exit-on-error < "$DUMP"

# A forum that is stopped while it migrates leaves a lock behind, and the next start waits for up to 5 minutes.
export REDISCLI_AUTH="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' $FORUM | sed -n 's/^DISCOURSE_REDIS_PASSWORD=//p')"
docker exec -e REDISCLI_AUTH $REDIS redis-cli DEL db_migration

docker tag society-forum:$E-good society-forum:$E
docker compose -f apps.yml up -d --no-deps --force-recreate $E-forum
```

- `-good` has to be the old version: `docker image inspect -f '{{index .Config.Labels "io.societyprotocol.discourse.tag"}}' society-forum:$E-good`.
  If the new version passed its checks and the problem showed up later, the old one is `-prev`.
- Do not load the dump over the changed database with `pg_restore --clean`. The tables that the new version added
  would stay, and the next try to upgrade stops at them.
- Revert the version change on the branch, or the next push deploys it again.
- Once nothing is missing, delete the database that was set aside: `DROP DATABASE "discourse_failed_<time>"`.
- The lock also matters without a way back: after a failed start, delete it before you deploy again. Waiting for
  it takes up to half of the 10 minutes that the health check allows.

## 8. Staging smoke checklist

Replace `HOST` (`staging-forum.societyprotocol.io`). Run after every staging deploy.

```bash
HOST=staging-forum.societyprotocol.io
curl -fsS https://$HOST/srv/status; echo                                   # 1. prints: ok
curl -sS -D - -o /dev/null -A 'Mozilla/5.0' -H 'Accept: application/json' \
  https://$HOST/session/csrf | grep -iE '^(HTTP/|set-cookie: _forum_session|x-discourse-route)'
                              # 2. HTTP 200, _forum_session cookie with "secure", 3. x-discourse-route present
curl -fsS "https://$HOST/discourse-siwe/message.json?eth_account=0x0000000000000000000000000000000000000001&chain_id=11155111" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["message"].splitlines()[0])'
                              # 4. first line starts with: staging-forum.societyprotocol.io wants you to sign in
docker inspect -f '{{index .Config.Labels "io.societyprotocol.siwe-auth.ref"}}' society-staging-forum-1
docker exec society-staging-forum-1 grep -m1 '# version:' /var/www/discourse/plugins/discourse-siwe-auth/plugin.rb
                              # 5. label equals the plugin SHA the job printed; version is the expected one
```

A missing `secure` flag or a domain other than the staging host means the proxy is not
sending `X-Forwarded-Proto: https` or `DISCOURSE_HOSTNAME` is wrong (see `docs/STAGING_ENV.md`).

## 9. Never use the admin "Upgrade" button in production

The page (`/admin/upgrade`) pulls code and restarts inside the running container. The change is lost the
next time the container is recreated, and it bypasses the pinned image, plugin SHA and backups. The image
does not bring the plugin behind that page (`docker_manager`). Do not install it.

## 10. Settings ownership

- A plugin setting is shadowed by an env var named `DISCOURSE_` + the upper-cased setting name
  (`siwe_project_id` by `DISCOURSE_SIWE_PROJECT_ID`). A shadowed setting is read-only in the
  admin UI and the env value wins. The env file lives on the box (`/opt/society/env/forum-*.env`),
  so changing one is August's job and needs a container recreate.
- Settings marked `secret: true` in the plugin (`siwe_society_subgraph_token`,
  `siwe_society_badges_rpc_url`) are hidden in the UI, but if set through the UI they are
  stored in the `site_settings` table. Keep them env-only.
- Rule of thumb: env for endpoints, tokens and anything that differs per environment;
  admin UI for what Fritz tunes (group mapping, sync mode, statement, exempt list).
  The values decided for production, and the env var names the prod forum needs, are
  listed in [`docs/PRODUCTION_SETTINGS.md`](PRODUCTION_SETTINGS.md).
- Dump a redacted baseline (run it on staging first; a `rails runner` needs more memory than the
  forum's container limit, so raise it temporarily and restore it: `docker update --memory 2g --memory-swap 4g <container>`):

```bash
docker exec -i -u discourse -w /var/www/discourse society-staging-forum-1 bash -lc \
  'cat > /tmp/settings_baseline.rb && bundle exec rails runner /tmp/settings_baseline.rb' <<'RUBY'
require "json"
redact = /token|secret|key|password|rpc_url/i
secret_names = SiteSetting.secret_settings.map(&:to_s)
shadowed = SiteSetting.shadowed_settings.map(&:to_s).sort
overrides = DB.query("SELECT name, value, data_type FROM site_settings ORDER BY name").map do |r|
  hide = r.name =~ redact || secret_names.include?(r.name)
  { name: r.name, value: hide ? "[REDACTED]" : r.value, data_type: r.data_type }
end
puts JSON.pretty_generate(overrides: overrides, shadowed_by_env: shadowed)
RUBY
```

  Shadowed settings are listed by name only (their values come from env). Commit the output
  to `docs/settings-baseline-<env>.json` only after reading it once for anything sensitive.
  `SiteSetting.shadowed_settings` and `secret_settings` were taken from Discourse's
  `SiteSettingExtension`; they were **not** re-checked against the running 2026.8.0 source.

## 11. Railway leftovers (TODO, not removed)

`fix-nginx.sh` (adds `listen 8080`) and `EXPOSE 8080` are Railway-era. They were
kept because earlier diagnostics on the box curl `127.0.0.1:8080` inside the forum container and the
Caddy upstream / `apps.yml` port mapping could not be read. To remove them, first run on the box:
`grep -n -B1 -A4 forum /opt/society/Caddyfile` and
`docker compose -f /opt/society/apps.yml config | grep -n -A12 'forum:'` (mask secrets) and confirm nothing
targets 8080, then delete the two items and the `test_placeholders.py` check for `fix-nginx.sh`.
Also still pointing at Railway hosts: the probes in `.grok/workflows/outpost-infra-health.rhai`
(forum-staging host header and cookie probe). Update them to `staging-forum.societyprotocol.io`.

## 12. One-time setup for August

- GitHub > Settings > Environments: create `production`, add required reviewers (August) and
  restrict its deployment branches to `main`. Until it exists with reviewers, `deploy-prod` runs
  without approval. `staging` is also a named environment now (GitHub creates it on first use);
  it needs no reviewers.
- Optional: a plugin-repo workflow that sends the `plugin-updated` dispatch (section 5).

### The environment gate does not protect the prod box until the AWS trust policy is narrowed

The reviewer approval on `production` only gates the `deploy-prod` job. What actually lets a
workflow reach the box is the IAM role `society-github-deploy`, which both deploy jobs assume
through GitHub OIDC and which can run SSM commands on the instance that hosts prod and staging.
A review read its trust policy as accepting any subject under `repo:SocietyProtocol/forum:*` (re-check it in IAM; nothing in this repo defines it). **While
that wildcard stands, anyone who can push a branch or workflow to the forum repo can assume the
role from a job that has no environment, skip the approval, and run commands on the prod box.**
The approval is a process control, not a technical barrier, until the policy is narrowed.

The workflow side is done: `contents: read` at workflow level, `id-token: write` only on
`deploy-staging` and `deploy-prod`, and each of those jobs declares an environment, so their OIDC
subjects are `repo:SocietyProtocol/forum:environment:staging` and
`repo:SocietyProtocol/forum:environment:production`. The AWS change (not made from this repo;
August to do it) is to replace the wildcard `sub` condition with a `StringEquals` on exactly those
two subjects (keep the `aud` of `sts.amazonaws.com`):

```json
"Condition": {
  "StringEquals": {
    "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
    "token.actions.githubusercontent.com:sub": [
      "repo:SocietyProtocol/forum:environment:production",
      "repo:SocietyProtocol/forum:environment:staging"
    ]
  }
}
```

Do it only after this workflow has run once on each environment (a push to `staging`, then a
`main` deploy), or the next deploy fails with `Not authorized to perform sts:AssumeRoleWithWebIdentity`.
Other repos that assume the same role (web client, subgraph) need their own subjects added.
Staging and prod share one box, so a separate prod role would not stop a staging job from reaching
prod containers; the real separation is the environment's reviewers plus its branch restriction.

## 13. What to look at in a new image

The `Dockerfile` leans on some details of the Discourse image. How each was in 2027.1.0-latest, and how to check it:

| What | 2027.1.0-latest | If it changes |
| --- | --- | --- |
| Native gems | The image has no compiler. A build stage from the same image compiles the plugin's gems | The build fails |
| Gems that Discourse loads | openssl 4 and rubyzip 3, while `eth` and `rbsecp256k1` ask for older ones. The plugin takes those two lines out of their gemspecs (1.10.1 or newer) | The build fails with `Gem::ConflictError` |
| JavaScript | Core and the bundled plugins are compiled already. The build compiles only our plugin and fills `public/assets` | `infra/stack/check.sh` finds no script |
| Calendar | One plugin, `discourse-events`, off by default. Older images had two that clashed | The forum does not start |
| Version shown to administrators | From a file in the image. There is no Git repository of Discourse any more, so nothing has to be prepared for it | Slow admin pages |
| PostgreSQL | Discourse ships the tools of version 18 (`PG_MAJOR`) and needs pgvector | See below |
| Links from `public/uploads`, `log` and `tmp` to `/shared` | Made by `/etc/runit/1.d/00-ensure-links`, already in the image | Uploads get lost with the container |

**Security advisories.** `latest` tags of Docker Hub are built from the main branch, and the tag is moved. The
digest says which build it is; the commit is in `config/git-utils-overrides.json`. All published advisories
that do not name an older fixed version than the chosen one:

```bash
gh api --paginate 'repos/discourse/discourse/security-advisories?state=published&per_page=100' \
  --jq '.[] | "\(.published_at[:10]) \(.severity) \(.ghsa_id) fixed in \([.vulnerabilities[].patched_versions] | join(", ")): \(.summary)"' | sort | tail -40
git log --format='%h %cs %s' <commit of the image>..origin/main --grep '^SECURITY'   # fixed since, in a clone of discourse/discourse
```

For 2027.1.0-latest (commit `29ed30c24`, 29 December 2026): 362 advisories, and none names a fixed version newer
than 2026.12.0, whose commit is part of this build.

**PostgreSQL 18.** The stack in `infra/stack` uses it because it is the version Discourse itself ships and tests with,
and because `pg_restore` 18 reads dumps of all older versions. Data gets into the stack as a dump, not as a data folder,
so it can come from any older version. The deployment of sections 3 to 7 keeps the version it has.

**Prove the database upgrade** before production, with a copy: `infra/stack/restore.sh` loads a dump into the new
version, compares the rows of every table with the dump and migrates.

## 14. The forum's own server

`infra/stack` is the forum with PostgreSQL, Redis and cloudflared for a server with 4 GB, and
`.github/workflows/deploy.yml` ships it. It starts only by hand and has nothing to do with `deploy-aws.yml`, which
sections 3 to 7 describe.

- **Deploy.** Actions > Deploy to the forum server > Run workflow. Branch `staging` builds and deploys to staging, and
  its summary names the release. Branch `main` with that release deploys the same images to production.
  Repo variables: `AWS_REGION`, `AWS_ACCOUNT_ID`.
- **Settings.** `infra/stack/settings.txt` lists them all. A changed setting needs a deploy.
- **Checks.** `check.sh` runs on the server after each start. If it fails, the server goes back to the release before.
  A query gateway that does not answer gives a warning only.
- **No email.** No mail server is set, and the server needs no open port for mail. Three settings are fixed in
  `compose.yml`. The others are site settings: the plugin README, "Accounts without email", lists them. Set them once
  in a new forum, and also after restoring a copy of a forum that did not have them yet.
- **First admin** of a new forum: the plugin README, "The first admin". Its commands run as shown under "Commands".
- **Way back after a version bump.** See below.
- **Copies.** `backup.sh`: the database every hour, the uploads once a day. Backups in the admin pages are off.
- **Rights.** All containers run without root, without capabilities, on a read-only file system. The forum does not use
  `/sbin/boot`, which needs root for cron, syslog and log rotation: `start-forum` migrates and then starts nginx and the
  web workers, and Docker keeps the logs. nginx and Discourse run as the same user. Folders that Discourse writes at
  every start (`tmp`, `app/assets/generated`) are volumes, emptied and filled again from the image.
- **Memory.** Measured with two web workers and three background jobs: 0.9 to 1.0 GB idle, 1.2 GB with 20 visitors at
  once, 1.6 GB with a console task beside it. Limit 2.5 GB. PostgreSQL 200 MB of 640, Redis 20 MB of 192.
- **Commands** in the running forum: `outpost-compose forum exec forum bundle exec rails runner '…'`.

### Restoring a copy

`outpost-restore forum` fetches a copy, and `infra/stack/restore.sh` loads it into a database of its own, compares the
rows of every table with the dump and migrates it. Only then does it take the place of the present database. If
something fails before that, the present database is untouched, and the same command can run again.

The database from before is kept as `discourse_before_<time>` and never deleted by a script. The last lines name it and
the command to delete it. All of them: `outpost-compose forum exec postgres psql --list`.

Only a daily copy holds the uploads. If those are lost too, restore the newest daily copy first and then the newest
hourly one: a copy without uploads leaves the uploads on the server as they are.

### Way back after a version bump

After a failed check the server goes back to the release before by itself, but that does not undo changes in the
database. If the old version does not work with the changed database, or a problem shows up days later, load the copy
from before the change with the old release. **What was written since that copy is lost** (it stays in
`discourse_before_<time>`).

`before-deploy.sh` makes a copy before every deploy, in `/opt/outpost/forum/before-deploy`:

```
20270202T090000Z_release-1a2b3c4d5e6f_database-20261221101500-4210     before the version change
20270209T090000Z_release-1a2b3c4d5e6f_database-20270126083000-4260     second try: the first had changed the database
```

`release` is the one that was live at that time (the start of its digest), `database` the newest migration and the
number of migrations. A new version changes the second. The newest copy of each of the last five states is kept.

1. As root on the server. The lock keeps deploys and hourly copies away until you leave this shell.
   ```bash
   cd /opt/outpost/forum && exec 9> lock && flock 9
   ls -1 before-deploy
   readlink current; grep . releases/*/digest
   ```
2. Choose the **copy**: the newest one with the `database` from before the version change. Choose the **release** folder:
   the one whose digest starts with what the copy says after `release-`. The last three releases are there.
3. Load the copy with the scripts of the old release, not with those in `current`:
   ```bash
   cd releases/<folder of the old release>
   GOING_BACK=1 ./before-deploy.sh                      # sets the database password this release knows
   ./restore.sh ../../before-deploy/<the copy>          # refuses a copy that a newer version has changed
   ./check.sh && ln -sfn "$PWD" ../../current && exit
   ```
4. For production, deploy the same release once more with the workflow, so that the image store keeps its images.
   Do not deploy the newer version again before its problem is solved.
