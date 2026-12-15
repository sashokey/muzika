#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TEMP_DIR:-${TMPDIR:-/tmp}}/muzika-swift.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
host="$(dirname "$(xcrun --find swift)")/../lib/swift/host"
xcrun swiftc -swift-version 6 -warnings-as-errors -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" \
    "$root/Scripts/SwiftPolicy.swift" -o "$scratch/SwiftPolicy"
"$scratch/SwiftPolicy" "$root"
if [[ "${1:-}" == --test ]]; then
    python3 -Werror "$root/Tests/SwiftPolicy/check.py" "$scratch/SwiftPolicy"
fi
