#!/usr/bin/env python3
"""Self-contained CI builder for Galaxy A21s iOS 27 (24A446) unified TWRP flashable from runtime Apple IPSW."""
import hashlib
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(ROOT, "out")
PB_DIR = os.path.join(ROOT, "prebuilt")
MAX_GH_ASSET = 2147483647  # 2 GiB - 1 B


def clone_or_copy(src: str, dst: str) -> None:
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if os.path.exists(dst):
        os.remove(dst)
    r = subprocess.run(["/bin/cp", "-c", src, dst], capture_output=True)
    if r.returncode != 0:
        shutil.copy2(src, dst)


def clone_tree_files(src_dir: str, dst_dir: str) -> None:
    os.makedirs(dst_dir, exist_ok=True)
    for fn in os.listdir(src_dir):
        sp = os.path.join(src_dir, fn)
        if os.path.isfile(sp):
            clone_or_copy(sp, os.path.join(dst_dir, fn))


def hfsx_volume_bytes(img_path: str) -> int:
    with open(img_path, "rb") as f:
        f.seek(1024)
        vh = f.read(512)
    assert vh[:2] in (b"HX", b"H+"), f"Unexpected HFSX magic {vh[:2]!r}"
    blk_size, total_blks = struct.unpack_from(">II", vh, 40)
    return blk_size * total_blks


def zero_hfsx_unallocated_blocks(img_path: str) -> None:
    """Zero unallocated 4 KiB blocks in HFSX image using Volume Header allocationFile extents."""
    with open(img_path, "r+b") as f:
        f.seek(1024)
        vh = f.read(512)
        if vh[:2] not in (b"HX", b"H+"):
            return
        blk_size, total_blks = struct.unpack_from(">II", vh, 40)
        alloc_logical_sz = struct.unpack_from(">Q", vh, 112)[0]
        bitmap = bytearray()
        for i in range(8):
            sb, bc = struct.unpack_from(">II", vh, 128 + i * 8)
            if bc == 0:
                break
            f.seek(sb * blk_size)
            bitmap.extend(f.read(bc * blk_size))
        bitmap = bitmap[:alloc_logical_sz]
        zero_chunk = b"\x00" * blk_size
        freed = 0
        run_start = None
        run_len = 0
        for b_idx in range(total_blks):
            byte_i = b_idx >> 3
            if byte_i >= len(bitmap):
                break
            used = (bitmap[byte_i] >> (7 - (b_idx & 7))) & 1
            if not used:
                if run_start is None:
                    run_start = b_idx
                    run_len = 1
                else:
                    run_len += 1
            else:
                if run_start is not None:
                    f.seek(run_start * blk_size)
                    f.write(zero_chunk * run_len)
                    freed += run_len
                    run_start = None
        if run_start is not None:
            f.seek(run_start * blk_size)
            f.write(zero_chunk * run_len)
            freed += run_len
        print(f"[hfsx-zero] Zeroed {freed:,} unallocated blocks ({freed * blk_size / (1024**2):.1f} MiB)", flush=True)


