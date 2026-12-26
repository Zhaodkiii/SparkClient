#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
derived=${1:?Provide Debug simulator DerivedData}
device=${2:?Provide a booted simulator UDID}
out=${3:?Provide a screenshot directory}
mkdir -p "$out"
if [[ -e "$out/done" || -e "$out/report" || -e "$out/failure" ]]; then
    echo "Choose a fresh directory for this run" >&2
    exit 2
fi
p="$derived/Build/Products/Debug-iphonesimulator"
headers="$derived/Build/Intermediates.noindex/SparkClient.build/Debug-iphonesimulator/SparkClient.build"
work=$(mktemp -d)
id="local.spark.CardGallery.test$(uuidgen | tr -d '-')"
trap 'xcrun simctl uninstall "$device" "$id" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
app="$work/CardGallery.app"
cp -R "$p/SparkClient.app" "$app"
plutil -replace CFBundleIdentifier -string "$id" "$app/Info.plist"
plutil -replace CFBundleExecutable -string CardGallery "$app/Info.plist"
xcrun --sdk iphonesimulator swiftc -parse-as-library -target arm64-apple-ios17.0-simulator \
  -I "$p" -Xcc "-I$headers/SparkClient-project-headers.hmap" tests/*CardFixtures.swift tests/CardGallery.swift \
  "$app/SparkClient.debug.dylib" -Xlinker -rpath -Xlinker @executable_path -o "$app/CardGallery"
codesign --force --sign - "$app"
xcrun simctl install "$device" "$app"
dir=$(xcrun simctl get_app_container "$device" "$id" data)/Documents
echo "$dir"
xcrun simctl launch --stdout="$out/stdout" --stderr="$out/stderr" "$device" "$id"
for i in {1..160}; do
    if [[ -e "$dir/done" || -e "$dir/failure" ]]; then break; fi
    sleep 1
done
cp -R "$dir/." "$out/"
if [[ -f "$out/failure" ]]; then cat "$out/failure" >&2; exit 1; fi
test -f "$out/done"
# Compare fixture names to the actual block enum, including any new kinds.
awk '/^nonisolated enum ChatMessageBlockKind:/ { kinds=1; next }
     kinds && /^}/ { exit }
     kinds && $1=="case" { print $2 }' \
    ../../SparkClient/Projects/Features/Chat/Domain/ChatMessage/ChatMessage.swift | sort > "$work/expected"
test -s "$work/expected"
for phase in stream final reopen; do
    awk -F '[- ]' -v phase="$phase" '$3==phase {print $2}' "$out/report" | sort > "$work/actual"
    diff -u "$work/expected" "$work/actual"
done
awk -F '[- ]' '
    $4 > 403 || $4 <= 0 || $5 <= 36 {print "Check size", $0; errors++}
    $3 == "final" {w[$2]=$4; h[$2]=$5}
    $3 == "reopen" && (w[$2]!=$4 || h[$2]!=$5) {print "Changed on reopen", $0; errors++}
    END {print NR, "frames"; exit (errors > 0)}
' "$out/report"
