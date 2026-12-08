#!/usr/bin/env python3
"""Build a single unified TWRP / OrangeFox flashable ZIP64 package (kernel + drivers + system) for Galaxy A21s iOS 16.5 (20F66)."""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
OUT_DIR = os.path.join(ROOT, "out")
REC_DIR = os.path.join(ROOT, "recovery")
ZLIB_DIR = os.path.join(REC_DIR, "zlib")
UPDATE_BIN_C = os.path.join(REC_DIR, "update_binary.c")
ZSTD_DEC_C = os.path.join(REC_DIR, "zstddeclib.c")
XZ_DEC_C = os.path.join(REC_DIR, "xzdeclib.c")
VAR_TPL = os.path.join(ROOT, "recovery", "var16.template")
BOOT_SRC_DIR = os.path.join(ROOT, "recovered-a21s", "a21s", "boot")


def find_tool(name: str, brew_pkg: str) -> str:
    found = shutil.which(name) or (f"/opt/homebrew/bin/{name}" if os.path.isfile(f"/opt/homebrew/bin/{name}") else None)
    if found:
        return found
    sys.exit(f"Error: '{name}' is required (brew install {brew_pkg}).")


def stage1_sources_newest_mtime() -> float:
    newest = 0.0
    for dp, _, fns in os.walk(BOOT_SRC_DIR):
        for fn in fns:
            if fn.endswith((".c", ".h", ".S", ".ld")) or fn == "Makefile":
                newest = max(newest, os.path.getmtime(os.path.join(dp, fn)))
    return newest


def build_stage1_bin() -> str:
    out_s1 = os.path.join(OUT_DIR, "stage1.bin")
    if os.path.isfile(out_s1) and os.path.getmtime(out_s1) >= stage1_sources_newest_mtime():
        return out_s1

    clang = "/opt/homebrew/opt/llvm/bin/clang" if os.path.isfile("/opt/homebrew/opt/llvm/bin/clang") else shutil.which("clang")
    lld = shutil.which("ld.lld") or "/opt/homebrew/bin/ld.lld" or "/opt/homebrew/opt/llvm/bin/ld.lld"
    objcopy = shutil.which("llvm-objcopy") or "/opt/homebrew/opt/llvm/bin/llvm-objcopy"
    dst_efi = os.path.join(ROOT, "recovered-a21s", "core", "xnuloader", "efi.h")
    for efi_h in (os.path.join(ROOT, "ci", "efi.h"), os.path.join(ROOT, "work", "xnuloader", "efi.h")):
        if os.path.isfile(efi_h) and not os.path.isfile(dst_efi):
            os.makedirs(os.path.dirname(dst_efi), exist_ok=True)
            shutil.copy2(efi_h, dst_efi)
            break
    if not os.path.isfile(dst_efi):
        sys.exit("Error: Missing efi.h to compile stage1.bin.")

    subprocess.run(
        ["make", "-C", BOOT_SRC_DIR, "clean", "all", f"CC={clang}", f"LD={lld}", f"OBJCOPY={objcopy}", "DEFAULT_ENTRY=0"],
        check=True,
    )
    os.makedirs(OUT_DIR, exist_ok=True)
    shutil.copy2(os.path.join(BOOT_SRC_DIR, "stage1.bin"), out_s1)
    return out_s1


