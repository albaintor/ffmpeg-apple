#!/usr/bin/env python3
"""Build pinned FFmpeg releases with a scoped movenc PTS fix as LGPL XCFrameworks for iOS.

Run on macOS with Xcode command-line tools. Does not link PrismCore or the app.
A binary is NOT legally cleared merely because this script succeeds.
"""
from __future__ import annotations
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import zipfile

from movenc_pts_patch import PATCH_NAME, PATCH_SOURCE, apply as patch_movenc_pts

RELEASES = {
    "n8.1.3": "1041abdc962f4cc4f394aa8de9dc5236c0c3b9e7",
    "n8.1.4": "b591b1fc0f69af869a2462963b96ef8aeeb456b6",
    "n9.1": "74e4393595cf2b5857f0da925c4e0dd74ea306e5",
}
VERSION = "n8.1.4"
COMMIT = RELEASES[VERSION]
UPSTREAM = "https://github.com/FFmpeg/FFmpeg.git"
LIBS = ("avutil", "swresample", "swscale", "avcodec", "avformat", "avfilter", "avdevice")
MIN_IOS = "17.0"

def cmd(*args: str, cwd: Path | None = None, capture: bool = False) -> str:
    print("+", " ".join(map(str, args)), flush=True)
    result = subprocess.run(list(map(str, args)), cwd=cwd, check=True,
                            text=True, stdout=subprocess.PIPE if capture else None)
    return (result.stdout or "").strip()

def fetch(root: Path) -> Path:
    source = root / "upstream"
    if not source.exists():
        cmd("git", "clone", "--filter=blob:none", "--branch", VERSION, "--depth", "1", UPSTREAM, source)
    actual = cmd("git", "rev-parse", "HEAD", cwd=source, capture=True)
    if actual != COMMIT:
        raise RuntimeError(f"FFmpeg source mismatch: expected {COMMIT}, found {actual}")
    if cmd("git", "status", "--porcelain", cwd=source, capture=True):
        raise RuntimeError("FFmpeg upstream working tree must not be modified")
    return source

def build_slice(source: Path, root: Path, sdk: str) -> tuple[Path, Path]:
    build = root / f"build-{sdk}"
    prefix = root / f"install-{sdk}"
    build.mkdir(parents=True, exist_ok=True)
    target = f"arm64-apple-ios{MIN_IOS}" if sdk == "iphoneos" else f"arm64-apple-ios{MIN_IOS}-simulator"
    sysroot = cmd("xcrun", "--sdk", sdk, "--show-sdk-path", capture=True)
    clang = cmd("xcrun", "--sdk", sdk, "--find", "clang", capture=True)
    # Keep DWARF debug maps for dsymutil; App Store Connect needs matching
    # dSYMs for every distributed dynamic framework, including Release builds.
    sdkflags = f"-target {target} -isysroot {sysroot} -O2 -g -fPIC"
    common = [
        f"--prefix={prefix}", "--target-os=darwin", "--arch=arm64",
        "--enable-cross-compile", f"--cc={clang}", f"--sysroot={sysroot}",
        f"--extra-cflags={sdkflags}", f"--extra-ldflags=-target {target} -isysroot {sysroot} -Wl,-headerpad_max_install_names",
        "--enable-shared", "--disable-static", "--enable-pic",
        "--disable-programs", "--disable-doc", "--enable-debug=2",
        "--disable-stripping",
        "--disable-autodetect", "--disable-audiotoolbox",
        "--disable-gpl", "--disable-nonfree", "--disable-version3",
        # Matroska ContentEncodings on PGS/VobSub tracks commonly use
        # zlib (sometimes bzip2). Without explicit enablement the demuxer
        # logs "Unsupported encoding type" and returns undecodable packets.
        # Retain deterministic dependency selection via --disable-autodetect.
        "--enable-zlib", "--enable-bzlib",
        # Explicit TLS backend because autodetection is disabled.
        "--enable-network", "--enable-securetransport",
        "--enable-protocol=http,https,tcp,tls",
        "--enable-videotoolbox", "--install-name-dir=@rpath",
    ]
    cmd(source / "configure", *common, cwd=build)
    config = (build / "ffbuild" / "config.mak").read_text()
    for forbidden in ("CONFIG_GPL", "CONFIG_NONFREE", "CONFIG_VERSION3"):
        match = re.search(rf"^{forbidden}=yes$", config, flags=re.MULTILINE)
        if match:
            raise RuntimeError(f"Forbidden LGPL build configuration: {match.group(0)}")
    for required in ("CONFIG_ZLIB", "CONFIG_BZLIB"):
        if not re.search(rf"^{required}=yes$", config, flags=re.MULTILINE):
            raise RuntimeError(
                f"Matroska subtitle content compression support missing: {required}=yes"
            )
    for required in ("CONFIG_SECURETRANSPORT", "CONFIG_NETWORK",
                     "CONFIG_HTTP_PROTOCOL", "CONFIG_HTTPS_PROTOCOL",
                     "CONFIG_TCP_PROTOCOL", "CONFIG_TLS_PROTOCOL"):
        if not re.search(rf"^{required}=yes$", config, flags=re.MULTILINE):
            raise RuntimeError(f"Required HTTPS support missing: {required}=yes")
    jobs = min(os.cpu_count() or 4, 6)
    cmd("make", "-j", str(jobs), cwd=build)
    cmd("make", "install", cwd=build)
    if not (prefix / "include" / "libavcodec" / "avcodec.h").is_file():
        raise RuntimeError("FFmpeg headers missing after install")
    return prefix, build

