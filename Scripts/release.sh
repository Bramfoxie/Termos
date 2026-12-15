#!/bin/sh
# Builds an ad hoc signed Release app into the directory given as the first argument.
# TERMOS_DERIVED_DATA and TERMOS_SOURCE_PACKAGES override the Xcode build directories.
set -eu

cd "$(dirname "$0")/.."
destination=${1:?usage: Scripts/release.sh <output directory>}
derived=${TERMOS_DERIVED_DATA:-.agents/cache/DerivedData}
packages=${TERMOS_SOURCE_PACKAGES:-.agents/cache/SourcePackages}
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

xcodebuild -project Termos.xcodeproj -scheme Termos -configuration Release \
    -derivedDataPath "$derived" -clonedSourcePackagesDirPath "$packages" \
    -skipPackagePluginValidation \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    CURRENT_PROJECT_VERSION="$(git rev-list --count HEAD)" build

app="$destination/Termos.app"
mkdir -p "$destination"
rm -rf "$app"
ditto "$derived/Build/Products/Release/Termos.app" "$app"
# An incremental build keeps the old date of the bundle directory, and the Dock
# can then go on showing the icon it cached for an earlier build.
touch "$app"
codesign --verify --deep --strict "$app"
