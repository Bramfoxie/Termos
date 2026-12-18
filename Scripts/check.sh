#!/bin/sh
set -eu

if [ -z "${DEVELOPER_DIR:-}" ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

for package in "$root"/Packages/*/; do
    swift test --package-path "$package" --cache-path "$root/.agents/cache/swiftpm"
done

xcodebuild build -scheme Termos -project "$root/Termos.xcodeproj" \
    -derivedDataPath "${TERMOS_CHECK_DERIVED_DATA:-$root/.agents/cache/DerivedData}" \
    -clonedSourcePackagesDirPath "$root/.agents/cache/SourcePackages" \
    -skipPackagePluginValidation \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