def dylib(prefix: Path, lib: str) -> Path:
    files = sorted((prefix / "lib").glob(f"lib{lib}.*.dylib"))
    if not files:
        raise RuntimeError(f"Missing dynamic library lib{lib} in {prefix}")
    return files[0].resolve()

def framework(prefix: Path, root: Path, sdk: str, lib: str) -> Path:
    name = "Lib" + lib
    dest = root / "frameworks" / sdk / (name + ".framework")
    if dest.exists():
        shutil.rmtree(dest)
    (dest / "Modules").mkdir(parents=True)
    shutil.copy2(dylib(prefix, lib), dest / name)
    # Apple framework-style includes such as "libavutil/avconfig.h" resolve
    # to Libavutil.framework/Headers/avconfig.h (flat layout). Keep only one
    # copy of every header. Duplicating them under Headers/libavutil would
    # make Clang infer separate submodules for the same declarations and
    # produce AVMediaType / AVClassCategory redefinition errors.
    shutil.copytree(prefix / "include" / f"lib{lib}", dest / "Headers")
    # The FFmpeg C API distributes public enums over separate headers.
    # PrismCore imports Libavutil and uses AV_SAMPLE_FMT_NONE; importing
    # libavutil/avutil.h alone does not re-export libavutil/samplefmt.h.
    umbrella = f'#pragma once\n#include "lib{lib}/{lib}.h"\n'
    if lib == "avutil":
        umbrella += '#include "libavutil/samplefmt.h"\n'
    (dest / "Headers" / (name + ".h")).write_text(umbrella)
    (dest / "Modules" / "module.modulemap").write_text(
        f"framework module {name} {{\n"
        f"    umbrella header \"{name}.h\"\n"
        f"    export *\n"
        f"    module * {{ export * }}\n"
        f"}}\n"
    )
    with (dest / "Info.plist").open("wb") as fp:
        plistlib.dump({
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": name,
            "CFBundleIdentifier": f"fr.albaintor.ffmpeg.{name.lower()}",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": name,
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": VERSION.removeprefix("n"),
            "CFBundleVersion": "1",
            "MinimumOSVersion": MIN_IOS,
        }, fp)
    binary = dest / name
    cmd("install_name_tool", "-id", f"@rpath/{name}.framework/{name}", binary)
    linked = cmd("otool", "-L", binary, capture=True).splitlines()[1:]
    for line in linked:
        old = line.strip().split(" (", 1)[0]
        match = re.search(r"/?lib(avcodec|avdevice|avfilter|avformat|avutil|swresample|swscale)(?:\.[0-9]+)*\.dylib$", old)
        if match:
            replacement = "Lib" + match.group(1)
            cmd("install_name_tool", "-change", old,
                f"@rpath/{replacement}.framework/{replacement}", binary)
    final = cmd("otool", "-L", binary, capture=True)
    if re.search(r"lib(?:avcodec|avdevice|avfilter|avformat|avutil|swresample|swscale)\.[0-9]+\.dylib", final):
        raise RuntimeError(f"Unrewritten FFmpeg dependency in {name}: {final}")
    if lib == "avformat" and (
        "/System/Library/Frameworks/Security.framework/" not in final
        or "/System/Library/Frameworks/CoreFoundation.framework/" not in final
    ):
        raise RuntimeError("Libavformat does not link the required Apple TLS frameworks")
    info = cmd("file", binary, capture=True)
    if "dynamically linked shared library" not in info and "dynamically linked" not in info:
        raise RuntimeError(f"{name} is not a dylib: {info}")
    (dest / "LICENSE-FFMPEG.txt").write_text(
        "FFmpeg: LGPL-2.1-or-later build without --enable-gpl/--enable-nonfree/--enable-version3.\n"
        "See the release's matching original source archive, COPYING.LGPLv2.1 and build configuration.\n"
        "https://ffmpeg.org/legal.html\n"
    )
    return dest

