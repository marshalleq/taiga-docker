#!/usr/bin/env sh

# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# Copyright (c) 2021-present Kaleidos INC
#
# Dumps the running taiga-db database to backups/. Safe to run any time
# the stack is up, upgrade or no upgrade - upgrade-taiga.sh also calls
# this itself before migrating anything.

set -eu

cd "$(dirname "$0")"
set -a
. ./.env
set +a

mkdir -p backups
out="backups/taiga-db-$(date +%Y%m%d-%H%M%S).sql"

if ! docker compose exec -T taiga-db pg_dumpall -U "$POSTGRES_USER" >"$out" 2>/dev/null; then
    rm -f "$out"
    echo "Could not back up taiga-db - is the stack running? (docker compose up -d)" >&2
    exit 1
fi

echo "Backed up to $out ($(du -h "$out" | cut -f1))."
