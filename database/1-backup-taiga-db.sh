#!/usr/bin/env sh

# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# Copyright (c) 2021-present Kaleidos INC
#
# Dumps the running taiga-db database to backups/ (or to $1, if given).
# Safe to run any time the stack is up. upgrade-taiga.sh takes its own
# backup before migrating anything, since that may need a different,
# older image than the one this script's "docker compose exec" would use.
#
# The dump is a full pg_dumpall - it contains your database's actual
# data, so it's kept out of git and locked down to the owner only.

set -eu

cd "$(dirname "$0")"
set -a
# shellcheck disable=SC1091
. ./.env
set +a

mkdir -p backups
chmod 700 backups
out="${1:-backups/taiga-db-$(date +%Y%m%d-%H%M%S).sql}"

if ! (umask 077 && docker compose exec -T taiga-db pg_dumpall -U "$POSTGRES_USER" >"$out") 2>/dev/null; then
    rm -f "$out"
    echo "Could not back up taiga-db - is the stack running? (docker compose up -d)" >&2
    exit 1
fi

echo "Backed up to $out ($(du -h "$out" | cut -f1))."
