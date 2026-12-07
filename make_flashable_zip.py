#!/usr/bin/env python3
"""Build TWRP / OrangeFox flashable ZIP64 packages for Galaxy A21s iOS 16.5 (20F66)."""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
OUT_DIR = os.path.join(ROOT, "out")
UPDATE_BIN_C = os.path.join(ROOT, "recovery", "update_binary.c")
VAR_TPL = os.path.join(ROOT, "recovery", "var16.template")
BOOT_SRC_DIR = os.path.join(ROOT, "recovered-a21s", "a21s", "boot")


def find_zig() -> str:
    zig = shutil.which("zig")
    if zig:
        return zig
    sys.exit("Error: 'zig' is required to compile the static aarch64 recovery binary (brew install zig).")


def build_stage1_bin() -> str:
    for candidate in (os.path.join(OUT_DIR, "stage1.bin"), os.path.join(BOOT_SRC_DIR, "stage1.bin")):
        if os.path.isfile(candidate):
            return candidate

    clang = shutil.which("clang") or "/opt/homebrew/opt/llvm/bin/clang"
    lld = shutil.which("ld.lld") or "/opt/homebrew/bin/ld.lld"
    objcopy = shutil.which("llvm-objcopy") or "/opt/homebrew/opt/llvm/bin/llvm-objcopy"
    efi_h = os.path.join(ROOT, "work", "xnuloader", "efi.h")
    dst_efi = os.path.join(ROOT, "recovered-a21s", "core", "xnuloader", "efi.h")
    if os.path.isfile(efi_h) and not os.path.isfile(dst_efi):
        os.makedirs(os.path.dirname(dst_efi), exist_ok=True)
        shutil.copy2(efi_h, dst_efi)
    if not os.path.isfile(dst_efi):
        sys.exit("Error: Missing efi.h to compile stage1.bin (build sources first or place stage1.bin in out/).")

    subprocess.run(
        ["make", "-C", BOOT_SRC_DIR, f"CC={clang}", f"LD={lld}", f"OBJCOPY={objcopy}", "DEFAULT_ENTRY=0"],
        check=True,
    )
    return os.path.join(BOOT_SRC_DIR, "stage1.bin")


def compile_update_binary(zig: str, out_path: str, uninstall: bool = False) -> None:
    cmd = [zig, "cc", "-target", "aarch64-linux-musl", "-static", "-Os", "-Wall", "-Wextra", "-DIOS_GENERATION=16"]
    if uninstall:
        cmd.append("-DUNINSTALL_ONLY")
    cmd.extend([UPDATE_BIN_C, "-o", out_path])
    subprocess.run(cmd, check=True)


def write_zip(zip_path: str, update_bin_path: str, files: list[tuple[str, str]]) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(zip_path)), exist_ok=True)
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_STORED, allowZip64=True) as zf:
        info = zipfile.ZipInfo("META-INF/com/google/android/update-binary")
        info.external_attr = 0o755 << 16
        with open(update_bin_path, "rb") as f:
            zf.writestr(info, f.read())
        zf.writestr(
            "META-INF/com/google/android/updater-script",
            b"# Handled natively by static aarch64 update-binary\n",
        )
        for arcname, src in files:
            print(f"  packing {arcname} ({os.path.getsize(src)} bytes)...")
            zf.write(src, arcname=arcname, compress_type=zipfile.ZIP_STORED)


def main() -> None:
    ap = argparse.ArgumentParser(description="Build TWRP / OrangeFox flashable ZIPs for Galaxy A21s iOS 16.5")
    ap.add_argument("--payload", default=os.path.join(OUT_DIR, "a21s-ios16.bin"))
    ap.add_argument("--system", default=os.path.join(OUT_DIR, "a21s-ios16-system.apfs"))
    ap.add_argument("--out", default=os.path.join(OUT_DIR, "a21s-ios16-twrp.zip"))
    ap.add_argument("--payload-out", default=os.path.join(OUT_DIR, "a21s-ios16-payload-twrp.zip"))
    ap.add_argument("--uninstall-out", default=os.path.join(OUT_DIR, "a21s-ios16-uninstall-twrp.zip"))
    ap.add_argument("--payload-only", action="store_true", help="Build only payload/drivers/ramdisk + uninstall ZIPs")
    args = ap.parse_args()

    zig = find_zig()
    stage1_bin = build_stage1_bin()
    if not os.path.isfile(args.payload):
        sys.exit(f"Error: Missing payload {args.payload}")
    if not os.path.isfile(VAR_TPL):
        sys.exit(f"Error: Missing {VAR_TPL}")

    with tempfile.TemporaryDirectory() as tmp:
        inst_bin = os.path.join(tmp, "update-binary-install")
        uninst_bin = os.path.join(tmp, "update-binary-uninstall")
        compile_update_binary(zig, inst_bin, uninstall=False)
        compile_update_binary(zig, uninst_bin, uninstall=True)

        print(f"Building {args.payload_out}...")
        write_zip(
            args.payload_out,
            inst_bin,
            [("stage1.bin", stage1_bin), ("a21s-ios16.bin", args.payload), ("var16.template", VAR_TPL)],
        )

        if not args.payload_only:
            if not os.path.isfile(args.system):
                sys.exit(f"Error: Missing system image {args.system} (run ./build_ios16_a21s.sh <IPSW> or pass --payload-only)")
            print(f"Building {args.out}...")
            write_zip(
                args.out,
                inst_bin,
                [
                    ("stage1.bin", stage1_bin),
                    ("a21s-ios16.bin", args.payload),
                    ("a21s-ios16-system.apfs", args.system),
                    ("var16.template", VAR_TPL),
                ],
            )

        print(f"Building {args.uninstall_out}...")
        write_zip(args.uninstall_out, uninst_bin, [])
    print("Done.")


if __name__ == "__main__":
    main()
