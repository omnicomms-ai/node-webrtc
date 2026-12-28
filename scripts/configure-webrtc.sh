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

# macOS: let crc32c's arm64 file use the AES instructions it calls.
#
# What: adds the `+aes` target feature to the compiler flags of
#       third_party/crc32c's crc32c_arm64 source set, beside the `+crc` and
#       `+crypto` that libwebrtc M98 already passes.
# Why:  crc32c_arm64.cc calls vmull_p64, which needs AES. M98 enables it
#       through `+crypto`, and the clang in Xcode 16 no longer takes `+crypto`
#       to include `+aes`, so the file fails with "always_inline function
#       'vmull_p64' requires target feature 'aes'" (the macos-15 runner,
#       2026-12-28). Chromium's current BUILD.gn carries this same extra flag.
#       Only on macOS: the Linux builds use libwebrtc's bundled clang, which
#       compiles the file as it is. Refuses to guess if the block is not the
#       one expected, and does nothing when the flag is already there.
case "$(uname -s)" in
  Darwin*)
    crc32c_gn=third_party/crc32c/BUILD.gn
    if ! grep -q '"+aes"' "$crc32c_gn"; then
      python3 - "$crc32c_gn" <<'PY'
import sys

path = sys.argv[1]
text = open(path).read()
crypto = '        "-Xclang",\n        "+crypto",\n'
aes = '        "-Xclang",\n        "-target-feature",\n        "-Xclang",\n        "+aes",\n'
found = text.count(crypto)
if found != 1:
    sys.exit("crc32c BUILD.gn: expected one '+crypto' feature flag to extend, found %d" % found)
open(path, "w").write(text.replace(crypto, crypto + aes))
PY
      grep -q '"+aes"' "$crc32c_gn"
      echo "crc32c: added the +aes target feature for crc32c_arm64"
    fi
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
