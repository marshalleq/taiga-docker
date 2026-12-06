#!/usr/bin/env sh

# Regression test for upgrade-taiga.sh / backup-taiga.sh: simulates an
# existing install on the versions this fork replaced (just the stateful
# services - taiga-db and both RabbitMQs, by the same names and
# healthchecks the real docker-compose.yml uses), seeds real data, then
# points the real, current docker-compose.yml at it and runs the actual
# upgrade path. Asserts the data survived and that re-running on an
# already-current stack takes the no-op path.

set -eu

repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
cleanup() {
    (cd "$work" && docker compose down -v) 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

# Copy the whole tree, not just the scripts - taiga-gateway's bind mount
# and anything else relative to the compose file needs to be there too,
# same as a real deployment directory.
cp -R "$repo_root/." "$work/"
rm -rf "$work/.git"
cd "$work"
set -a
# shellcheck disable=SC1091
. ./.env
set +a
# `docker compose config` bakes in a project name derived from
# $repo_root, which would otherwise fight with the plain compose file's
# own (directory-derived) name in the second phase below and make the
# two phases land in different projects. Pin one name for both.
export COMPOSE_PROJECT_NAME=taiga-migration-smoke-test

# Old-style compose: this checkout's real taiga-db/rabbitmq service
# definitions, downgraded to what this fork replaced them from - a
# stand-in for an existing older install.
docker compose -f "$repo_root/docker-compose.yml" config \
    taiga-db taiga-async-rabbitmq taiga-events-rabbitmq \
    | sed \
        -e 's#postgres:17-alpine#postgres:12.3#' \
        -e 's#rabbitmq:4-management-alpine#rabbitmq:3.8-management-alpine#g' \
    >docker-compose.yml

docker compose up -d taiga-db
tries=0
until docker compose exec -T taiga-db pg_isready -U "$POSTGRES_USER" >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -lt 30 ] || {
        echo "old taiga-db never came up" >&2
        exit 1
    }
    sleep 1
done
docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d taiga \
    -c "CREATE TABLE canary(id int); INSERT INTO canary VALUES (1);" >/dev/null

# Now point at the real, current compose file and run the actual
# upgrade path against it - this is what's actually under test.
cp "$repo_root/docker-compose.yml" docker-compose.yml
./upgrade-taiga.sh

row=$(docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d taiga -tAc "SELECT id FROM canary;")
[ "$row" = "1" ] || {
    echo "canary row missing after migration" >&2
    exit 1
}

version=$(docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d taiga -tAc "SHOW server_version;")
case "$version" in
17*) ;;
*)
    echo "expected Postgres 17 after migration, got $version" >&2
    exit 1
    ;;
esac

out=$(./upgrade-taiga.sh 2>&1)
case "$out" in
*"Nothing to migrate"*) ;;
*)
    echo "re-running on an already-current stack should have taken the no-op path:" >&2
    echo "$out" >&2
    exit 1
    ;;
esac

echo "Migration smoke test passed."
