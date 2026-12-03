#!/bin/bash
set -euo pipefail

case "$#:${1:-}" in
    0:|1:--test|1:--ci-products|1:--toolchain-version) ;;
    *) echo "Usage: $0 [--test | --ci-products | --toolchain-version]" >&2; exit 2 ;;
esac

toolchain=1.99
if ! rustup run "$toolchain" cargo --version >/dev/null 2>&1; then
    rustup toolchain install "$toolchain" --profile minimal --no-self-update >&2
fi
if [[ "${1:-}" == --toolchain-version ]]; then
    rustup run "$toolchain" rustc -vV
    exec rustup run "$toolchain" cargo -vV
fi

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
export CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
cargo_args=(--release --locked --bin github-actions-cache-server)
if [[ "${1:-}" == --test ]]; then
    exec cargo "+$toolchain" test "${cargo_args[@]}"
fi
cargo "+$toolchain" build "${cargo_args[@]}"
destination="$repo_root/.build"
if [[ "${1:-}" == --ci-products ]]; then
    test_binary=$(cargo "+$toolchain" test "${cargo_args[@]}" --no-run --message-format=json-render-diagnostics |
        jq -ers 'map(select(.reason == "compiler-artifact" and .profile.test and .executable) | .executable)
            | if length == 1 then .[0] else error("Expected one cache server test executable") end')
    destination="$destination/ci-cache-server"
    mkdir -p "$destination"
    cp "$test_binary" "$destination/yieldd-cache-tests"
fi
cp "$CARGO_TARGET_DIR/release/github-actions-cache-server" "$destination/yieldd-cache-server"
cp LICENSE "$destination/cache-server-LICENSE"
