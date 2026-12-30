#!/bin/bash
# Makes the empty database $1 for the forum.
# The forum's own role is no superuser and may not add pgvector, so the extensions are made here.
set -euo pipefail
psql --quiet --set ON_ERROR_STOP=1 --set name="${1:?}" <<'SQL'
create database :"name" owner discourse;
\connect :"name"
create extension hstore;
create extension pg_trgm;
create extension unaccent;
create extension vector;
SQL
