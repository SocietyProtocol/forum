# Discourse for forum.societyprotocol.io. Tag and digest change together; the two
# labels at the end name the same tag (docs/UPGRADE.md, "The upgrade flow").
FROM discourse/discourse:2027.1.0-latest@sha256:2af4ed9fe39f1fb4e8048e19a124d9898ed1c8e900dcce2c1fe4a909f38cdea0 AS discourse

# The image has no compiler. The plugin's native gems are built in a copy of the same
# image, so Ruby and every library match, and only the results are copied out.
FROM discourse AS build
# rbsecp256k1 unpacks its C sources with rubyzip while it is being built.
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential autoconf automake libtool pkg-config \
  && gem install rubyzip -v 3.7.0 --no-document
WORKDIR /var/www/discourse
USER discourse
# Plugin source. SIWE_REF is a full 40-char commit SHA and wins when set: the
# deploy script resolves it with git ls-remote, so every deploy fetches exactly
# that commit and a new SHA invalidates the cached layer. When SIWE_REF is empty
# (a manual docker build) the branch tip is cloned instead.
ARG SIWE_BRANCH=main
ARG SIWE_REF=
RUN if [ -n "${SIWE_REF}" ]; then \
       { [ "${#SIWE_REF}" -eq 40 ] && case "${SIWE_REF}" in *[!0123456789abcdef]*) false ;; *) true ;; esac; } || { echo "SIWE_REF must be a full 40-char lowercase commit SHA" >&2; exit 1; }; \
       git init -q plugins/discourse-siwe-auth \
         && git -C plugins/discourse-siwe-auth remote add origin \
              https://github.com/SocietyProtocol/discourse-siwe-auth.git \
         && git -C plugins/discourse-siwe-auth fetch -q --depth 1 origin "${SIWE_REF}" \
         && git -C plugins/discourse-siwe-auth checkout -q FETCH_HEAD \
         && [ "$(git -C plugins/discourse-siwe-auth rev-parse HEAD)" = "${SIWE_REF}" ] \
         || { echo "plugin checkout did not land on SIWE_REF ${SIWE_REF}" >&2; exit 1; }; \
     else \
       git clone --depth 1 --branch "${SIWE_BRANCH}" \
         https://github.com/SocietyProtocol/discourse-siwe-auth.git plugins/discourse-siwe-auth; \
     fi \
  && echo "discourse-siwe-auth HEAD: $(git -C plugins/discourse-siwe-auth rev-parse HEAD)" \
  && mkdir -p public/plugins/discourse-siwe-auth/javascripts \
  && cp plugins/discourse-siwe-auth/public/javascripts/siwe.iife.js \
       /var/www/discourse/public/plugins/discourse-siwe-auth/javascripts/siwe.iife.js
# The first load of the plugins installs the gems. Core and the bundled plugins come with
# compiled JavaScript, so this compiles only ours, without Node, and fills public/assets.
RUN SKIP_DB_AND_REDIS=1 LOAD_PLUGINS=1 SKIP_EMBER_CLI_COMPILE=1 \
      bundle exec rake assets:precompile:build_plugins assets:precompile

FROM discourse
WORKDIR /var/www/discourse
COPY --from=build --chown=discourse:discourse /var/www/discourse/plugins/discourse-siwe-auth plugins/discourse-siwe-auth
COPY --from=build --chown=discourse:discourse /var/www/discourse/public/plugins public/plugins
COPY --from=build --chown=discourse:discourse /var/www/discourse/public/assets public/assets
COPY --from=build --chown=discourse:discourse /var/www/discourse/app/assets/generated/discourse-siwe-auth app/assets/generated/discourse-siwe-auth
COPY seed-uploads /opt/discourse-seed-uploads
COPY --chmod=755 persist-uploads.sh /etc/runit/1.d/00-persist-uploads
# Two ways to start, one image: /sbin/boot (runit, as root) with deploy-aws.yml, and
# start-forum without root with infra/stack/compose.yml.
COPY --chmod=755 infra/stack/forum/start.sh /usr/local/bin/start-forum
COPY infra/stack/forum/nginx.conf /etc/nginx/forum.conf
COPY fix-nginx.sh /tmp/fix-nginx.sh
# New volumes take over the owner of these two folders. start.sh says what the archive is for.
RUN bash /tmp/fix-nginx.sh && rm /tmp/fix-nginx.sh \
  && mkdir -p /opt/forum \
  && install -d -o discourse -g www-data /shared /var/nginx/cache \
  && tar --create --file /opt/forum/writable.tar tmp app/assets/generated
ENV PRECOMPILE_ON_BOOT=0 \
    DISABLE_LETSENCRYPT=1 \
    UNICORN_WORKERS=2
EXPOSE 80 8080

# Labels go last so changing them never invalidates the expensive layers above.
# scripts/test_placeholders.py checks that the tag matches the FROM line.
# The plugin label shows the pinned SHA; "unpinned" means the branch tip was cloned
# and the real SHA is only in the build log ("discourse-siwe-auth HEAD: ...").
ARG SIWE_BRANCH=main
ARG SIWE_REF=
ARG FORUM_REVISION=unknown
LABEL org.opencontainers.image.base.name="discourse/discourse:2027.1.0-latest" \
      org.opencontainers.image.revision="${FORUM_REVISION}" \
      io.societyprotocol.discourse.tag="2027.1.0-latest" \
      io.societyprotocol.siwe-auth.ref="${SIWE_REF:-unpinned}" \
      io.societyprotocol.siwe-auth.branch="${SIWE_BRANCH}"
CMD ["/sbin/boot"]
