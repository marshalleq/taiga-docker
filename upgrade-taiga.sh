#!/usr/bin/env sh

# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# Copyright (c) 2021-present Kaleidos INC
#
# Brings an existing install up to whatever this checkout's
# docker-compose.yml needs. On a fresh install, or one that's already
# current, that's just a normal pull + up. When the taiga-db data on
# disk is on an older Postgres major version than this checkout targets,
# a plain pull + up won't carry it across that jump safely, so this
# backs the database up first, then migrates it: pull the new images,
# start a fresh taiga-db and restore the backup into it, recreate
# RabbitMQ from scratch (it only ever holds in-flight background jobs -
# nothing durable lives there), then bring the rest of the stack up.

set -eu

cd "$(dirname "$0")"

# This script only ever acts on the docker-compose.yml already on disk -
# it never looks at git. Running it without pulling first silently
# re-deploys the *old* compose file (same images, same healthchecks,
# same bug fixes missing) while looking exactly like a real update, which
# is as confusing as it sounds. README.md already documents "git pull"
# as the step before this one; make that the actual behaviour instead of
# a step someone can forget. --ff-only refuses to guess at a merge if
# this checkout has diverged (for example, docker-compose.yml edited
# directly against the README's advice) - fix that first, then rerun.
if [ -d .git ]; then
    echo "Checking for upstream changes..."
    git pull --ff-only
fi

set -a
# shellcheck disable=SC1091
. ./.env
set +a

target_pg_major=$(docker compose config --images taiga-db | grep -oE '[0-9]+' | head -1)

# Read the version straight off the data directory rather than asking a
# running container - the old stack may already be stopped (a perfectly
# normal thing to do before upgrading), and a running container only
# proves what's currently up, not what's actually on disk.
current_pg_major=$(docker compose run --rm --no-deps --entrypoint cat taiga-db /var/lib/postgresql/data/PG_VERSION 2>/dev/null || true)

if [ -z "$current_pg_major" ] || [ "$current_pg_major" -ge "$target_pg_major" ]; then
    echo "Nothing to migrate - pulling and starting the current images."
    docker compose pull
    docker compose up -d
    exit 0
fi

echo "Found Postgres $current_pg_major data on disk, this checkout needs $target_pg_major - migrating."

# docker-compose.yml already names the *new* Postgres image, which can't
# start against this old data at all (that's the crash this is here to
# avoid), so back up with a throwaway override that points taiga-db at
# its actual current major version instead - carrying over the user's
# own override file (if any) so bind-mounted data resolves the same way.
override_f=""
[ -f docker-compose.override.yml ] && override_f="-f docker-compose.override.yml"
old_image_file=$(mktemp)
trap 'rm -f "$old_image_file"' EXIT
printf 'services:\n  taiga-db:\n    image: postgres:%s-alpine\n' "$current_pg_major" >"$old_image_file"

old_compose() {
    # shellcheck disable=SC2086
    docker compose -f docker-compose.yml $override_f -f "$old_image_file" "$@"
}

echo "Stopping anything currently running..."
docker compose down

echo "Starting your existing Postgres $current_pg_major to back it up..."
old_compose up -d taiga-db

echo "Waiting for it to come up..."
tries=0
until old_compose exec -T taiga-db pg_isready -U "$POSTGRES_USER" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -ge 30 ]; then
        echo "The existing Postgres $current_pg_major didn't come up to back up from." >&2
        exit 1
    fi
    sleep 2
done

dump="backups/taiga-db-$(date +%Y%m%d-%H%M%S).sql"
echo "Backing up your database first..."
mkdir -p backups
chmod 700 backups
if ! (umask 077 && old_compose exec -T taiga-db pg_dumpall -U "$POSTGRES_USER" >"$dump") 2>/dev/null; then
    rm -f "$dump"
    echo "Could not back up the existing database." >&2
    exit 1
fi
echo "Backed up to $dump ($(du -h "$dump" | cut -f1)). Keep that safe before continuing."

echo "Stopping it again..."
old_compose down
rm -f "$old_image_file"
trap - EXIT

echo "Pulling the new database and queue images..."
docker compose pull taiga-db taiga-async-rabbitmq taiga-events-rabbitmq

for svc_dir in "taiga-db /var/lib/postgresql/data" "taiga-async-rabbitmq /var/lib/rabbitmq" "taiga-events-rabbitmq /var/lib/rabbitmq"; do
    svc=${svc_dir% *}
    dir=${svc_dir#* }
    echo "Clearing $svc's old data directory for the new major version..."
    docker compose run --rm --no-deps --entrypoint sh "$svc" -c "find $dir -mindepth 1 -delete"
done

echo "Starting the database..."
docker compose up -d taiga-db

echo "Waiting for the database to come up..."
tries=0
until docker compose exec -T taiga-db pg_isready -U "$POSTGRES_USER" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -ge 30 ]; then
        echo "taiga-db didn't come up in time. Your backup is at $dump." >&2
        exit 1
    fi
    sleep 2
done

echo "Restoring your data into the new version..."
# pg_dumpall's own CREATE ROLE/CREATE DATABASE statements will warn about
# the role the fresh image already bootstrapped from .env - that's
# expected noise, not a failure; psql keeps going and restores the rest.
docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d postgres <"$dump"

# The dump's own ALTER ROLE statement just restored whatever password the
# old database actually had - which drifts from .env's current value
# whenever a password gets rotated in .env without someone also updating
# the live database (a Postgres image only applies POSTGRES_PASSWORD when
# it initializes an empty data directory, never on a later start against
# existing data). Every other service connects using .env's value, so
# force the role back onto it, rather than leaving everything else broken.
# Passed through an env var and read back with \getenv, never as a SQL
# literal or a command-line argument, so it can't break on a quote in
# the password and never shows up in argv (docker top / ps) or the
# server log. .env is already sourced under "set -a" above, so
# POSTGRES_PASSWORD is already exported - naming it bare here (no
# "=value") makes docker compose read that existing value rather than
# putting it on this command's own argv.
docker compose exec -T -e POSTGRES_PASSWORD taiga-db \
    psql -U "$POSTGRES_USER" -d postgres -v user="$POSTGRES_USER" >/dev/null <<'SQL'
SET log_statement = 'none';
\getenv pw POSTGRES_PASSWORD
ALTER ROLE :"user" WITH PASSWORD :'pw';
SQL

echo "Starting the rest of the stack..."
docker compose up -d

echo "Done. Postgres is now $target_pg_major; RabbitMQ was recreated fresh. Your pre-migration backup is kept at $dump."
