#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$ROOT/bin"

COMPILER="${ODIN_COMPILER:-asgard}"
MODE="speed"
TOOLS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --compiler)
            COMPILER="$2"
            shift 2
            ;;
        --compiler=*)
            COMPILER="${1#*=}"
            shift
            ;;
        debug|speed)
            MODE="$1"
            shift
            ;;
        *)
            TOOLS+=("$1")
            shift
            ;;
    esac
done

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
    echo "[build] $name (compiler=$COMPILER flags=${FLAGS[*]})"
    case "$COMPILER" in
        asgard)
            hw-odin build "$dir" -out:"$ROOT/bin/$name" "${FLAGS[@]}"
            ;;
        asgard-head)
            /Users/martin/projects/hw_asgard/build/asgard-odin build "$dir" -out:"$ROOT/bin/$name" "${FLAGS[@]}"
            ;;
        llvm|upstream)
            HW_ODIN_COMPILER=upstream hw-odin build "$dir" -out:"$ROOT/bin/$name" "${FLAGS[@]}"
            ;;
        *)
            echo "Unknown compiler: $COMPILER (expected: asgard, asgard-head, llvm)" >&2
            exit 2
            ;;
    esac
}

if [[ ${#TOOLS[@]} -gt 0 ]]; then
    for t in "${TOOLS[@]}"; do
        build_one "$t"
    done
else
    for t in odu ojq oawk ofd ogrep; do
        build_one "$t"
    done
fi
