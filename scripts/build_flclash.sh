#!/bin/sh
# Compile Concord into the macOS executable. No VPN helper or host TUN is used.
set -eu
cd "$(dirname "$0")/.."
TOOLS="$PWD/build-flclash"
export PATH="$TOOLS/rust/bin:$TOOLS/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
if [ -d "$TOOLS/cargo" ]; then
    export CARGO_HOME="$TOOLS/cargo"
fi
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"
# The optional Tailscale side library isn't part of the in-process VM network.
export GO=/usr/bin/false
cd FlClash
export CARGO_TARGET_DIR="$PWD/target"
unset TOOLCHAINS CC CXX LD AR CFLAGS CXXFLAGS LDFLAGS
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
if [ "${DEVELOPER_DIR:-}" = "$(env -u DEVELOPER_DIR xcode-select -p)" ]; then
    unset DEVELOPER_DIR
fi
ARCH_LIST="${ARCHS:-$(uname -m)}"
set --
for arch in $ARCH_LIST; do
    if [ "$arch" = "$(uname -m)" ]; then
        cargo build --release --locked
        library=target/release/libutm_flclash.a
    else
        case "$arch" in
            arm64) target=aarch64-apple-darwin ;;
            x86_64) target=x86_64-apple-darwin ;;
            *) echo "Unsupported macOS architecture $arch" >&2; exit 1 ;;
        esac
        cargo build --release --locked --target "$target"
        library="target/$target/release/libutm_flclash.a"
    fi
    set -- "$@" "$library"
done
if [ -n "${SCRIPT_OUTPUT_FILE_0:-}" ]; then
    xcrun lipo -create "$@" -output "$SCRIPT_OUTPUT_FILE_0"
fi