def create_dsym(framework_path: Path, root: Path, sdk: str) -> Path:
    """Create DWARF symbols from the same linked Mach-O included in the XCFramework."""
    name = framework_path.stem
    binary = framework_path / name
    dsym = root / "dsyms" / sdk / (name + ".framework.dSYM")
    dsym.parent.mkdir(parents=True, exist_ok=True)
    if dsym.exists():
        shutil.rmtree(dsym)
    cmd("xcrun", "dsymutil", binary, "-o", dsym)
    dwarf = dsym / "Contents" / "Resources" / "DWARF" / name
    if not dwarf.is_file() or dwarf.stat().st_size < 4096:
        raise RuntimeError(f"Missing or empty dSYM for {sdk}/{name}")
    binary_uuids = cmd("xcrun", "dwarfdump", "--uuid", binary, capture=True)
    dsym_uuids = cmd("xcrun", "dwarfdump", "--uuid", dwarf, capture=True)
    def uuid_set(output: str) -> set[str]:
        return set(re.findall(r"UUID: ([0-9A-Fa-f-]{36}) \(arm64\)", output))
    # Reject debug symbol bundles whose Mach-O UUID differs from the embedded
    # binary; App Store Connect will not accept a dSYM from another build.
    if not uuid_set(binary_uuids) or uuid_set(binary_uuids) != uuid_set(dsym_uuids):
        raise RuntimeError(
            f"dSYM UUID mismatch for {sdk}/{name}: "
            f"binary={binary_uuids.strip()}, dSYM={dsym_uuids.strip()}"
        )
    return dsym