def compile_update_binary(zig: str, out_path: str, tmp_dir: str, uninstall: bool = False) -> None:
    if uninstall:
        subprocess.run(
            [zig, "cc", "-target", "aarch64-linux-musl", "-static", "-Os", "-Wall", "-Wextra",
             "-DIOS_GENERATION=16", "-DUNINSTALL_ONLY", UPDATE_BIN_C, "-o", out_path],
            check=True,
        )
        return

    zstd_obj = os.path.join(tmp_dir, "zstddeclib.o")
    xz_obj = os.path.join(tmp_dir, "xzdeclib.o")
    subprocess.run([zig, "cc", "-target", "aarch64-linux-musl", "-O2", "-c", ZSTD_DEC_C, "-o", zstd_obj], check=True)
    subprocess.run([zig, "cc", "-target", "aarch64-linux-musl", "-O2", f"-I{REC_DIR}", "-c", XZ_DEC_C, "-o", xz_obj], check=True)
    zlib_objs = []
    for zfn in ("inflate.c", "inftrees.c", "inffast.c", "adler32.c", "zutil.c", "zcrc32.c"):
        zobj = os.path.join(tmp_dir, zfn + ".o")
        subprocess.run(
            [zig, "cc", "-target", "aarch64-linux-musl", "-O2", "-DZ_PREFIX", f"-I{ZLIB_DIR}",
             "-c", os.path.join(ZLIB_DIR, zfn), "-o", zobj],
            check=True,
        )
        zlib_objs.append(zobj)
    subprocess.run(
        [zig, "cc", "-target", "aarch64-linux-musl", "-static", "-Os", "-Wall", "-Wextra",
         f"-I{REC_DIR}", "-DIOS_GENERATION=16", UPDATE_BIN_C, zstd_obj, xz_obj, *zlib_objs, "-o", out_path],
        check=True,
    )


def compress_file_xz(xz_bin: str, src_path: str, xz_path: str, preset: str, dict_size: str = "32MiB", block_size: str = "64MiB") -> str:
    if os.path.isfile(xz_path) and (not os.path.isfile(src_path) or os.path.getmtime(xz_path) + 2.0 >= os.path.getmtime(src_path)):
        return xz_path
    os.makedirs(os.path.dirname(os.path.abspath(xz_path)), exist_ok=True)
    print(f"Compressing {src_path} -> {xz_path} (xz -T0 --arm64 preset={preset},dict={dict_size})...", flush=True)
    subprocess.run(
        [
            xz_bin, "-f", "-k", "-T0", f"--block-size={block_size}", "--check=crc32",
            "--arm64", f"--lzma2=preset={preset},dict={dict_size}",
            src_path,
        ],
        check=True,
    )
    gen_xz = src_path + ".xz"
    if os.path.abspath(gen_xz) != os.path.abspath(xz_path):
        os.replace(gen_xz, xz_path)
    return xz_path


def compress_system_zst(zstd_bin: str, system_path: str, zst_path: str, level: int) -> str:
    if os.path.isfile(zst_path) and (not os.path.isfile(system_path) or os.path.getmtime(zst_path) + 2.0 >= os.path.getmtime(system_path)):
        return zst_path
    os.makedirs(os.path.dirname(os.path.abspath(zst_path)), exist_ok=True)
    print(f"Compressing {system_path} -> {zst_path} (zstd -{level} --long=28)...", flush=True)
    subprocess.run(
        [zstd_bin, "-f", "-C", "-T0", f"-{level}", "--long=28", system_path, "-o", zst_path],
        check=True,
    )
    return zst_path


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
            sz = os.path.getsize(src)
            print(f"  packing {arcname} ({sz:,} bytes)...", flush=True)
            zi = zipfile.ZipInfo.from_file(src, arcname=arcname)
            zi.compress_type = zipfile.ZIP_STORED
            with open(src, "rb") as fsrc, zf.open(zi, "w", force_zip64=(sz >= (1 << 31))) as fdst:
                shutil.copyfileobj(fsrc, fdst, 16 * 1024 * 1024)


