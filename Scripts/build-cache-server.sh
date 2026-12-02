#!/bin/bash
set -euo pipefail

case "$#:${1:-}" in
    0:|1:--test) ;;
    *) echo "Usage: $0 [--test]" >&2; exit 2 ;;
esac

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
source "$repo_root/Scripts/prepare-patched-source.sh"
revision=8786aa9a0b3d057aebad7d5932f36862d67c6299
patch="$repo_root/Cache/cache-server.patch"
source_dir=$(patched_source_directory "$repo_root/.build/cache-server" "$revision" "$patch")
mkdir -p "$repo_root/.build"
prepare_checkout https://github.com/falcondev-oss/github-actions-cache-server.git "$revision" "$source_dir" "$patch"
export YIELDD_CACHE_ADAPTER="$repo_root/Cache/host.rs"
# Cargo shares dependency artifacts between prepared trees. The upstream crate
# reads BUILD_HASH, so switching either source input recompiles the binary.
build_hash=$( { printf '%s\n' "${source_dir##*/}"; cat "$YIELDD_CACHE_ADAPTER"; } | shasum -a 256)
export BUILD_HASH="${build_hash%% *}"
export CARGO_TARGET_DIR="$repo_root/.build/cache-server-target"
cd "$source_dir"
toolchain=1.99
if ! rustup run "$toolchain" cargo --version >/dev/null 2>&1; then
    rustup toolchain install "$toolchain" --profile minimal --no-self-update
fi
export CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
if [[ "${1:-}" == --test ]]; then
    exec cargo "+$toolchain" test --release --locked --bin github-actions-cache-server
fi
cargo "+$toolchain" build --release --locked --bin github-actions-cache-server
cp "$CARGO_TARGET_DIR/release/github-actions-cache-server" "$repo_root/.build/yieldd-cache-server"
cp LICENSE "$repo_root/.build/cache-server-LICENSE"
