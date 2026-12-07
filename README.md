# Samsung Galaxy A21s (SM-A217F / Exynos 850) — iOS 16.5 (20F66)

Dual-boot **iOS 16.5 (`20F66`, Darwin `22.5.0` / `xnu-8796.121.2`)** alongside Android on the **Samsung Galaxy A21s (`SM-A217F`, `S5E3830` / Exynos 850)**.

iOS 16.5 uses isolated pinned F2FS files inside `/data/ios` (`/data/ios/payload16`, `/data/ios/system16`, and a persistent `1 GiB` HFS+J `/data/ios/var16.hfs` data volume). Stock Android is untouched, no partitions are resized, and `/data/ios/{payload16,system16,var16.hfs}` can coexist alongside the iOS 27 files on [`main`](../../tree/main).

## Hardware & Software Status

Every row below reflects measured behavior on physical `SM-A217F` hardware (`Exynos 850` / `S5E3830`).

| Subsystem | Status | Verified Details |
| :--- | :--- | :--- |
| **Dual-Boot & Stage 1 Menu** | Working | 8 s boot menu (Android / Recovery / iOS), debounced Vol+/Vol- navigation, one-shot `A21SBOOT` flag, clean stock `boot` backup |
| **CPU & ACPM DVFS (`8x Cortex-A55`)** | Working | 7 cores online (`bootcpu=1 cpus=7`), Exynos 850 ACPM DVFS scaling up to **2.0 GHz** (`cpufreq_gov=1`), ~2.45 GiB usable DRAM |
| **Storage (`APFS` Root + `HFS+J` `/var`)** | Working | Read-only APFS `system16` (`ufs_SYSTEM`), persistent RW `1 GiB` HFS+J `var16.hfs` (`ufs_SCIONVAR_data` + `var_sync`), Core-0 `RADIO`/`EFS` access |
| **Display, Backlight & Sleep/Wake** | Working | `720x1600` display (`fbscale=2`, `fb_flip=1`, `fb_ca_hz=120`), hardware brightness slider (`backlight=2 brightness_bridge=1`), panel sleep/wake (`panel_sleep=1`) |
| **GPU & Compositing (`Mali-G52 MP1`)** | Working | Bifrost v7 GPU (`mali=9`) + Panfrost/Mesa OpenGL ES + zero-copy `IOSurface` compositing across `SpringBoard`, apps, and WebKit |
| **Touchscreen & On-Screen Keyboard** | Working | Core-0 Himax `HX83112A` SPI1 multi-touch digitizer; full system iOS keyboard typing across all apps |
| **Hardware Buttons** | Working | Power/Lock + Volume Up/Down + chord (`a21s_mbox`); volume buttons control media and in-call audio gain |
| **Wi-Fi (`Maxwell S612`)** | Working | Exynos SCSC WLBT (`mx140` + `slsi_wlan`, `scsc_wlan=8`), 2.4/5 GHz scan, WPA2-PSK, `en0` DHCP, DNS, and full internet |
| **Cellular (LTE, Calls, VoLTE, SMS)** | Working | Shannon 318 (`cp=7`) LTE IPv4 (`en1` / `pdp_ip0`, `scion-celld`), 2G/3G CS & VoLTE calls (`pdp_ip1`, `telephonyd`, `volte_call`), SMS (`bd_shim`) |
| **Audio, Microphone & Call Routing** | Working | Exynos 850 ABOX (`abox=8`), `SMA1303` speaker amp (`sma1303=3`), earpiece receiver, built-in mic (`abox_mic=1`), live Speaker/Earpiece call toggle |
| **Battery, RTC, Thermal & Haptics** | Working | `S2MU106` fuel gauge (`s2mu106_fg=1`), `S2MPS18` PMIC RTC (`rtc_pmic=1`), Exynos 850 TMU (`tmu=2 tmu_enable=1`), haptic motor (`haptic=5`) |
| **Flashlight / Torch & Camera** | Working | `S2MU106` / `S2MPB03` rear LED torch (`torch=3`), A21s camera pipeline (`cam_a21s=1`), and Samsung `s5p-mfc` video codec |
| **USB Live Console (`DWC3`)** | Working | Exynos 850 DWC3 CDC-ACM live shell (`usb_gadget=5 usb_gadget_soc=exynos850`), live framebuffer screenshot capture, and file transfer |
| **IPA Sideloading (`IPA Installer`)** | Working | Preinstalled **IPA Installer** (`/redwood/Applications/IPAInstaller.app`) + `hakios-appinst` container/plugin/entitlement installer |
| **VPN & Network Extensions (`utun`)** | Working | XNU `utun` + `NECP` + `nehelper` / `nesessionmanager` / `neagent` / `pkd` Packet Tunnel VPN (verified live with `sing-box` `1.14.8` in-app install) |
| **SEP / Face ID / Touch ID / Passcode** | Broken | Exynos 850 has no Apple Secure Enclave (`AppleCredentialManager` returns `-5`); biometrics and SEP-backed passcode lock are unavailable |
| **App Store Encrypted Downloads** | Broken | No FairPlay / SEP hardware attestation for encrypted App Store binaries; sideload unencrypted `.ipa` / `.deb` apps via **IPA Installer** or `hakios-appinst` |
| **Bluetooth, Hardware GPS, Sensors & NFC** | Broken | SCSC Bluetooth (`BT=0`), hardware GNSS receiver (stub `gnssd` only), accelerometer/gyro/proximity/ALS IIO sensors, fingerprint, and NFC are not ported |

