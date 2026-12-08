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

flags=(-arch arm64 -miphoneos-version-min=16.5 -Os -fobjc-arc "-ffile-prefix-map=$src=/src" -Wall -Wextra
       -Wno-unused-parameter -framework Foundation -larchive)
xcrun --sdk iphoneos clang "${flags[@]}" -framework UIKit \
    "$src/Installer.m" "$src/IPAInstall.m" "$src/Sources.m" -o "$bundle/Installer"
xcrun --sdk iphoneos clang "${flags[@]}" "$src/bootstrap.m" "$src/IPAInstall.m" -o "$stage/ipa-bootstrap"
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=16.5 -Os -fobjc-arc "-ffile-prefix-map=$src=/src" -Wall -Wextra \
    -Wno-unused-parameter -Wno-deprecated-declarations \
    -framework Foundation -framework CoreGraphics -framework ImageIO \
    "$src/hakios_appinst.m" -o "$stage/hakios-appinst"
xcrun strip -x "$bundle/Installer" "$stage/ipa-bootstrap" "$stage/hakios-appinst"
codesign -f -s - --entitlements "$src/entitlements.plist" --generate-entitlement-der "$bundle"
codesign -f -s - --entitlements "$src/entitlements.plist" --generate-entitlement-der "$stage/ipa-bootstrap"
codesign -f -s - --entitlements "$src/hakios_appinst.entitlements" --generate-entitlement-der "$stage/hakios-appinst"
codesign --verify --strict "$bundle"
codesign --verify --strict "$stage/hakios-appinst"
(cd "$stage" && /usr/bin/zip -q -r IPAInstaller.ipa Payload)
mv "$stage/IPAInstaller.ipa" "$stage/ipa-bootstrap" "$stage/hakios-appinst" "$out/"
