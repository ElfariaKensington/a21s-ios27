#!/usr/bin/env bash
# Build the A21s Phone and system volume components from the patched Scion sources.
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
source_dir="${SCION_WORK:-$root/work}"
output_dir="${1:-$root/out/call-audio}"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
source="$source_dir/userland/src"

if [[ ! -f $source/call_audio_route.h ]]; then
    echo "Missing patched Scion sources. Run ./install.sh --setup-sources first." >&2
    exit 1
fi

mkdir -p "$output_dir"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT

compile=(xcrun --sdk iphoneos clang -isysroot "$sdk" -O2)
ios=("${compile[@]}" -target arm64-apple-ios17.0)

for arch in arm64 arm64e; do
    "${compile[@]}" -target "$arch-apple-ios17.0" -fobjc-arc -dynamiclib -framework Foundation \
        -install_name /usr/lib/libhakios.callroute.dylib \
        -o "$build_dir/callroute.$arch.dylib" "$source/inject_callroute.m"
done
xcrun lipo -create "$build_dir/callroute.arm64.dylib" "$build_dir/callroute.arm64e.dylib" \
    -output "$build_dir/libhakios.callroute.dylib"

"${ios[@]}" -fobjc-arc -framework Foundation -framework CoreTelephony -framework CallKit -framework AVFAudio \
    -o "$build_dir/telephonyd" "$source/telephonyd.m"
"${ios[@]}" -o "$build_dir/volte_call" "$source/volte_call.c"

metal="$source_dir/tools/ios27/metal"
"${ios[@]}" -fobjc-arc -dynamiclib -install_name /usr/lib/m.dylib \
    -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
    -framework IOSurface -framework AVFoundation -framework AudioToolbox -framework AVFAudio \
    -framework CoreFoundation -o "$build_dir/m.dylib" "$metal/sbmtlc.c" "$metal/sbwall.m"

codesign -f -s - --entitlements "$source/telephonyd.entitlements" "$build_dir/telephonyd"
for file in volte_call m.dylib libhakios.callroute.dylib; do
    codesign -f -s - "$build_dir/$file"
done
for file in telephonyd volte_call m.dylib libhakios.callroute.dylib; do
    codesign --verify "$build_dir/$file"
    install -m 0755 "$build_dir/$file" "$output_dir/$file"
done
