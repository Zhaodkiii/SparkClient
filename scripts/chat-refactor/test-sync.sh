#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
temp_dir="$(mktemp -d)"
trap 'if [ -f "$temp_dir/tests" ]; then unlink "$temp_dir/tests"; fi; rmdir "$temp_dir"' EXIT
sources=SparkClient/Projects/Features/Chat/Infrastructure
swiftc -parse-as-library -swift-version 6 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault \
    "$sources"/ChatMergeEngine.swift "$sources"/ChatSyncScheduler.swift "$sources"/ChatInboundPipeline.swift "$sources"/ChatSyncEngine.swift \
    scripts/chat-refactor/tests/ChatSyncTests.swift -o "$temp_dir"/tests
"$temp_dir"/tests
swiftc -parse-as-library -swift-version 6 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault \
    "$sources"/ChatSyncScheduler.swift "$sources"/ChatRealtimeSyncClient.swift \
    scripts/chat-refactor/tests/ChatRealtimeTests.swift -o "$temp_dir"/tests
"$temp_dir"/tests
