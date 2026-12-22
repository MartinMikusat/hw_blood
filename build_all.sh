#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$ROOT/bin"

MODE="${1:-speed}"
if [[ "$MODE" == "debug" ]]; then
    FLAGS=(-debug)
else
    FLAGS=(-o:speed -no-bounds-check -disable-assert)
fi

build_one() {
    local name="$1"
    local dir="$ROOT/odin/$name"
    if [[ ! -f "$dir/main.odin" ]]; then
        echo "[skip] $name (no main.odin)"
        return 0
    fi
    echo "[build] $name (${FLAGS[*]})"
    hw-odin build "$dir" -out:"$ROOT/bin/$name" "${FLAGS[@]}"
}

if [[ $# -ge 2 ]]; then
    shift
    for t in "$@"; do
        build_one "$t"
    done
else
    for t in odu ojq oawk ofd ogrep; do
        build_one "$t"
    done
fi