def unpack_tar_zst(zst_path: str, dest_dir: str, env: dict) -> None:
    os.makedirs(dest_dir, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tar_tmp = tf.name
    try:
        subprocess.run(["zstd", "-f", "-dc", zst_path, "-o", tar_tmp], env=env, check=True)
        subprocess.run(["tar", "-xf", tar_tmp, "-C", dest_dir], check=True)
    finally:
        if os.path.exists(tar_tmp):
            os.remove(tar_tmp)


def inject_a21s_launchd_jobs(mnt: str) -> None:
    """Enable audiomxd and install Exynos 850 telephony, cellular, devsh, and lasttime launchd jobs."""
    lp_path = os.path.join(mnt, "System", "Library", "xpc", "launchd.plist")
    dis_path = os.path.join(mnt, "System", "Library", "xpc", "launchd-disabled.plist")
    ov_path = os.path.join(mnt, "private", "var", "db", "com.apple.xpc.launchd", "disabled.plist")

    raw_lp = open(lp_path, "rb").read()
    lp = plistlib.loads(raw_lp)
    jobs = lp.setdefault("LaunchDaemons", {})

    if os.path.isfile(dis_path):
        raw_dis = open(dis_path, "rb").read()
        dis = plistlib.loads(raw_dis)
        changed_dis = False
        for en_key, err_log in (
            ("/System/Library/LaunchDaemons/com.apple.audiomxd.plist", "/private/var/local/oslog/audiomxd.err"),
            ("/System/Library/LaunchDaemons/com.apple.imagent.plist", None),
        ):
            if en_key in dis and en_key not in jobs:
                j = dis.pop(en_key)
                if err_log:
                    j["StandardErrorPath"] = err_log
                    j["StandardOutPath"] = err_log.replace(".err", ".out")
                jobs[en_key] = j
                changed_dis = True
        if changed_dis:
            fmt_dis = plistlib.FMT_BINARY if raw_dis[:6] == b"bplist" else plistlib.FMT_XML
            with open(dis_path, "wb") as f:
                f.write(plistlib.dumps(dis, fmt=fmt_dis))

    if os.path.isfile(ov_path):
        raw_ov = open(ov_path, "rb").read()
        ov = plistlib.loads(raw_ov)
        changed_ov = False
        for lbl in ("com.apple.audiomxd", "com.apple.imagent"):
            if ov.pop(lbl, None) is not None:
                changed_ov = True
        if changed_ov:
            fmt_ov = plistlib.FMT_BINARY if raw_ov[:6] == b"bplist" else plistlib.FMT_XML
            with open(ov_path, "wb") as f:
                f.write(plistlib.dumps(ov, fmt=fmt_ov))

    custom_jobs = {
        "/System/Library/LaunchDaemons/com.hakios.telephonyd.plist": {
            "KeepAlive": True,
            "Label": "com.hakios.telephonyd",
            "MachServices": {
                "com.apple.commcenter.coretelephony.xpc": True,
                "com.apple.commcenter.xpc": True,
            },
            "ProgramArguments": ["/usr/local/bin/telephonyd"],
            "RunAtLoad": True,
            "StandardErrorPath": "/private/var/local/telephonyd.log",
            "UserName": "root",
        },
        "/System/Library/LaunchDaemons/com.scion.celld.plist": {
            "KeepAlive": {"SuccessfulExit": False},
            "Label": "com.scion.celld",
            "LimitLoadToSessionType": "System",
            "ProcessType": "Background",
            "ProgramArguments": ["/usr/local/bin/scion-celld"],
            "RunAtLoad": True,
            "StandardErrorPath": "/private/var/log/scion-celld.log",
            "StandardOutPath": "/private/var/log/scion-celld.log",
            "UserName": "root",
        },
        "/System/Library/LaunchDaemons/com.scion.devsh.plist": {
            "KeepAlive": True,
            "Label": "com.scion.devsh",
            "ProgramArguments": ["/usr/local/bin/scion-devshd"],
            "RunAtLoad": True,
            "StandardErrorPath": "/private/var/log/scion-devsh.log",
            "StandardOutPath": "/private/var/log/scion-devsh.log",
        },
        "/System/Library/LaunchDaemons/com.scion.lasttime.plist": {
            "KeepAlive": {"PathState": {"/private/var/jb/.prepared": True}},
            "Label": "com.scion.lasttime",
            "LimitLoadToSessionType": "System",
            "ProcessType": "Background",
            "ProgramArguments": ["/var/jb/bin/bash", "/usr/local/libexec/scion-lasttime.sh"],
            "UserName": "root",
        },
    }
    ld_dir = os.path.join(mnt, "System", "Library", "LaunchDaemons")
    os.makedirs(ld_dir, exist_ok=True)
    for k, spec in custom_jobs.items():
        jobs[k] = spec
        with open(os.path.join(ld_dir, os.path.basename(k)), "wb") as f:
            f.write(plistlib.dumps(spec, fmt=plistlib.FMT_XML))

    fmt_lp = plistlib.FMT_BINARY if raw_lp[:6] == b"bplist" else plistlib.FMT_XML
    new_lp = plistlib.dumps(lp, fmt=fmt_lp)
    with open(lp_path, "r+b") as f:
        f.seek(0)
        f.write(new_lp)
        f.truncate()


def dyld_cache_key() -> str:
    h = hashlib.sha256()
    for p in (
        os.path.join(ROOT, "cache-pipeline-a21s.sh"),
        os.path.join(ROOT, "work", "tools", "ios27", "s9", "patches-24A446.txt"),
    ):
        if os.path.isfile(p):
            h.update(open(p, "rb").read())
    return h.hexdigest()[:16]


def main() -> None:
    os.makedirs(OUT_DIR, exist_ok=True)
    env = os.environ.copy()
    env["PATH"] = os.path.join(ROOT, "norootsbin") + ":" + os.path.dirname(sys.executable) + ":/opt/homebrew/bin:/usr/local/bin:" + env.get("PATH", "")
    env["PYTHONPATH"] = os.path.join(ROOT, "norootpy")
    env["PY"] = sys.executable

    use_cache = os.environ.get("A21S_USE_CACHE") == "1" or os.environ.get("RUNNER_ENVIRONMENT") == "self-hosted"
    cache_base = os.path.join(
        os.path.expanduser(os.environ.get("A21S_CACHE_DIR", "~/.cache/a21s-ci")),
        "ios27-24A446",
    )
    cache_inputs = os.path.join(cache_base, "inputs")

    # 1. Unpack prebuilt kernel payload, iOS 27 root builder scripts, and Exynos 850 userland overlay
    payload_bin = os.path.join(OUT_DIR, "payload-ios27.bin")
    subprocess.run(["zstd", "-f", "-dc", os.path.join(PB_DIR, "payload-ios27.bin.zst"), "-o", payload_bin], env=env, check=True)
    unpack_tar_zst(os.path.join(PB_DIR, "ios27-root-builder.tar.zst"), ROOT, env)
    oracle_sh = os.path.join(ROOT, "work", "tools", "ios27", "fullroot", "pipeline", "cache", "aot", "make-oracle.sh")
    if os.path.isfile(oracle_sh):
        otxt = open(oracle_sh).read()
        otxt = otxt.replace(
            "OD=$(xcrun --find llvm-objdump); CC=$(xcrun --find clang)",
            "OD=$( [ -x /opt/homebrew/opt/llvm/bin/llvm-objdump ] && echo /opt/homebrew/opt/llvm/bin/llvm-objdump || xcrun --find llvm-objdump ); CC=$(xcrun --find clang)",
        )
        open(oracle_sh, "w").write(otxt)

    overlay_dir = tempfile.mkdtemp(prefix="ov27-ci-")
    ipa_out = tempfile.mkdtemp(prefix="ipa27-ci-")
    try:
        unpack_tar_zst(os.path.join(PB_DIR, "ios27-overlay.tar.zst"), overlay_dir, env)

        # Compile IPAInstaller.app + hakios-appinst fresh from source
        subprocess.run(["bash", os.path.join(ROOT, "ipa-installer", "build.sh"), ipa_out], env=env, check=True)
        ipa_ext = os.path.join(ipa_out, "ext")
        subprocess.run(["/usr/bin/unzip", "-q", os.path.join(ipa_out, "IPAInstaller.ipa"), "-d", ipa_ext], check=True)
        shutil.copy2(os.path.join(ipa_out, "hakios-appinst"), os.path.join(overlay_dir, "usr", "local", "bin", "hakios-appinst"))
        os.chmod(os.path.join(overlay_dir, "usr", "local", "bin", "hakios-appinst"), 0o755)
        subprocess.run([
            sys.executable, "-I",
            os.path.join(ROOT, "work", "tools", "ios27", "fullroot", "pipeline", "root", "macho-rewrite.py"),
            os.path.join(ROOT, "work", "tools", "ios27", "a64e", "a64e-rewrite.py"),
            overlay_dir,
        ], env=env, check=True)

        # 2. Fetch (or reuse cached) Apple 24A446 IPSW DMGs + run prepare-root-inputs.sh & Cortex-A55 dyld cache pipeline
        in_dir = os.path.join(ROOT, "inputs")
        req_dmgs = ("os.dmg", "systemos.dmg", "appos.dmg")
        if use_cache and all(os.path.isfile(os.path.join(cache_inputs, d)) for d in req_dmgs):
            if not all(os.path.isfile(os.path.join(in_dir, d)) for d in req_dmgs):
                print(f"[cache] Reusing cached 24A446 DMGs from {cache_inputs}", flush=True)
                clone_tree_files(cache_inputs, in_dir)
        elif not (use_cache and all(os.path.isfile(os.path.join(in_dir, d)) for d in req_dmgs)):
            subprocess.run([sys.executable, os.path.join(ROOT, "fetch_stream_inputs.py")], cwd=ROOT, env=env, check=True)
            if use_cache:
                print(f"[cache] Saving 24A446 DMGs to {cache_inputs}", flush=True)
                clone_tree_files(in_dir, cache_inputs)

        sysmnt = tempfile.mkdtemp(prefix="sys27-ci-")
        att_res = subprocess.run(
            ["hdiutil", "attach", "-readonly", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage", "-mountpoint", sysmnt, os.path.join(in_dir, "systemos.dmg")],
            check=True, text=True, capture_output=True,
        )
        sys_dev = next((ln.split()[0] for ln in att_res.stdout.splitlines() if ln.startswith("/dev/disk")), sysmnt)
        try:
            stock_cache = os.path.join(sysmnt, "System", "Library", "Caches", "com.apple.dyld")
            cache_out = os.path.join(ROOT, "work", "tools", "ios27", "fullroot", "work", "cache")
            env_prep = env.copy()
            env_prep["PACKAGE_MANAGER"] = "sileo"
            subprocess.run(
                ["bash", os.path.join(ROOT, "work", "tools", "ios27", "s9", "prepare-root-inputs.sh"), stock_cache, overlay_dir],
                cwd=ROOT, env=env_prep, check=True,
            )

            ckey = dyld_cache_key()
            cache_dyld = os.path.join(cache_base, f"dyld-cache-{ckey}")
            if use_cache and os.path.isfile(os.path.join(cache_dyld, "DONE")) and os.path.isfile(os.path.join(cache_dyld, "c", "dyld_shared_cache_arm64e")):
                print(f"[cache] Reusing rewritten Cortex-A55 dyld shared cache ({cache_dyld})", flush=True)
                shutil.rmtree(cache_out, ignore_errors=True)
                clone_tree_files(os.path.join(cache_dyld, "c"), os.path.join(cache_out, "c"))
                clone_or_copy(os.path.join(cache_dyld, "DONE"), os.path.join(cache_out, "DONE"))
            else:
                subprocess.run(
                    ["bash", os.path.join(ROOT, "cache-pipeline-a21s.sh"), stock_cache, cache_out],
                    cwd=ROOT, env=env, check=True,
                )
                if use_cache and os.path.isfile(os.path.join(cache_out, "DONE")):
                    print(f"[cache] Saving rewritten Cortex-A55 dyld shared cache to {cache_dyld}", flush=True)
                    clone_tree_files(os.path.join(cache_out, "c"), os.path.join(cache_dyld, "c"))
                    clone_or_copy(os.path.join(cache_out, "DONE"), os.path.join(cache_dyld, "DONE"))
        finally:
            subprocess.run(["hdiutil", "detach", sys_dev], check=False, capture_output=True)
            subprocess.run(["hdiutil", "detach", "-force", sysmnt], check=False, capture_output=True)
            shutil.rmtree(sysmnt, ignore_errors=True)

        # 3. Build slimmed 11 GiB HFSX root image (keep assets plain for outer xz --arm64 deduplication)
        env_slim = env.copy()
        env_slim["SIZE_GB"] = "11"
        env_slim["PLAIN_ASSETS"] = "1"
        root_img = os.path.join(OUT_DIR, "root-slim.img")
        subprocess.run(["bash", os.path.join(ROOT, "build_root_slim_a21s.sh"), root_img], cwd=ROOT, env=env_slim, check=True)
        if not use_cache:
            # Free ~18 GB of intermediate DMGs and dyld cache on ephemeral GitHub-hosted runners
            shutil.rmtree(in_dir, ignore_errors=True)
        shutil.rmtree(os.path.join(ROOT, "work", "tools", "ios27", "fullroot", "work", "cache"), ignore_errors=True)

        # 4. Enable Metal Liquid Glass (80-metal-ca.sh), SCSC wifid, telephony/audio/celld jobs, and IPAInstaller.app
        vol_bytes = hfsx_volume_bytes(root_img)
        mnt = tempfile.mkdtemp(prefix="mnt27-ci-")
        os.truncate(root_img, vol_bytes)
        subprocess.run(["hdiutil", "attach", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage", "-mountpoint", mnt, root_img], check=True)
        try:
            env_mtl = env.copy()
            env_mtl["ENABLE_METAL_CA"] = "1"
            env_mtl["METAL_CA_FILES"] = os.path.join(ROOT, "work", "tools", "ios27", "fullroot", "private", "metal-ca-files")
            subprocess.run(
                ["bash", os.path.join(ROOT, "work", "tools", "ios27", "fullroot", "steps.d", "80-metal-ca.sh"), mnt],
                env=env_mtl, check=True,
            )
            env_wifi = env.copy()
            env_wifi["WIFI_WIFID"] = "1"
            subprocess.run(
                ["bash", os.path.join(ROOT, "work", "tools", "ios27", "wifi", "62-wifid-loadable.sh"), mnt],
                env=env_wifi, check=True,
            )
            inject_a21s_launchd_jobs(mnt)

            dst_app = os.path.join(mnt, "Applications", "IPAInstaller.app")
            shutil.rmtree(dst_app, ignore_errors=True)
            shutil.copytree(os.path.join(ipa_ext, "Payload", "Installer.app"), dst_app)
            for dp, _, fns in os.walk(os.path.join(mnt, "private", "var")):
                for fn in fns:
                    if fn.endswith(".csstore"):
                        os.remove(os.path.join(dp, fn))
            subprocess.run(["sync"], check=True)
        finally:
            subprocess.run(["hdiutil", "detach", mnt], check=False)
            shutil.rmtree(mnt, ignore_errors=True)
    finally:
        shutil.rmtree(overlay_dir, ignore_errors=True)
        shutil.rmtree(ipa_out, ignore_errors=True)

    subprocess.run([
        sys.executable, os.path.join(ROOT, "fix_hfsx_owners.py"),
        root_img, os.path.join(ROOT, "hfsx-extra-rules.txt"), os.path.join(OUT_DIR, "hfsx-compressed.list"),
    ], env=env, check=True)
    vatt = subprocess.run(
        ["hdiutil", "attach", "-nomount", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage", root_img],
        check=True, text=True, capture_output=True,
    )
    vdev = next(ln.split()[0] for ln in vatt.stdout.splitlines() if ln.startswith("/dev/disk"))
    rdev = "/dev/r" + vdev[len("/dev/"):]
    try:
        subprocess.run(["/sbin/fsck_hfs", "-y", "-f", rdev], check=False, capture_output=True)
        subprocess.run(["/sbin/fsck_hfs", "-n", "-f", rdev], check=True)
    finally:
        subprocess.run(["hdiutil", "detach", "-force", vdev], check=False, capture_output=True)
    zero_hfsx_unallocated_blocks(root_img)
    with open(root_img, "r+b") as f:
        f.truncate(vol_bytes + 8 * 1048576)

    # 5. Package fast raw-stored TWRP flashable + single outer .zip.xz (< 2.0 GiB) + uninstaller
    xz_img = os.path.join(OUT_DIR, "root-slim.img.xz")
    for _tp in (xz_img, os.path.join(OUT_DIR, "payload-ios27.bin.xz")):
        if os.path.exists(_tp):
            os.remove(_tp)
    twrp_zip = os.path.join(OUT_DIR, "a21s-ios27-twrp.zip")
    twrp_xz = twrp_zip + ".xz"
    uninst_zip = os.path.join(OUT_DIR, "a21s-ios27-uninstall-twrp.zip")
    subprocess.run([
        sys.executable, os.path.join(ROOT, "make_flashable_zip.py"),
        "--format", "raw",
        "--compress-outer-xz",
        "--xz-preset", "2",
        "--xz-dict", "64MiB",
        "--xz-block-size", "128MiB",
        "--system", root_img,
        "--out", twrp_zip,
        "--outer-xz-out", twrp_xz,
        "--uninstall-out", uninst_zip,
    ], env=env, check=True)
    if not use_cache and os.path.exists(root_img):
        os.remove(root_img)
    if os.environ.get("A21S_KEEP_RAW_ZIP") != "1" and os.path.exists(twrp_zip):
        os.remove(twrp_zip)

    sz = os.path.getsize(twrp_xz)
    print(f"BUILT {twrp_xz}: {sz:,} bytes ({sz / (1024**3):.3f} GiB)", flush=True)
    assert sz < MAX_GH_ASSET, f"{twrp_xz} ({sz:,} B) exceeds GitHub Release 2.0 GiB asset limit ({MAX_GH_ASSET:,} B)"


if __name__ == "__main__":
    main()
