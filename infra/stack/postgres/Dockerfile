# The same PostgreSQL version as the Discourse image (PG_MAJOR), with pgvector, which Discourse needs.
FROM pgvector/pgvector:1.0.0-pg18-trixie@sha256:63e9cea029fb69c2afb405eadc3e39e40d0619028d7745d203c04fd3352d3f2d
COPY --chmod=755 init.sh /docker-entrypoint-initdb.d/init.sh
COPY --chmod=755 new-database.sh /usr/local/bin/new-database
# The locale Discourse uses for its own databases. It is part of PostgreSQL, so an update of the
# operating system in this image can't change the order of texts and damage indexes.
ENV POSTGRES_INITDB_ARGS="--encoding=UTF8 --locale-provider=builtin --builtin-locale=C.UTF-8 --locale=C.UTF-8 --auth-local=peer --auth-host=scram-sha-256"
USER postgres
# Sized for 640 MB of memory
CMD ["postgres", "-c", "shared_buffers=192MB", "-c", "effective_cache_size=512MB", "-c", "work_mem=8MB", \
     "-c", "maintenance_work_mem=64MB", "-c", "max_connections=60", "-c", "random_page_cost=1.1"]
