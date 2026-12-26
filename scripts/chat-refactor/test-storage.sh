#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT
xcrun momc SparkClient/Projects/App/Resources/SparkClient.xcdatamodeld "$temp_dir/SparkClient.momd"
xcrun swiftc scripts/chat-refactor/tests/ChatStorageMigration.swift -o "$temp_dir/benchmark"
cd "$temp_dir"
./benchmark
