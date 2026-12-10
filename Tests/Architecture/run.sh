#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-architecture.XXXXXXXX")"
files=()
while IFS= read -r -d "" file; do files+=("$file"); done < <(
    find "$root/muzika" -name '*.swift' ! -name MuzikaApp.swift -print0
)
options=(-parse-as-library -swift-version 6 -target arm64-apple-macosx27.0
    -Xfrontend -disable-sandbox -module-cache-path "${MUZIKA_ARCHITECTURE_MODULE_CACHE:-$scratch/module-cache}")
if [[ "${1:-}" == --typecheck ]]; then
    xcrun swiftc -typecheck "${options[@]}" "$root/Tests/Architecture/ArchitectureCheck.swift" "${files[@]}"
else
    xcrun swiftc -O -whole-module-optimization "${options[@]}" "$root/Tests/Architecture/ArchitectureCheck.swift" \
        "${files[@]}" -o "$scratch/ArchitectureCheck"
    "$scratch/ArchitectureCheck" "$scratch"
fi
