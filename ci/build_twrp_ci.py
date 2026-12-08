#!/usr/bin/env python3
"""Self-contained CI builder for Galaxy A21s iOS 16.5 (20F66) unified TWRP flashable from runtime Apple IPSW."""
import io
import os
import shutil
import struct
import subprocess
import tempfile
import time
import urllib.request
import zipfile
import zlib
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(ROOT, "out")
CI_DIR = os.path.join(ROOT, "ci")
PB_DIR = os.path.join(ROOT, "prebuilt")
MAX_GH_ASSET = 2147483647  # 2 GiB - 1 B

IPSW_URL = os.environ.get(
    "IOS16_IPSW_URL",
    "https://updates.cdn-apple.com/2023SpringFCS/fullrestores/032-85130/6AB0D10A-8AF9-4F6C-8CF5-A1B315CABE88/iPhone10,3,iPhone10,6_16.5_20F66_Restore.ipsw",
)
IPSW_SIZE = 6165698198

IPSW_TARGETS = {
    "Firmware/all_flash/DeviceTree.d22ap.im4p": "DeviceTree.d22ap.im4p",
    "096-03536-083.dmg": "cryptex-app.dmg",
    "096-04666-078.dmg": "cryptex-os.dmg",
    "096-04088-077.dmg": "rootfs.dmg",
}

DARWIN_JOBS = [
    "com.apple.notifyd", "com.apple.cfprefsd.xpc.daemon", "com.apple.cfprefsd.xpc.daemon.system",
    "com.apple.logd", "com.apple.syslogd", "com.apple.distnoted.xpc.daemon", "com.apple.diagnosticd",
    "com.apple.fseventsd", "com.apple.containermanagerd", "com.apple.containermanagerd.system",
    "com.apple.runningboardd", "com.apple.backboardd", "com.apple.mobile.usermanagerd",
    "com.apple.mobilegestalt.xpc", "com.apple.lsd", "com.apple.powerd", "com.apple.analyticsd",
    "com.apple.logd_helper", "com.apple.iconservices.iconservicesagent", "com.apple.pluginkit.pkd",
    "com.apple.SpringBoard", "com.apple.chronod", "com.apple.wifid",
]


def clone_or_copy(src: str, dst: str) -> None:
    if os.path.exists(dst):
        os.remove(dst)
    r = subprocess.run(["/bin/cp", "-c", src, dst], capture_output=True)
    if r.returncode != 0:
        shutil.copy2(src, dst)


def fetch_range(start: int, end: int) -> bytes:
    for attempt in range(6):
        try:
            req = urllib.request.Request(IPSW_URL, headers={"Range": f"bytes={start}-{end}", "User-Agent": "curl/8.4"})
            with urllib.request.urlopen(req, timeout=45) as r:
                data = r.read()
                if len(data) != end - start + 1:
                    raise IOError(f"Short read {len(data)} != {end - start + 1}")
                return data
        except Exception:
            if attempt == 5:
                raise
            time.sleep(1.5 * (attempt + 1))
    raise RuntimeError("unreachable")


class HTTPRangeFile(io.RawIOBase):
    def __init__(self, size: int):
        self.size = size
        self.pos = 0

    def seekable(self) -> bool:
        return True

    def readable(self) -> bool:
        return True

    def seek(self, offset: int, whence: int = 0) -> int:
        self.pos = offset if whence == 0 else (self.pos + offset if whence == 1 else self.size + offset)
        return self.pos

    def tell(self) -> int:
        return self.pos

    def readinto(self, b) -> int:
        if self.pos >= self.size:
            return 0
        end = min(self.size - 1, self.pos + len(b) - 1)
        data = fetch_range(self.pos, end)
        b[: len(data)] = data
        self.pos += len(data)
        return len(data)


