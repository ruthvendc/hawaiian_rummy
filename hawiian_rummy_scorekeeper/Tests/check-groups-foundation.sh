#!/bin/sh
set -eu

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
source_dir="$project_dir/hawiian_rummy_scorekeeper"
output_dir="$(mktemp -d)"
trap 'rm -rf "$output_dir"' EXIT

xcrun --sdk macosx swiftc -D DEBUG -default-isolation MainActor \
    -target "$(uname -m)-apple-macosx26.0" \
    "$source_dir/Models/GameModels.swift" \
    "$source_dir/Services/AppDataExport.swift" \
    "$source_dir/Services/PersonalHistoryDeletion.swift" \
    "$source_dir/Models/GroupGame.swift" \
    "$source_dir/Models/GroupModels.swift" \
    "$source_dir/Models/PlayerName.swift" \
    "$source_dir/Services/GroupCache.swift" \
    "$source_dir/Services/GroupMembershipDenialStore.swift" \
    "$source_dir/Services/GameRules.swift" \
    "$source_dir/Services/GroupGameJournal.swift" \
    "$source_dir/Services/GroupCloudEnvironment.swift" \
    "$source_dir/Services/GroupGameReviewModel.swift" \
    "$source_dir/Services/GroupGameSyncCoordinator.swift" \
    "$source_dir/Services/GroupGameStore.swift" \
    "$source_dir/Services/GroupRepository.swift" \
    "$source_dir/Services/GroupRefreshDiagnostics.swift" \
    "$source_dir/Services/GroupRoster.swift" \
    "$source_dir/Services/GroupCloudStore.swift" \
    "$source_dir/Services/GroupRosterCloudStore.swift" \
    "$source_dir/Services/GroupsModel.swift" \
    "$source_dir/Services/GroupRecordsModel.swift" \
    "$source_dir/Services/GroupRecordsHistoryLoader.swift" \
    "$source_dir/Services/RecordsStatistics.swift" \
    "$source_dir/Services/GroupRecordsAdapter.swift" \
    "$source_dir/Services/GroupGameSetupModel.swift" \
    "$project_dir/Tests/GroupsFoundationChecks.swift" \
    "$project_dir/Tests/PrivacyDataChecks.swift" \
    "$project_dir/Tests/GroupManagementChecks.swift" \
    "$project_dir/Tests/GroupDiscoveryChecks.swift" \
    "$project_dir/Tests/GroupNetworkPathChecks.swift" \
    "$project_dir/Tests/GroupMembershipDenialChecks.swift" \
    -o "$output_dir/GroupsFoundationChecks"

"$output_dir/GroupsFoundationChecks"
