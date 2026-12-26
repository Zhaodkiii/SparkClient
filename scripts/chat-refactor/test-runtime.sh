#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
derived=${1:?Provide arm64 Debug simulator DerivedData directory}
device=${2:?Provide a booted iOS Simulator UDID}
p="$derived/Build/Products/Debug-iphonesimulator"
headers="$derived/Build/Intermediates.noindex/SparkClient.build/Debug-iphonesimulator/SparkClient.build"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R "$p/SparkClient.app/SparkClient.momd" "$work/"
cp "$p/SparkClient.app/zh-Hans.lproj/Localizable.strings" "$work/"
# There is no XCTest scheme. Reuse its test bodies with fail-fast assertions
# and link to the actual app module without bootstrapping the signed-in app.
sed -e '/^#if canImport(XCTest)/d' -e '/^#endif/d' \
    -e 's/^import XCTest/@testable import SparkClient/' -e 's/: XCTestCase {/{/' \
    SparkClient/Tests/Chat/ChatStorageTransactionTests.swift > "$work/Storage.swift"
xcrun --sdk iphonesimulator swiftc -parse-as-library -target arm64-apple-ios17.0-simulator \
    -I "$p" -Xcc "-I$headers/SparkClient-project-headers.hmap" \
    "$work/Storage.swift" scripts/chat-refactor/tests/ChatRuntimeTests.swift scripts/chat-refactor/tests/*CardFixtures.swift \
    "$p/SparkClient.app/SparkClient.debug.dylib" -Xlinker -rpath -Xlinker "$p/SparkClient.app" -o "$work/run"
xcrun simctl spawn "$device" "$work/run"
if [[ "${3:-}" == --wire ]]; then
    xcrun simctl spawn "$device" "$work/run" emit "$work"
    (
        cd ../SparkService
        env -u SPARK_TEST_MYSQL_SOCKET DJANGO_SETTINGS_MODULE=SparkService.test_settings \
            LOG_API_IO_ENABLED=false .venv/bin/python -B scripts/chat_wire_test.py "$work"
    )
    xcrun simctl spawn "$device" "$work/run" verify "$work"
fi