def download_ipsw_members(dest_dir: str) -> None:
    os.makedirs(dest_dir, exist_ok=True)
    targets = {k: os.path.join(dest_dir, v) for k, v in IPSW_TARGETS.items()}
    with zipfile.ZipFile(io.BufferedReader(HTTPRangeFile(IPSW_SIZE), buffer_size=131072)) as zf:
        infos = {i.filename: i for i in zf.infolist() if i.filename in targets}

    for member_name, out_path in targets.items():
        info = infos[member_name]
        if os.path.isfile(out_path) and os.path.getsize(out_path) == info.file_size:
            print(f"[ipsw] Reusing cached {member_name} ({info.file_size:,} B)", flush=True)
            continue
        lh = fetch_range(info.header_offset, info.header_offset + 63)
        nlen, elen = struct.unpack_from("<HH", lh, 26)
        data_start = info.header_offset + 30 + nlen + elen
        data_end = data_start + info.compress_size - 1
        print(f"[ipsw] Fetching {member_name} ({info.compress_size/1e6:.1f} MB -> {info.file_size/1e6:.1f} MB)...", flush=True)
        chunk_sz = 8 * 1024 * 1024
        ranges = [(s, min(data_end, s + chunk_sz - 1)) for s in range(data_start, data_end + 1, chunk_sz)]
        tmp_out = out_path + ".part"
        if info.compress_type == 0:
            fd = os.open(tmp_out, os.O_CREAT | os.O_TRUNC | os.O_RDWR, 0o644)
            try:
                os.ftruncate(fd, info.file_size)

                def dl_write(rng):
                    s, e = rng
                    buf = fetch_range(s, e)
                    os.pwrite(fd, buf, s - data_start)

                with ThreadPoolExecutor(max_workers=12) as ex:
                    list(ex.map(dl_write, ranges))
            finally:
                os.close(fd)
        else:
            decomp = zlib.decompressobj(-15)
            with open(tmp_out, "wb") as f:
                for bstart in range(0, len(ranges), 12):
                    batch = ranges[bstart : bstart + 12]
                    with ThreadPoolExecutor(max_workers=12) as ex:
                        parts = list(ex.map(lambda r: fetch_range(r[0], r[1]), batch))
                    for p in parts:
                        f.write(decomp.decompress(p))
                f.write(decomp.flush())
        assert os.path.getsize(tmp_out) == info.file_size
        os.replace(tmp_out, out_path)


