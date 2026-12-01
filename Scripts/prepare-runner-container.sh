# Sourced after repo_root and prototype_dir are set by the build/check scripts.
source "$prototype_dir/source-paths.sh"
prepare_checkout https://github.com/apple/container.git \
    "$container_revision" "$container_source" "$prototype_dir/container.patch" \
    .build bin/release \
    Sources/Services/RuntimeLinux/Server/PacketSocket.swift

copy_source() {
    local source="$1" destination="$2"
    mkdir -p "$(dirname "$destination")"
    if ! cmp -s "$source" "$destination"; then cp "$source" "$destination"; fi
}
# Regenerated copies are excluded from checkout verification. Overwrite them
# from the tracked sources before compiling, so stale copies cannot enter a build.
copy_source "$repo_root/Sources/Yieldd/PacketSocket.swift" \
    "$container_source/Sources/Services/RuntimeLinux/Server/PacketSocket.swift"