## TWRP / OrangeFox Flashable Installation

`make_flashable_zip.py` builds static `aarch64-linux-musl` TWRP / OrangeFox ZIP64 installers that stream images directly to pinned F2FS files and natively format `/data/ios/var16.hfs` (`1 GiB` HFS+J `/private/var`) on first install without requiring macOS `hdiutil`:

- **`a21s-ios16-twrp.zip`** — Full installer (`stage1.bin` + `a21s-ios16.bin` kernel/drivers/ramdisk with **IPA Installer** + `a21s-ios16-system.apfs` + `var16.template`).
- **`a21s-ios16-payload-twrp.zip`** — Fast Stage 1 + kernel + Exynos 850 drivers + `/redwood` ramdisk (**IPA Installer** & `hakios-appinst`) updater; preserves your existing `/data/ios/system16` and `/data/ios/var16.hfs` user data.
- **`a21s-ios16-uninstall-twrp.zip`** — Restores your backed-up stock Android `boot` partition and removes `/data/ios`.

Prebuilt Stage 1 + kernel/drivers/`/redwood` ramdisk (**IPA Installer** & `hakios-appinst`) and uninstaller TWRP packages (`a21s-ios16-payload-twrp.zip`, `a21s-ios16-uninstall-twrp.zip`) are published on [GitHub Releases](../../releases); the full `a21s-ios16-twrp.zip` (bundling the Apple APFS system image) is built locally with `python3 make_flashable_zip.py`.

### Prerequisites
1. **Samsung Galaxy A21s (`SM-A217F`)** with an unlocked bootloader and **TWRP** or **OrangeFox** recovery.
2. **~5.5 GB free on `/data`** (~9 GB free if flashing full `a21s-ios16-twrp.zip` from internal `/sdcard` rather than microSD / USB OTG).

### Flashing Steps
1. Boot into **TWRP** or **OrangeFox** recovery (hold **Volume Up + Power**) and ensure **Data** is mounted.
2. Tap **Install** and flash **`a21s-ios16-twrp.zip`** (for a fresh install) or **`a21s-ios16-payload-twrp.zip`** (to update Stage 1, kernel drivers, and the `/redwood` ramdisk while keeping `/data/ios/system16` and `/data/ios/var16.hfs`):
   - Your stock Android `boot` image is backed up once to `/data/ios/stock_boot.img`.
   - Stage 1 is embedded into `boot`.
   - `/data/ios/payload16`, `/data/ios/system16`, and `/data/ios/var16.hfs` (`1 GiB` HFS+J) are allocated/preserved and mapped in the 3-entry `A21SIOS1` boot tail.
3. Tap **Reboot -> System**. At the Stage 1 boot menu, press **Volume Up** to highlight **iOS**, then press **Volume Down** to boot.

## Boot Menu & Recovery Controls

| Action | Keys / Procedure |
| :--- | :--- |
| **Boot Android (default)** | Wait **8 seconds** at the Stage 1 menu, or highlight **Android** and press **Volume Down** |
| **Boot iOS 16.5** | Press **Volume Up** to highlight **iOS**, then press **Volume Down** |
| **Force reboot back to Android** | Hold **Power + Volume Down** for ~10 seconds |
| **Uninstall iOS & restore Android** | Flash **`a21s-ios16-uninstall-twrp.zip`** in TWRP / OrangeFox |

## Installing Apps & VPN Extensions (`IPA Installer` & `sing-box`)

- **IPA Installer** is preinstalled in `/redwood/Applications/IPAInstaller.app` and automatically registered on the Home Screen at boot via `/redwood/bin/hakios-appinst rescan`.
- Install unencrypted arm64 `.ipa` files from `/private/var/mobile/Media/Downloads` or HTTPS AltStore-style JSON catalogs directly inside **IPA Installer**, or from the USB console via:
  ```bash
  /redwood/bin/hakios-appinst install /path/to/package.ipa
  ```
- Apps declaring `com.apple.developer.networking.networkextension` (such as `sing-box`) automatically receive `com.apple.private.networkextension.configuration = "super"` during Mach-O XML + DER re-signing so tapping **Install Network Extension** inside the app succeeds natively without SEP.

## Building from Source & Packing TWRP ZIPs (macOS + Xcode)

Requires macOS with Xcode (`iphoneos` SDK), `zig`, `llvm`, `lld`, and `7zz` (`brew install llvm lld zig sevenzip python3`):

```bash
# 1. Build kernel + all Exynos 850 drivers + redwood ramdisk (with IPAInstaller.app) + system APFS
#    Input IPSW: iPhone10,3,iPhone10,6_16.5_20F66_Restore.ipsw
#    (SHA-256: c1091c401f67e3aa7cdfeb2cc19e6c79be3c957aae4e097a019e9ccea07d52f2)
./build_ios16_a21s.sh /path/to/iPhone10,3,iPhone10,6_16.5_20F66_Restore.ipsw

# 2. Pack full + payload-only + uninstall TWRP ZIPs into out/
python3 make_flashable_zip.py

#    (Or pack payload/drivers/ramdisk + uninstall TWRP ZIPs only:)
python3 make_flashable_zip.py --payload-only
```
