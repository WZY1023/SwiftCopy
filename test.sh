#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
output="$project/build"
mkdir -p "$output/checks" "$output/module-cache"

for suite in EngineChecks TransferChecks; do
    xcrun swiftc -O -module-cache-path "$output/module-cache" -o "$output/$suite" \
        "$project/Sources/Engine.swift" "$project/Sources/Transfer.swift" "$project/Tests/$suite.swift"
    "$output/$suite" "$output/checks"
done

xcrun swiftc -O -module-cache-path "$output/module-cache" -o "$output/TransferSpeedChecks" \
    "$project/Sources/TransferSpeed.swift" "$project/Tests/TransferSpeedChecks.swift"
"$output/TransferSpeedChecks"
