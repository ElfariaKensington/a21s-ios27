#!/usr/bin/env bash
set -euo pipefail
src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="${1:-$src/out}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Payload/Installer.app"
mkdir -p "$bundle"
cp "$src/Info.plist" "$bundle/"
cp "$src"/InstallerIcon@*x.png "$bundle/"

flags=(-arch arm64 -miphoneos-version-min=16.5 -Os -fobjc-arc -Wall -Wextra
       -Wno-unused-parameter -framework Foundation -larchive)
xcrun --sdk iphoneos clang "${flags[@]}" -framework UIKit \
    "$src/Installer.m" "$src/IPAInstall.m" "$src/Sources.m" -o "$bundle/Installer"
xcrun --sdk iphoneos clang "${flags[@]}" "$src/bootstrap.m" "$src/IPAInstall.m" -o "$stage/ipa-bootstrap"
codesign -f -s - --entitlements "$src/entitlements.plist" --generate-entitlement-der "$bundle"
codesign -f -s - --entitlements "$src/entitlements.plist" --generate-entitlement-der "$stage/ipa-bootstrap"
codesign --verify --strict "$bundle"
(cd "$stage" && /usr/bin/zip -q -r IPAInstaller.ipa Payload)
mv "$stage/IPAInstaller.ipa" "$stage/ipa-bootstrap" "$out/"
