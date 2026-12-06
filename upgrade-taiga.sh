#!/usr/bin/env sh

# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# Copyright (c) 2021-present Kaleidos INC
#
# Brings an existing install up to whatever this checkout's
# docker-compose.yml needs. On a fresh install, or one that's already
# current, that's just a normal pull + up. When the running taiga-db is
# on an older Postgres major version than this checkout targets, a plain
# pull + up won't carry the data across that jump safely, so this backs
# the database up first (via backup-taiga.sh's own logic), then migrates
# it: stop the stack, pull the new images, start a fresh taiga-db and
# restore the backup into it, recreate RabbitMQ from scratch (it only
# ever holds in-flight background jobs - nothing durable lives there),
# then bring the rest of the stack up.

set -eu

cd "$(dirname "$0")"
set -a
. ./.env
set +a

target_pg_major=$(docker compose config --images taiga-db | grep -oE '[0-9]+' | head -1)

current_pg_major=""
if docker compose exec -T taiga-db true 2>/dev/null; then
    current_pg_major=$(docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -tAc "SHOW server_version_num" | cut -c1-2)
fi

if [ -z "$current_pg_major" ] || [ "$current_pg_major" -ge "$target_pg_major" ]; then
    echo "Nothing to migrate - pulling and starting the current images."
    docker compose pull
    docker compose up -d
    exit 0
fi

echo "Running Postgres $current_pg_major, this checkout needs $target_pg_major - migrating."

mkdir -p backups
dump="backups/taiga-db-$(date +%Y%m%d-%H%M%S).sql"
echo "Backing up your database first..."
docker compose exec -T taiga-db pg_dumpall -U "$POSTGRES_USER" >"$dump"
echo "Backed up to $dump ($(du -h "$dump" | cut -f1)) - keep this safe before continuing."

echo "Stopping the stack..."
docker compose down

echo "Pulling the new images..."
docker compose pull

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

echo "Starting the rest of the stack..."
docker compose up -d

echo "Done. Postgres is now $target_pg_major; RabbitMQ was recreated fresh. Your pre-migration backup is kept at $dump."