def main() -> None:
    os.makedirs(OUT_DIR, exist_ok=True)
    use_cache = os.environ.get("A21S_USE_CACHE") == "1" or os.environ.get("RUNNER_ENVIRONMENT") == "self-hosted"
    cache_dmgs = os.path.join(
        os.path.expanduser(os.environ.get("A21S_CACHE_DIR", "~/.cache/a21s-ci")),
        "ios16-20F66",
        "dmgs",
    )

    work = tempfile.mkdtemp(prefix="a21s-ios16-ci-")
    try:
        sysimg = os.path.join(work, "sysimage")
        tools_d = os.path.join(work, "tools")
        lzb_d = os.path.join(work, "xnu-deps", "build", "lzbitmap")
        ul = os.path.join(work, "userland")
        for d in (sysimg, tools_d, lzb_d, ul):
            os.makedirs(d, exist_ok=True)

        # 1. Stage unpack helpers and fetch (or reuse cached) 20F66 IPSW DMGs from Apple CDN
        for fn in ("unpack.sh", "select-system.py", "mkvarskel.py"):
            shutil.copy2(os.path.join(CI_DIR, fn), os.path.join(sysimg, fn))
        shutil.copy2(os.path.join(CI_DIR, "font_trim.py"), os.path.join(tools_d, "font_trim.py"))
        for fn in ("unzbm.c", "libzbitmap.c", "libzbitmap.h"):
            shutil.copy2(os.path.join(CI_DIR, "lzbitmap", fn), os.path.join(lzb_d, fn))

        if use_cache:
            download_ipsw_members(cache_dmgs)
            for local_fn in IPSW_TARGETS.values():
                clone_or_copy(os.path.join(cache_dmgs, local_fn), os.path.join(sysimg, local_fn))
        else:
            download_ipsw_members(sysimg)

        bin_shim = os.path.join(work, "bin")
        os.makedirs(bin_shim, exist_ok=True)
        sevenzz = ("/opt/homebrew/bin/7zz" if os.path.isfile("/opt/homebrew/bin/7zz") else None) or shutil.which("7zz") or shutil.which("7z")
        if not os.path.exists(os.path.join(bin_shim, "7z")):
            os.symlink(sevenzz, os.path.join(bin_shim, "7z"))
        dummy_ipsw = os.path.join(sysimg, "_ci.ipsw")
        open(dummy_ipsw, "wb").write(b"ok")
        env = os.environ.copy()
        env["PATH"] = f"{bin_shim}:/opt/homebrew/bin:/usr/local/bin:" + env.get("PATH", "")
        env["ANY_IPSW"] = "1"
        subprocess.run(["bash", "unpack.sh", dummy_ipsw], cwd=sysimg, env=env, check=True)
        for dmg in ("rootfs.dmg", "cryptex-os.dmg", "cryptex-app.dmg", "_ci.ipsw"):
            p = os.path.join(sysimg, dmg)
            if os.path.exists(p):
                os.remove(p)

        # 2. Build IPAInstaller.app + hakios-appinst from source
        ipa_out = os.path.join(work, "ipa_out")
        subprocess.run(["bash", os.path.join(ROOT, "ipa-installer", "build.sh"), ipa_out], env=env, check=True)
        ipa_ext = os.path.join(work, "ipa_ext")
        subprocess.run(["/usr/bin/unzip", "-q", os.path.join(ipa_out, "IPAInstaller.ipa"), "-d", ipa_ext], check=True)
        built_app = os.path.join(ipa_ext, "Payload", "Installer.app")
        built_appinst = os.path.join(ipa_out, "hakios-appinst")

        # 3. Assemble complete /redwood ramdisk (root.apfs) + boot payload (out/a21s-ios16.bin)
        rw_root = os.path.join(ul, "root")
        os.makedirs(rw_root, exist_ok=True)
        rw_tar = os.path.join(work, "rw.tar")
        subprocess.run(["zstd", "-f", "-dc", os.path.join(PB_DIR, "redwood-root.tar.zst"), "-o", rw_tar], env=env, check=True)
        subprocess.run(["tar", "-xf", rw_tar, "-C", rw_root], check=True)
        os.remove(rw_tar)

        shutil.copy2(built_appinst, os.path.join(rw_root, "bin", "hakios-appinst"))
        os.chmod(os.path.join(rw_root, "bin", "hakios-appinst"), 0o755)
        os.makedirs(os.path.join(rw_root, "Applications"), exist_ok=True)
        shutil.copytree(built_app, os.path.join(rw_root, "Applications", "IPAInstaller.app"))
        vskel_path = os.path.join(rw_root, "etc", "var.skel")
        assert os.path.isfile(vskel_path), "Missing patched etc/var.skel in redwood-root.tar.zst"
        vskel_txt = open(vskel_path, "r", encoding="utf-8").read()
        var_root = os.path.join(rw_root, "var")
        if os.path.isdir(var_root):
            for dp, _, fns in os.walk(var_root):
                for fn in sorted(fns):
                    rel = os.path.relpath(os.path.join(dp, fn), var_root).replace("\\", "/")
                    target = f"/private/var/{rel}"
                    if target not in vskel_txt:
                        owner = "501" if rel.startswith("mobile/") else "0"
                        vskel_txt = vskel_txt.rstrip("\n") + f"\nf\t644\t{owner}\t{owner}\t{target}\t/var/{rel}\n"
            assert len(vskel_txt.encode("utf-8")) < 15000, "etc/var.skel exceeds 16 KiB init buffer"
            open(vskel_path, "w", encoding="utf-8").write(vskel_txt)
        os.makedirs(os.path.join(rw_root, "xpc"), exist_ok=True)
        for xfn in ("extensions.plist", "extensions.plist.sig"):
            xsrc = os.path.join(sysimg, "rootfs", "System", "Library", "xpc", xfn)
            if os.path.isfile(xsrc):
                shutil.copy2(xsrc, os.path.join(rw_root, "xpc", xfn))

        env_jobs = env.copy()
        env_jobs["OSLOG"] = "com.apple.backboardd"
        os.makedirs(os.path.join(rw_root, "LaunchDaemons"), exist_ok=True)
        subprocess.run(
            ["python3", os.path.join(CI_DIR, "mkjobs.py"), "--rest", os.path.join(sysimg, "rootfs"), os.path.join(rw_root, "LaunchDaemons"), *DARWIN_JOBS],
            env=env_jobs, check=True,
        )
        assert len(os.listdir(os.path.join(rw_root, "LaunchDaemons"))) > 350, "LaunchDaemons generation incomplete"

        mkapfs = os.path.join(CI_DIR, "apfs", "mkapfs.py")
        root_apfs = os.path.join(ul, "root.apfs")
        subprocess.run(["python3", mkapfs, "-z", "--plain", "fw", "-o", root_apfs, f"redwood={rw_root}"], check=True)

        kern_raw = os.path.join(work, "hakios-kernel")
        subprocess.run(["zstd", "-f", "-dc", os.path.join(PB_DIR, "hakios-kernel.zst"), "-o", kern_raw], env=env, check=True)
        cmdline = (
            "recovery=0 poster_retry=2 devsh=1 bootcpu=1 cpus=7 ufs=2 ufs_write=1 var_hfs=ufs_SCIONVAR_data system_apfs=ufs_SYSTEM "
            "fbscale=2 fb_flip=1 fb_ca_hz=120 fb_rt=1 fb_threads=4 panel=1 panel_sleep=1 backlight=2 "
            "brightness_bridge=1 s2mu106_fg=1 rtc_pmic=1 torch=3 haptic=5 tmu=2 tmu_enable=1 cpufreq_gov=1 "
            "cpufreq_gov_log=60 usb_gadget=5 usb_gadget_soc=exynos850 usb_gadget_clk=1 sma1303=3 abox=8 "
            "abox_mic=1 abox_rmem=1 scsc_wlan=8 cp=7 cp_nv=2 cp_rfs=1 cp_if=1 mali=9 cam_a21s=1"
        )
        payload_out = os.path.join(OUT_DIR, "a21s-ios16.bin")
        subprocess.run([
            "python3", os.path.join(CI_DIR, "mkpayload.py"), "-o", payload_out,
            f"loader.efi={os.path.join(PB_DIR, 'loader.efi')}",
            f"kernel={kern_raw}",
            f"ramdisk={root_apfs}",
            "--cmdline", cmdline,
        ], check=True)
        os.remove(kern_raw)

        # 4. Assemble plain System APFS (compressed once by single-pass xz --arm64 < 2.0 GiB)
        shutil.copy2(os.path.join(CI_DIR, "mkhighrate.py"), os.path.join(ul, "mkhighrate.py"))
        stage0 = os.path.join(PB_DIR, "stage0")
        sys_apfs = os.path.join(OUT_DIR, "a21s-ios16-system.apfs")
        build_sys = f"""
set -euo pipefail
DARWIN="{sysimg}"
CACHE="$DARWIN/20F66__iPhone10,3_6"
cp -cR "$DARWIN/rootfs" sysroot 2>/dev/null || cp -R "$DARWIN/rootfs" sysroot
rm -rf sysroot/System/Library/LaunchDaemons sysroot/System/Library/NanoLaunchDaemons \
    sysroot/System/Library/LaunchAngels sysroot/System/Library/xpc/launchd.plist
ln -s /redwood/LaunchDaemons sysroot/System/Library/LaunchDaemons
mkdir -p sysroot/redwood sysroot/sbin sysroot/System/Volumes/Darwin
uuidgen | tr '[:upper:]' '[:lower:]' > sysroot/.scion-system-stamp
if [ -d sysroot/private/var/staged_system_apps ]; then
    mv sysroot/private/var/staged_system_apps/* sysroot/Applications/
    rm -rf sysroot/private/var
fi
mv sysroot/sbin/launchd sysroot/sbin/launchd.darwin
cp "{stage0}" sysroot/sbin/launchd
chmod 0755 sysroot/sbin/launchd
python3 mkhighrate.py sysroot

rm -rf sysroot/Applications/IPAInstaller.app
cp -aL "{built_app}" sysroot/Applications/IPAInstaller.app
echo "IPAInstaller.app" >> sysroot/Applications/.extra-apps

# Convert stock HEIC wallpaper assets to PNG data in-place (software ImageIO decode without AppleAVE)
# and remove crashing AegirPoster extension (requires absent AegirProxyApp / hardware Metal)
if [ -d sysroot/Library/Wallpaper ] && [ -x /usr/bin/sips ]; then
    while IFS= read -r -d '' hf; do
        /usr/bin/sips -s format png "$hf" --out "$hf.png" >/dev/null 2>&1 && mv -f "$hf.png" "$hf" || rm -f "$hf.png"
    done < <(find sysroot/Library/Wallpaper -type f \( -iname '*.heic' \) -print0)
fi
find sysroot/System/Library -type d -name '*AegirPoster*.appex' -prune -exec rm -rf {{}} + 2>/dev/null || true

mkdir -p sysroot/System/Library/Audio/Plug-Ins/HAL
ln -s /redwood/lib/HakiosAudio.driver sysroot/System/Library/Audio/Plug-Ins/HAL/HakiosAudio.driver
mkdir -p sysroot/System/Library/Extensions
ln -sfn /redwood/lib/HakiosMetal.bundle sysroot/System/Library/Extensions/HakiosMetal.bundle
ln -sfn /redwood/lib/HakiosMetal.icd sysroot/System/Library/Extensions/HakiosMetal.icd
ln -sfn /redwood/lib/HakiosMetal.clients sysroot/System/Library/Extensions/HakiosMetal.clients

mkdir -p sysroot/System/Cryptexes
if [ -d "$DARWIN/cryptex" ]; then cp -cR "$DARWIN/cryptex" sysroot/System/Cryptexes/OS 2>/dev/null || cp -R "$DARWIN/cryptex" sysroot/System/Cryptexes/OS; fi
if [ -d "$DARWIN/cryptex-app" ]; then cp -cR "$DARWIN/cryptex-app" sysroot/System/Cryptexes/App 2>/dev/null || cp -R "$DARWIN/cryptex-app" sysroot/System/Cryptexes/App; fi
D=sysroot/System/Cryptexes/OS/System/Library/Caches/com.apple.dyld
mkdir -p "$D"
for f in "$CACHE"/dyld_shared_cache_arm64*; do
    case "$f" in *.symbols) continue ;; esac
    ln -f "$f" "$D/"
done
python3 "{mkapfs}" \
    -o "{sys_apfs}" System=sysroot,manifest="$DARWIN/system.manifest"
rm -rf sysroot
"""
        subprocess.run(["bash", "-c", build_sys], cwd=ul, env=env, check=True)
        shutil.rmtree(sysimg, ignore_errors=True)

        # 5. Package fast raw-stored TWRP flashable + single outer .zip.xz (< 2.0 GiB) + uninstaller
        twrp_out = os.path.join(OUT_DIR, "a21s-ios16-twrp.zip")
        twrp_xz = twrp_out + ".xz"
        uninst_out = os.path.join(OUT_DIR, "a21s-ios16-uninstall-twrp.zip")
        no_outer_xz = os.environ.get("A21S_NO_OUTER_XZ") == "1"
        cmd_zip = [
            "python3", os.path.join(ROOT, "make_flashable_zip.py"),
            "--format", "raw",
            "--xz-preset", "5",
            "--xz-dict", "64MiB",
            "--xz-block-size", "256MiB",
            "--out", twrp_out,
            "--outer-xz-out", twrp_xz,
            "--uninstall-out", uninst_out,
        ]
        if not no_outer_xz:
            cmd_zip.append("--compress-outer-xz")
        subprocess.run(cmd_zip, env=env, check=True)
        for tmp_big in (sys_apfs, sys_apfs + ".xz", sys_apfs + ".zst", os.path.join(OUT_DIR, "a21s-ios16.bin.xz")):
            if os.path.exists(tmp_big):
                os.remove(tmp_big)
        if no_outer_xz:
            sz = os.path.getsize(twrp_out)
            print(f"BUILT RAW {twrp_out}: {sz:,} bytes ({sz / (1024**3):.3f} GiB)", flush=True)
        else:
            if os.environ.get("A21S_KEEP_RAW_ZIP") != "1" and os.path.exists(twrp_out):
                os.remove(twrp_out)
            sz = os.path.getsize(twrp_xz)
            print(f"BUILT {twrp_xz}: {sz:,} bytes ({sz / (1024**3):.3f} GiB)", flush=True)
            assert sz < MAX_GH_ASSET, f"{twrp_xz} ({sz:,} B) exceeds GitHub Release 2.0 GiB asset limit ({MAX_GH_ASSET:,} B)"
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
