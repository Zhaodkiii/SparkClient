#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc SparkClient/Projects/Features/CareServices/RecheckSchedule.swift scripts/care-tests/main.swift -o "$work/run"
for zone in Asia/Shanghai America/Los_Angeles Europe/Paris; do
    TZ="$zone" "$work/run"
done
