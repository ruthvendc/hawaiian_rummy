#!/bin/sh
set -eu

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
source_dir="$project_dir/hawiian_rummy_scorekeeper"
output_dir="$(mktemp -d)"
trap 'rm -rf "$output_dir"' EXIT

xcrun --sdk macosx swiftc -default-isolation MainActor \
    -target "$(uname -m)-apple-macosx26.0" -module-cache-path "$output_dir/modules" \
    "$source_dir/Models/GameModels.swift" \
    "$source_dir/Models/PlayerName.swift" \
    "$source_dir/Services/GameRules.swift" \
    "$source_dir/Services/PersonalPlayers.swift" \
    "$source_dir/Services/RecordsStatistics.swift" \
    "$source_dir/Services/LifetimeRecords.swift" \
    "$project_dir/Tests/RecordsChecks.swift" \
    -o "$output_dir/RecordsChecks"

"$output_dir/RecordsChecks"
