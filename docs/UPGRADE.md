# Forum upgrade and ownership runbook

Applies to the Discourse forum built from this repo and deployed by `.github/workflows/deploy.yml` (section 14).

The decided production configuration for the plugin release (badge to group mapping,
group sync, gating, badge mirror, env vars) is in
[`docs/PRODUCTION_SETTINGS.md`](PRODUCTION_SETTINGS.md).

## 1. Who owns what

| Area | Owner |
| --- | --- |
| Docker image, Discourse version, plugin pin, deploy pipeline, backups, rollback | August |
| Site settings (admin UI), moderation, content, verifying behaviour on staging | Fritz |
| Production deploys | August: AWS accepts a deploy only from a run that August started, by a merge or by hand |

Both subscribe to Discourse security announcements: watch the Announcements
and Security categories on meta.discourse.org and the security advisories of
`discourse/discourse` on GitHub.

## 2. Cadence

- Monthly: bump to the latest stable Discourse tag.
- Security releases: ship to staging the same day and to prod within 72 hours.
- A plugin change ships when a deploy is triggered (section 5), not on the monthly clock.

## 3. The upgrade flow

1. **Branch off `staging`.** Change the `FROM` line in `Dockerfile` to the new tag, pinned by digest:
   `FROM discourse/discourse:<tag>@sha256:<digest>`. Get the digest with
   `docker buildx imagetools inspect discourse/discourse:<tag>`. Update the two `<tag>` labels at the bottom of the
   `Dockerfile` and the one in `scripts/test_placeholders.py` to the same tag. Then go through section 13.
2. **Merge into `staging`.** This builds the images and deploys them to staging.
3. **Smoke test.** Run the checklist in section 8 against staging.
4. **Fritz checks settings.** Compare staging's overridden settings with the
   baseline (section 10) and click through login, a gated category and admin > Plugins.
5. **Merge `staging` into `main`**, at a quiet time: the forum is away while it restarts. This deploys the very images
   that ran on staging. Nothing is built again. The deploy fails if `main` then holds other files than those that ran
   on staging.
6. **Smoke test production** (section 8, read-only checks only).

Migrations run at every start, before the web workers. After any bump this must print 0:
`outpost-compose forum exec forum bundle exec rake db:migrate:status | grep -c '^ *down'`

## 4. The copy before a deploy

The server makes one by itself before every deploy (section 14, "Way back after a version bump").

## 5. How a plugin change ships

`.plugin-pin` holds the one commit of the plugin that the image is built with: 40 characters and nothing else. A plugin
change ships by a pull request into `staging` that changes this file, and reaches production with the next merge of
`staging` into `main`. The build fails if the file is missing or holds anything else.

## 6. When a deploy fails

`infra/stack/check.sh` runs on the server after each start. If it fails, the server goes back to the release before by
itself, and the run on GitHub is red. The full output is in AWS, under Systems Manager > Run Command.

A push to `main` waits up to 20 minutes for the release from staging. "No release with exactly these files ran on
staging" means that the deploy to staging is not finished or failed, or that `main` holds something that `staging` does
not. Get staging green with the same files, then: Actions > Deploy to the forum server > Run workflow, on `main`. The
button "Re-run" does nothing here. If staging built the same files twice, `main` takes the first release. For the
second, give its `sha256:…` by hand.

## 7. Going back

Actions > Deploy to the forum server > Run workflow, on `main`, with the older release (`sha256:…`, from the summary of
its staging run). Only the newest releases are kept. Then revert the change on both branches, or the next merge deploys
it again. After a change of the Discourse version the database has to go back too: section 14, "Way back after a
version bump".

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
# on the server:
docker inspect -f '{{index .Config.Labels "io.societyprotocol.siwe-auth.ref"}}' outpost-forum-forum-1
outpost-compose forum exec forum grep -m1 '# version:' plugins/discourse-siwe-auth/plugin.rb
                              # 5. label equals .plugin-pin; version is the expected one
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
  admin UI and the env value wins. Changing one is August's job and needs a deploy (section 14, "Settings").
- Settings marked `secret: true` in the plugin (`siwe_society_subgraph_token`,
  `siwe_society_badges_rpc_url`) are hidden in the UI, but if set through the UI they are
  stored in the `site_settings` table. Keep them env-only.
- Rule of thumb: env for endpoints, tokens and anything that differs per environment;
  admin UI for what Fritz tunes (group mapping, sync mode, statement, exempt list).
  The values decided for production, and the env var names the prod forum needs, are
  listed in [`docs/PRODUCTION_SETTINGS.md`](PRODUCTION_SETTINGS.md).
- Dump a redacted baseline (run it on staging first):

```bash
outpost-compose forum exec -T forum bash -c \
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
so it can come from any older version.

**Prove the database upgrade** before production, with a copy: `infra/stack/restore.sh` loads a dump into the new
version, compares the rows of every table with the dump and migrates.

## 14. The forum's own server

`infra/stack` is the forum with PostgreSQL, Redis and cloudflared for a server with 4 GB, and
`.github/workflows/deploy.yml` ships it.

- **Deploy.** Every push to `staging` builds and deploys to staging, and its summary names the release. Every push to
  `main` deploys the release to production that ran on staging with exactly the same files. By hand: Actions > Deploy
  to the forum server > Run workflow.
  Repo variable: `AWS_REGION`. Repo secret, only so that GitHub masks it in the logs: `AWS_ACCOUNT_ID`.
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
