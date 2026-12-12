#!/usr/bin/env bash
#
# setup-python.sh — fetch Python.xcframework from BeeWare's
# Python-Apple-support release and drop it next to this package.
#
# Terrarium links against this xcframework but doesn't commit it to the
# repo (it's a ~112 MB binary blob). Run once per checkout.

set -euo pipefail

# 3.13-b13 is Python 3.13.11, the build the headers in Sources/CPython and
# the bundled stdlib and lib-dynload modules come from.
PYTHON_SUPPORT_VERSION="${PYTHON_SUPPORT_VERSION:-3.13-b13}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TERRARIUM_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET="$TERRARIUM_DIR/Python.xcframework"

if [ -d "$TARGET" ]; then
    if [[ ! -f "$TARGET/Info.plist" || ! -f "$TARGET/ios-arm64/Python.framework/Python" || ! -f "$TARGET/ios-arm64_x86_64-simulator/Python.framework/Python" ]]; then
        echo "setup-python: incomplete framework. Move $TARGET aside and rerun setup." >&2
        exit 1
    fi
    mkdir -p "$TARGET/build"
    cp "$SCRIPT_DIR/python-build-support/"* "$TARGET/build/"
    echo "setup-python: using $TARGET"
    exit 0
fi

echo "setup-python: target=$TARGET"
echo "setup-python: version=$PYTHON_SUPPORT_VERSION"

# Stage on the destination volume so a failed fetch or interrupted extraction
# can never leave a partially installed framework behind.
TMP_DIR="$(mktemp -d "$TERRARIUM_DIR/.python-support.XXXXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

ARCHIVE="$TMP_DIR/python-ios-support.tar.gz"
URL="https://github.com/beeware/Python-Apple-support/releases/download/${PYTHON_SUPPORT_VERSION}/Python-${PYTHON_SUPPORT_VERSION%-*}-iOS-support.${PYTHON_SUPPORT_VERSION#*-}.tar.gz"

echo "setup-python: downloading $URL"
curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' -o "$ARCHIVE" "$URL"

# GitHub release asset Python-3.13-iOS-support.b13.tar.gz
if [[ "$PYTHON_SUPPORT_VERSION" == "3.13-b13" ]]; then
    EXPECTED_SHA256="d1f95f95137a4b91dc0cbe9b99ddfc0a78918dde883c7fbe7147074a5e715274"
else
    EXPECTED_SHA256="${PYTHON_SUPPORT_SHA256:-}"
fi
if [[ -n "$EXPECTED_SHA256" ]]; then
    ACTUAL_SHA256="$(shasum -a 256 "$ARCHIVE" | cut -d ' ' -f 1)"
    if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
        echo "setup-python: archive failed SHA-256 verification" >&2
        exit 1
    fi
else
    echo "setup-python: set PYTHON_SUPPORT_SHA256 to verify your custom release" >&2
fi

echo "setup-python: extracting"
tar -xzf "$ARCHIVE" -C "$TMP_DIR"

# BeeWare's tarball contains a `Python.xcframework` directory at its
# root. Move it next to the package.
if [ -d "$TMP_DIR/Python.xcframework" ]; then
    mkdir -p "$TMP_DIR/Python.xcframework/build"
    cp "$SCRIPT_DIR/python-build-support/"* "$TMP_DIR/Python.xcframework/build/"
    mv "$TMP_DIR/Python.xcframework" "$TARGET"
else
    echo "setup-python: ERROR: archive did not contain Python.xcframework. Layout was:"
    ls "$TMP_DIR"
    exit 1
fi

echo "setup-python: done. $(du -sh "$TARGET" | cut -f1) at $TARGET"
echo
echo "Next steps:"
echo "  • Add $TERRARIUM_DIR to your app as a local Swift package"
echo "    (Xcode: File → Add Package Dependencies → Add Local…)."
echo "  • Nothing else to copy: the package links Python.xcframework and"
echo "    bundles its Python resources, and Pyodide loads from jsDelivr."