def zip_xcframework(source: Path, dest: Path) -> None:
    with zipfile.ZipFile(dest, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for path in sorted(source.rglob("*")):
            if ".git" in path.relative_to(source).parts:
                continue
            if path.is_file():
                archive.write(path, (Path(source.name) / path.relative_to(source)).as_posix())

def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()

def main() -> None:
    global VERSION, COMMIT
    if sys.platform != "darwin":
        raise SystemExit("macOS with Xcode required")
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, default=Path("dist"))
    parser.add_argument("--work", type=Path, default=Path(".build-ffmpeg"))
    parser.add_argument("--version", choices=RELEASES, default=VERSION)
    args = parser.parse_args()
    VERSION = args.version
    COMMIT = RELEASES[VERSION]
    work = args.work.resolve()
    out = args.out.resolve()
    work.mkdir(parents=True, exist_ok=True)
    out.mkdir(parents=True, exist_ok=True)
    # Keep the pinned upstream clone clean and create a complete corresponding
    # patched source tree for the binary build and the release source archive.
    upstream = fetch(work)
    source = work / "upstream-with-movenc-pts-fix"
    if source.exists():
        shutil.rmtree(source)
    shutil.copytree(upstream, source, ignore=shutil.ignore_patterns(".git"))
    patch_movenc_pts(source)
    # Verify TLS peers by default, including authenticated NAS URLs.
    tls_header = source / "libavformat" / "tls.h"
    tls = tls_header.read_text()
    old = "#define TLS_VERIFY_DEFAULT 0"
    # 9.1 already verifies peers by default. Keep the explicit patch on 8.x
    # and fail closed if either release changes the TLS option declarations.
    if tls.count(old) == 1:
        tls = tls.replace(old, "#define TLS_VERIFY_DEFAULT 1", 1)
        tls_header.write_text(tls)
        tls_provenance = "tls-verify-by-default"
    elif "#define TLS_VERIFY_DEFAULT 1" in tls or (
        len(re.findall(r'\{"(?:tls_verify|verify)"[^\n]*\.i64 = 1\s*\}', tls)) == 2
    ):
        tls_provenance = "tls-verify-by-default-upstream"
    else:
        raise RuntimeError("Unexpected upstream TLS default; review certificate verification")
    installed = {}
    for sdk in ("iphoneos", "iphonesimulator"):
        installed[sdk], build = build_slice(source, work, sdk)
        shutil.copy2(build / "ffbuild" / "config.mak", out / f"config-{sdk}.mak")
        shutil.copy2(build / "config.h", out / f"config-{sdk}.h")
    artifacts = {}
    for lib in LIBS:
        device = framework(installed["iphoneos"], work, "iphoneos", lib)
        simulator = framework(installed["iphonesimulator"], work, "iphonesimulator", lib)
        name = "Lib" + lib
        target = out / (name + ".xcframework")
        if target.exists():
            shutil.rmtree(target)
        device_dsym = create_dsym(device, work, "iphoneos")
        simulator_dsym = create_dsym(simulator, work, "iphonesimulator")
        cmd("xcodebuild", "-create-xcframework",
            "-framework", device, "-debug-symbols", device_dsym.resolve(),
            "-framework", simulator, "-debug-symbols", simulator_dsym.resolve(),
            "-output", target)
        archive = out / (name + ".xcframework.zip")
        zip_xcframework(target, archive)
        artifacts[name] = {"file": archive.name, "sha256": sha256(archive)}
    # Archive the source tree exactly as built, excluding .git and build outputs.
    source_archive = out / f"FFmpeg-{VERSION}-source.zip"
    zip_xcframework(source, source_archive)
    report = {
        "source": UPSTREAM, "tag": VERSION, "git_sha": COMMIT, "minimum_ios": MIN_IOS,
        "platforms": ["ios-arm64", "ios-simulator-arm64"],
        "license_intent": "LGPL-2.1-or-later (verify final config; external licensing review required)",
        "ffmpeg_libraries": artifacts,
        "source_modifications": [{"name": PATCH_NAME, "reference": PATCH_SOURCE,
                                  "path": "libavformat/movenc.c"},
                                 {"name": tls_provenance,
                                  "path": "libavformat/tls.h"}],
        "tls_backend": "securetransport",
        "https_protocol": True,
        "source_archive": {"file": source_archive.name, "sha256": sha256(source_archive)},
        "note": "Patched FFmpeg build; distribute complete matching modified source. This does not prove full iOS application LGPL compliance or MPVKit parity.",
    }
    (out / "build-manifest.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))

if __name__ == "__main__":
    main()
