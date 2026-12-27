#!/bin/sh
# Run nixos-rebuild without letting stale daemon workers block the store lock.
#
# A long-lived client (for example nixd) can leave a nix-daemon worker holding
# /nix/var/nix/db/big-lock.  Clear only those workers before starting a rebuild;
# never touch the main daemon, nixd, or an active rebuild/build.
set -eu

lock=/nix/var/nix/db/big-lock

if ps -eo args= | awk '
    /[n]ixos-rebuild|[n]ix-instantiate|[n]ix --|[n]ix build|[n]ix copy|[n]ix store/ {
        found = 1
    }
    END { exit !found }
'; then
    echo "refusing to clean Nix workers while a rebuild or Nix command is active" >&2
    exit 1
fi

holders="$(sudo lslocks -o PID,COMMAND,PATH --noheadings | awk -v lock="$lock" '$2 == "nix-daemon" && $3 == lock { print $1 }')"

for pid in $holders; do
    args="$(ps -o args= -p "$pid")"
    case "$args" in
        "nix-daemon "[0-9]*) ;;
        *)
            echo "skipping unexpected nix-daemon process $pid: $args" >&2
            continue
            ;;
    esac

    echo "clearing stale nix-daemon worker $pid ($args)"
    sudo kill -TERM "$pid" 2>/dev/null || true

done

# Give TERM a short bounded chance to work, then reap only workers that remain.
for pid in $holders; do
    i=0
    while ps -p "$pid" >/dev/null 2>&1 && [ "$i" -lt 10 ]; do
        i=$((i + 1))
        sleep 0.2
    done
    if ps -p "$pid" >/dev/null 2>&1; then
        args="$(ps -o args= -p "$pid")"
        case "$args" in
            "nix-daemon "[0-9]*) sudo kill -KILL "$pid" 2>/dev/null || true ;;
            *) echo "worker $pid exited or changed; leaving it alone" >&2 ;;
        esac
    fi
done

exec sudo nixos-rebuild "$@"
