#!/usr/bin/env bash

set -e

set -v

export PATH=$DEPOT_TOOLS:${DEPOT_TOOLS}/python-bin:$PATH

# libwebrtc M98's build scripts import `pkg_resources` (build/mac_toolchain.py,
# which gn runs on every platform through should_use_hermetic_xcode.py). The
# python3 that runs them is the first one on the PATH above: depot_tools'
# bundled interpreter (python-bin/python3) once depot_tools has bootstrapped
# it, the system's otherwise. It is NOT necessarily the system's: on the CI
# runner the system python3 had pkg_resources and `gn gen` still died with
# "ModuleNotFoundError: No module named 'pkg_resources'". So the module is
# checked, and installed when missing, for THIS interpreter, here, where it is
# known. setuptools below 81, because later releases dropped the module. The
# first install is for an interpreter that owns its site-packages (the bundled
# one); the second for a distribution's python3, which refuses that.
echo "python3 for the build scripts: $(command -v python3) ($(python3 --version 2>&1)); depot_tools at $(git -C "$DEPOT_TOOLS" rev-parse --short HEAD 2>/dev/null)"
if ! python3 -c "import pkg_resources" 2>/dev/null; then
  python3 -m pip --version >/dev/null 2>&1 || python3 -m ensurepip
  python3 -m pip install --ignore-installed 'setuptools<81' \
    || python3 -m pip install --user --break-system-packages --ignore-installed 'setuptools<81'
  python3 -c "import pkg_resources"
fi

cd ${SOURCE_DIR}

case "$(uname -s)" in
  Linux*)
    if [ "$TARGET_ARCH" == "arm" ]; then
      vpython3 build/linux/sysroot_scripts/install-sysroot.py --arch=arm
    elif [ "$TARGET_ARCH" == "arm64" ]; then
      vpython3 build/linux/sysroot_scripts/install-sysroot.py --arch=arm64
    else
      vpython3 build/linux/sysroot_scripts/install-sysroot.py --arch=amd64
    fi
esac

# macOS: two small patches to libwebrtc M98's build files, so it compiles with
# the clang in Xcode 16 (the macos-15 runner; the macos-14 image with Xcode 15,
# which compiled it unpatched, has been withdrawn). Linux is left alone: those
# builds use libwebrtc's bundled clang.
#
# 1. third_party/crc32c: the crc32c_arm64 source set gets the `+aes` target
#    feature beside `+crc` and `+crypto`. crc32c_arm64.cc calls vmull_p64,
#    which needs AES; M98 enables it through `+crypto`, which this clang no
#    longer takes to include `+aes` ("always_inline function 'vmull_p64'
#    requires target feature 'aes'"). Chromium's current BUILD.gn carries the
#    same extra flag.
# 2. libwebrtc's own BUILD.gn: `-Wno-c++11-narrowing-const-reference` right
#    after the `-Wc++11-narrowing` it turns ON for its own code. This clang
#    treats the const-reference part of that check as an error, so
#    pc/stats_collector.cc fails with "non-constant-expression cannot be
#    narrowed … in initializer list". The later flag wins, so the rest of the
#    check stays on. The Windows build silences the same check
#    (patch-compiler-warnings.ps1). NOT build/config/compiler/BUILD.gn: that is
#    Chromium's config for third-party code, which libwebrtc's own targets do
#    not take their warnings from — a patch there (9a09c0e) changed nothing and
#    the build failed in the same file.
#
# Each patch does nothing when already applied, and stops the build if the
# text it expects is not there exactly once, rather than guessing.
case "$(uname -s)" in
  Darwin*)
    python3 - <<'PY'
import sys

# (file, text that means "already applied", text expected exactly once, text added after it)
PATCHES = [
    (
        "third_party/crc32c/BUILD.gn",
        '"+aes"',
        '        "-Xclang",\n        "+crypto",\n',
        '        "-Xclang",\n        "-target-feature",\n        "-Xclang",\n        "+aes",\n',
    ),
    (
        "BUILD.gn",
        '"-Wno-c++11-narrowing-const-reference"',
        '        "-Wc++11-narrowing",\n',
        '        "-Wno-c++11-narrowing-const-reference",\n',
    ),
]
for path, applied, anchor, addition in PATCHES:
    text = open(path).read()
    if applied in text:
        continue
    found = text.count(anchor)
    if found != 1:
        sys.exit("%s: expected one place to patch, found %d" % (path, found))
    open(path, "w").write(text.replace(anchor, anchor + addition))
    print("patched %s: added %s" % (path, applied))
PY
    ;;
esac

# NOTE(mroberts): Running hooks generates this file, but running hooks also
# takes too long in CI; so do this manually.
(cd build/util && vpython3 lastchange.py -o LASTCHANGE)

# On ARM64 Linux, depot_tools bundles an x64-only gn binary at
# buildtools/linux64/gn. The gn.py wrapper tries this path before falling
# back to PATH, causing "Exec format error". Replace it with the native
# ARM64 gn if GN_ARM64_BIN is set (provided by CI workflow).
if [ -n "$GN_ARM64_BIN" ] && [ -f "$GN_ARM64_BIN" ]; then
  echo "Replacing x64 gn with ARM64 binary from $GN_ARM64_BIN"
  chmod u+w buildtools/linux64/gn
  cp "$GN_ARM64_BIN" buildtools/linux64/gn
  chmod +x buildtools/linux64/gn
fi

gn gen ${BINARY_DIR} "--args=${GN_GEN_ARGS}"
