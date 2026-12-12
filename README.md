# Termos

Termos is a macOS SSH client with port forwarding, written in Swift and SwiftUI.

## Requirements

macOS 26 or later. Xcode 27.2 with its bundled Swift toolchain.

## Layout

App holds the application target. Packages/TermosKit holds shared Swift
modules, starting with TermosCore. Scripts/check.sh builds and tests both.

## Build and check

Run Scripts/check.sh from the repository root. It runs the package tests
with swift test and builds the Termos scheme with xcodebuild, keeping
caches under .agents/cache. It exits non-zero on any failure.
