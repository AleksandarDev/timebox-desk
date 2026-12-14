#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -r -- "$test_dir"' EXIT

sources=()
for file in "$root"/source/*.swift; do
    if [[ "$(basename "$file")" != main.swift ]]; then sources+=("$file"); fi
done
xcrun swiftc "${sources[@]}" "$root"/tests/*.swift -lsqlite3 -o "$test_dir/check"
"$test_dir/check" "$test_dir" "$@"
