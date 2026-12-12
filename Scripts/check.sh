#!/bin/sh
set -eu

if [ -z "${DEVELOPER_DIR:-}" ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

swift test --package-path "$root/Packages/TermosKit" --cache-path "$root/.agents/cache/swiftpm"

xcodebuild build -scheme Termos -project "$root/Termos.xcodeproj" \
    -derivedDataPath "$root/.agents/cache/DerivedData" \
    -clonedSourcePackagesDirPath "$root/.agents/cache/SourcePackages" \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