def main() -> None:
    ap = argparse.ArgumentParser(description="Build unified TWRP / OrangeFox flashable ZIP for Galaxy A21s")
    ap.add_argument("--payload", default=os.path.join(OUT_DIR, "a21s-ios16.bin"))
    ap.add_argument("--system", default=os.path.join(OUT_DIR, "a21s-ios16-system.apfs"))
    ap.add_argument("--format", choices=("raw", "xz", "zst"), default="raw")
    ap.add_argument("--system-xz", default=os.path.join(OUT_DIR, "a21s-ios16-system.apfs.xz"))
    ap.add_argument("--system-zst", default=os.path.join(OUT_DIR, "a21s-ios16-system.apfs.zst"))
    ap.add_argument("--xz-preset", default="2")
    ap.add_argument("--xz-dict", default="32MiB")
    ap.add_argument("--xz-block-size", default="64MiB")
    ap.add_argument("--zstd-level", type=int, default=9)
    ap.add_argument("--out", default=os.path.join(OUT_DIR, "a21s-ios16-twrp.zip"))
    ap.add_argument("--compress-outer-xz", action="store_true")
    ap.add_argument("--outer-xz-out", default="")
    ap.add_argument("--uninstall-out", default=os.path.join(OUT_DIR, "a21s-ios16-uninstall-twrp.zip"))
    args = ap.parse_args()

    zig = find_tool("zig", "zig")
    stage1_bin = build_stage1_bin()
    if not os.path.isfile(args.payload):
        sys.exit(f"Error: Missing payload {args.payload}")
    if not os.path.isfile(args.system) and not (args.format == "xz" and os.path.isfile(args.system_xz)) and not (args.format == "zst" and os.path.isfile(args.system_zst)):
        sys.exit(f"Error: Missing system image {args.system}")
    if not os.path.isfile(VAR_TPL):
        sys.exit(f"Error: Missing {VAR_TPL}")

    if args.format == "raw":
        pay_comp_path = args.payload
        pay_comp_arc = "a21s-ios16.bin"
        comp_path = args.system
        comp_arc = "a21s-ios16-system.apfs"
    elif args.format == "xz":
        xz_bin = find_tool("xz", "xz")
        pay_comp_path = compress_file_xz(xz_bin, args.payload, args.payload + ".xz", "6", "32MiB", "32MiB")
        pay_comp_arc = "a21s-ios16.bin.xz"
        comp_path = compress_file_xz(xz_bin, args.system, args.system_xz, str(args.xz_preset), args.xz_dict, args.xz_block_size)
        comp_arc = "a21s-ios16-system.apfs.xz"
    else:
        zstd_bin = find_tool("zstd", "zstd")
        pay_comp_path = args.payload
        pay_comp_arc = "a21s-ios16.bin"
        comp_path = compress_system_zst(zstd_bin, args.system, args.system_zst, args.zstd_level)
        comp_arc = "a21s-ios16-system.apfs.zst"

    with tempfile.TemporaryDirectory() as tmp:
        inst_bin = os.path.join(tmp, "update-binary-install")
        uninst_bin = os.path.join(tmp, "update-binary-uninstall")
        compile_update_binary(zig, inst_bin, tmp, uninstall=False)
        compile_update_binary(zig, uninst_bin, tmp, uninstall=True)

        print(f"Building unified flashable {args.out} (inner format={args.format})...", flush=True)
        write_zip(
            args.out,
            inst_bin,
            [
                ("stage1.bin", stage1_bin),
                (pay_comp_arc, pay_comp_path),
                (comp_arc, comp_path),
                ("var16.template", VAR_TPL),
            ],
        )

        print(f"Building uninstaller {args.uninstall_out}...", flush=True)
        write_zip(args.uninstall_out, uninst_bin, [])

    if args.compress_outer_xz:
        xz_bin = find_tool("xz", "xz")
        outer_out = args.outer_xz_out or (args.out + ".xz")
        if os.path.exists(outer_out):
            os.remove(outer_out)
        compress_file_xz(xz_bin, args.out, outer_out, str(args.xz_preset), args.xz_dict, args.xz_block_size)
        print(f"Built outer compressed archive {outer_out} ({os.path.getsize(outer_out):,} bytes).", flush=True)

    print("Done.", flush=True)


if __name__ == "__main__":
    main()
