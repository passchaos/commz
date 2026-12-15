#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
selection=zig
if [[ $# -ne 0 ]]; then selection=$1; fi
case "$selection" in
    zig|bench|iceoryx2|rustdds) ;;
    *) printf 'usage: %s [zig|bench|iceoryx2|rustdds]\n' "$0" >&2; exit 2 ;;
esac

while IFS=$'\t' read -r name revision url; do
    case "$name" in
        iceoryx2|rustdds) [[ $selection == bench || $selection == "$name" ]] || continue ;;
        *) [[ $selection == zig ]] || continue ;;
    esac
    destination="$repo/../$name"
    if [[ ! -e $destination ]]; then
        if [[ $name == rustdds ]]; then
            if [[ -z "${COMMZ_RUSTDDS_URL:-}" ]]; then
                printf 'Set COMMZ_RUSTDDS_URL to the checkout containing %s.\n' "$revision" >&2
                exit 1
            fi
            url=$COMMZ_RUSTDDS_URL
        fi
        git clone --no-checkout -- "$url" "$destination"
        git -C "$destination" checkout --detach "$revision"
    fi
    actual=$(git -C "$destination" rev-parse HEAD)
    if [[ $actual != "$revision" ]] || [[ -n $(git -C "$destination" status --porcelain --untracked-files=no) ]]; then
        printf '%s must be at %s with clean tracked files (HEAD %s).\n' "$destination" "$revision" "$actual" >&2
        exit 1
    fi
    printf '%s %s\n' "$name" "$actual"
done < "$repo/tools/dependencies.tsv"
