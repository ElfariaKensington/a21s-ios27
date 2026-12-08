#!/usr/bin/env bash
# Build iOS 16.5 (20F66) boot payload and system APFS image for Samsung Galaxy A21s (SM-A217F, Exynos 850)
# with full Exynos 850 driver support, telephony/VoLTE/SMS, NetworkExtension VPN support, and IPAInstaller.app.
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
ipsw="${1:?Usage: build_ios16_a21s.sh PATH_TO_IPSW}"
ipsw="$(cd "$(dirname "$ipsw")" && pwd)/$(basename "$ipsw")"
expected_sha=c1091c401f67e3aa7cdfeb2cc19e6c79be3c957aae4e097a019e9ccea07d52f2
printf '%s  %s\n' "$expected_sha" "$ipsw" | shasum -a 256 -c -

work="${SCION_WORK:-$root/work}"
base_rev="$(tr -d '[:space:]' < "$root/patches/scion-kernel.base")"

if [[ ! -d "$work/.git" ]]; then
    git clone https://github.com/Scion-Project/scion-kernel.git "$work"
    git -C "$work" checkout --detach "$base_rev"
fi

for patch in "$root/patches/scion-kernel-a21s.patch" "$root/patches/ios16-scion-a21s.patch" "$root/patches/ios16-telephony-a21s.patch"; do
    [[ -f "$patch" ]] || continue
    if git -C "$work" apply --reverse --check "$patch" 2>/dev/null; then
        echo "Patch already applied: $(basename "$patch")"
    else
        git -C "$work" apply --check "$patch"
        git -C "$work" apply "$patch"
    fi
done

mkdir -p "$work/wifi/lx"
rm -rf "$work/wifi/lx/scsc"
cp -R "$root/scsc-driver/wifi/lx/scsc" "$work/wifi/lx/scsc"
cp "$root/scsc-driver/tools/mk-scsc-wlan.sh" "$work/tools/mk-scsc-wlan.sh"
chmod +x "$work/tools/mk-scsc-wlan.sh"

scsc_ref="$root/refs/exynos850-scsc"
if [[ ! -d "$scsc_ref/.git" ]]; then
    mkdir -p "$root/refs"
    git clone --depth 1 https://github.com/ivanmeler/android_kernel_samsung_exynos850.git "$scsc_ref"
    git -C "$scsc_ref" apply "$root/patches/scsc-wlan-src.patch"
fi

tools_dir="$(mktemp -d)"
trap 'rm -rf "$tools_dir"' EXIT
if command -v 7zz >/dev/null 2>&1 && ! command -v 7z >/dev/null 2>&1; then
    ln -s "$(command -v 7zz)" "$tools_dir/7z"
fi
export PATH="$tools_dir:/opt/homebrew/bin:$PATH"
mkdir -p "$root/out"

# Build IPAInstaller.app ahead of userland/build.sh so it is staged into both System APFS (/Applications) and /redwood/Applications
if [[ -f "$root/ipa-installer/build.sh" ]]; then
    bash "$root/ipa-installer/build.sh" "$root/out/ipa-installer"
    ipa_tmp="$(mktemp -d)"
    /usr/bin/unzip -q "$root/out/ipa-installer/IPAInstaller.ipa" -d "$ipa_tmp"
    mkdir -p "$work/apps"
    rm -rf "$work/apps/IPAInstaller.app"
    cp -R "$ipa_tmp/Payload/Installer.app" "$work/apps/IPAInstaller.app"
    rm -rf "$ipa_tmp"
fi

cd "$work"
KEEP=1 bash sysimage/unpack.sh "$ipsw"
if [[ ! -d xnu-src/xnu-8796.121.2 ]]; then
    bash xnu/apply.sh
fi

python3 tools/hakios-config.py defconfig a21s
bash xnu/sync-drivers.sh xnu-src/xnu-8796.121.2
python3 tools/hakios-config.py kernel --tree xnu-src/xnu-8796.121.2

bash xnu-deps/setup.sh --stage1
SCSC_WIFI=1 bash xnu-deps/setup.sh --stage2
SCSC_SRC="$scsc_ref/drivers/misc/samsung/scsc" \
SLSI_SRC="$scsc_ref/drivers/net/wireless/scsc" \
    bash tools/mk-scsc-wlan.sh

SCSC_WIFI=1 bash tools/make-kernel.sh "-j${JOBS:-8}"
DRIVERS="softpipe,panfrost" NO_AIR=1 bash tools/mk-mesa.sh
SYSTEM=1 KEEP_BIG_IN_ROOT=1 GL=1 NO_AIR=1 QUIET=1 ALONE=1 RC=rc.launchd REST=1 BT=0 bash userland/build.sh

# Embed IPAInstaller.app in /redwood/Applications as well and ensure native App Store flow
rm -f userland/root/lib/libhakios.store.dylib
if [[ -f userland/root/etc/inject.conf ]]; then
    grep -v '^/redwood/lib/libhakios\.store\.dylib ' userland/root/etc/inject.conf > userland/root/etc/inject.conf.tmp || true
    mv userland/root/etc/inject.conf.tmp userland/root/etc/inject.conf
fi
if [[ -d "$work/apps/IPAInstaller.app" ]]; then
    mkdir -p userland/root/Applications
    rm -rf userland/root/Applications/IPAInstaller.app
    cp -R "$work/apps/IPAInstaller.app" userland/root/Applications/IPAInstaller.app
fi
if [[ -f userland/root/etc/rc.jobs ]] && ! grep -q "hakios-appinst rescan" userland/root/etc/rc.jobs; then
    printf '\n/redwood/bin/hakios-appinst rescan\n' >> userland/root/etc/rc.jobs
fi
python3 tools/apfs/mkapfs.py -z --plain fw -o userland/root.apfs redwood=userland/root

bash xnuloader/mkidentity.sh sysimage/DeviceTree.d22ap.im4p
CLANG="${CLANG:-xcrun clang}" LLD_LINK="${LLD_LINK:-lld-link}" bash xnuloader/build.sh

cmdline="devsh=1 bootcpu=1 cpus=7 ufs=2 ufs_write=1 var_hfs=ufs_SCIONVAR_data system_apfs=ufs_SYSTEM fbscale=2 fb_flip=1 fb_ca_hz=120 fb_rt=1 fb_threads=4 panel=1 panel_sleep=1 backlight=2 brightness_bridge=1 s2mu106_fg=1 rtc_pmic=1 torch=3 haptic=5 tmu=2 tmu_enable=1 cpufreq_gov=1 cpufreq_gov_log=60 usb_gadget=5 usb_gadget_soc=exynos850 usb_gadget_clk=1 sma1303=3 abox=8 abox_mic=1 abox_rmem=1 scsc_wlan=8 cp=7 cp_nv=2 cp_rfs=1 cp_if=1 mali=9 cam_a21s=1"
python3 xnuloader/mkpayload.py -o "$root/out/a21s-ios16.bin" \
    loader.efi=xnuloader/loader.efi kernel=hakios-kernel ramdisk=userland/root.apfs \
    --cmdline "$cmdline"
cp -c userland/system.apfs "$root/out/a21s-ios16-system.apfs"
