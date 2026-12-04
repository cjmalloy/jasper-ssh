#!/bin/sh
set -e

if [ "$1" = "nginx" ]; then
    find /docker-entrypoint.d/ -follow -type f -name '*.sh' -perm -u+x | sort -V | while read -r f; do
        echo "$0: Launching $f"
        "$f"
    done
fi

exec "$@"
