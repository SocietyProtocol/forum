#!/bin/bash
# Builds the images of infra/stack as forum-<service>:build, before the job has any access to AWS.
set -euo pipefail
cd "$(dirname "$0")/../.."
export DOCKER_DEFAULT_PLATFORM=linux/amd64
pin=$(< .plugin-pin)
[[ $pin =~ ^[0-9a-f]{40}$ ]] || { echo '.plugin-pin must be one full commit of the plugin' >&2; exit 1; }
docker build --tag forum-forum:build --build-arg "SIWE_REF=$pin" --build-arg "FORUM_REVISION=$(git rev-parse HEAD)" .
docker build --tag forum-postgres:build infra/stack/postgres
