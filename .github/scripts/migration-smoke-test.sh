#!/usr/bin/env sh

# Regression test for upgrade-taiga.sh / backup-taiga.sh: simulates an
# existing install on the versions this fork replaced (just the stateful
# services - taiga-db and both RabbitMQs, by the same names and
# healthchecks the real docker-compose.yml uses), seeds real data, then
# points the real, current docker-compose.yml at it and runs the actual
# upgrade path. Asserts the data survived and that re-running on an
# already-current stack takes the no-op path.
#
# Runs this twice: once with the old stack left running when the compose
# file is swapped (the straightforward case), and once with it stopped
# first (a perfectly normal thing to do before upgrading, and the exact
# case that silently skipped migration and crashed Postgres against
# incompatible data before this test covered it).

set -eu

repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
cleanup() {
    for d in "$work/running" "$work/stopped"; do
        [ -d "$d" ] && (cd "$d" && docker compose down -v) 2>/dev/null
    done
    rm -rf "$work"
    return 0
}
trap cleanup EXIT

run_scenario() {
    name="$1"
    stop_before_upgrade="$2"
    dir="$work/$name"
    mkdir -p "$dir"

    # Copy the whole tree, not just the scripts - taiga-gateway's bind
    # mount and anything else relative to the compose file needs to be
    # there too, same as a real deployment directory.
    cp -R "$repo_root/." "$dir/"
    rm -rf "$dir/.git"
    cd "$dir"
    set -a
    # shellcheck disable=SC1091
    . ./.env
    set +a
    # `docker compose config` bakes in a project name derived from the
    # directory, which would otherwise fight with the plain compose
    # file's own (directory-derived) name in the second phase below and
    # make the two phases land in different projects. Pin one name.
    export COMPOSE_PROJECT_NAME="taiga-migration-smoke-test-$name"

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
            echo "[$name] old taiga-db never came up" >&2
            exit 1
        }
        sleep 1
    done
    docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d taiga \
        -c "CREATE TABLE canary(id int); INSERT INTO canary VALUES (1);" >/dev/null

    # A real install's role password can drift from .env's current value
    # (it only gets applied when a data directory is first initialized,
    # never on a later start against existing data - .env can be rotated
    # independently of what's actually stored). Simulate that drift so
    # the assertions below only pass if the migration actually corrects
    # it, not just because it never diverged in this test.
    docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d postgres \
        -c "ALTER ROLE \"$POSTGRES_USER\" WITH PASSWORD 'some-old-forgotten-password';" >/dev/null

    if [ "$stop_before_upgrade" = "yes" ]; then
        echo "[$name] stopping the old stack before swapping the compose file..."
        docker compose down
    fi

    # Now point at the real, current compose file and run the actual
    # upgrade path against it - this is what's actually under test.
    cp "$repo_root/docker-compose.yml" docker-compose.yml
    ./upgrade-taiga.sh

    row=$(docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d taiga -tAc "SELECT id FROM canary;")
    [ "$row" = "1" ] || {
        echo "[$name] canary row missing after migration" >&2
        exit 1
    }

    # docker compose exec talks over the trusted local socket, which
    # never checks a password at all - it would pass even with the
    # drifted password still in place. Use a real TCP connection, the
    # same way taiga-back actually connects, to prove it was fixed.
    row=$(PGPASSWORD="$POSTGRES_PASSWORD" docker compose exec -T -e PGPASSWORD taiga-db \
        psql -h 127.0.0.1 -U "$POSTGRES_USER" -d taiga -tAc "SELECT id FROM canary;")
    [ "$row" = "1" ] || {
        echo "[$name] couldn't connect over TCP with .env's password after migration" >&2
        exit 1
    }

    version=$(docker compose exec -T taiga-db psql -U "$POSTGRES_USER" -d taiga -tAc "SHOW server_version;")
    case "$version" in
    17*) ;;
    *)
        echo "[$name] expected Postgres 17 after migration, got $version" >&2
        exit 1
        ;;
    esac

    out=$(./upgrade-taiga.sh 2>&1)
    case "$out" in
    *"Nothing to migrate"*) ;;
    *)
        echo "[$name] re-running on an already-current stack should have taken the no-op path:" >&2
        echo "$out" >&2
        exit 1
        ;;
    esac

    echo "[$name] passed."

    # Both scenarios bind the same host port (9000) for taiga-gateway,
    # and run sequentially on the same machine - tear this one down
    # before the next starts, or it fails on a port conflict, not on
    # anything actually under test.
    docker compose down -v
}

run_scenario running no
run_scenario stopped yes

echo "Migration smoke test passed."
