#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
relay_module="$(pwd)/../../.build/network-relay.mod"
if [ "$(go env GOARCH)" != arm64 ]; then
    exec go test -race -modfile "$relay_module" "$@"
fi

# Backport google/gvisor@1b2946c4fa59 for ARM64 race tests only.
version=v0.0.0-20240916094835-a174eb65023f
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cp "$relay_module" "$scratch/race.mod"
cp "${relay_module%.mod}.sum" "$scratch/race.sum"
archive=$(go mod download -modfile "$scratch/race.mod" -json gvisor.dev/gvisor |
    jq -er --arg version "$version" 'if .Version == $version then .Zip else error("revisit the gVisor race backport for " + .Version) end')
unzip -q "$archive" -d "$scratch"
gvisor="$scratch/gvisor.dev/gvisor@$version"
patch -f -F 0 -s -d "$gvisor" -p1 < gvisor-arm64-race.patch
go mod edit -modfile "$scratch/race.mod" -replace "gvisor.dev/gvisor@$version=$gvisor"
# Allow Go to reuse compiled packages across private staging directories.
go test -race -trimpath -mod=readonly -modfile "$scratch/race.mod" "$@"
