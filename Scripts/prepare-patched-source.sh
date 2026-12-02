# Sourced by the relay and prototype build scripts.
patched_source_directory() {
    local prefix="$1" revision="$2" patch="$3" digest
    digest=$(shasum -a 256 "$patch") || return
    printf '%s-%s-%s\n' "$prefix" "$revision" "${digest%% *}"
}

prepare_checkout() (
    local repository="$1" revision="$2" destination="$3" patch="$4"
    shift 4
    local pathspecs=(.) path verification_directory parent checkout="$destination"
    # Callers may exclude only build output and exact files regenerated before use.
    for path in "$@"; do pathspecs+=(":(top,literal,exclude)$path"); done
    parent=$(dirname "$destination") || return
    mkdir -p "$parent" || return
    verification_directory=$(mktemp -d "$parent/.yieldd-patch.XXXXXX") || return
    trap 'rm -rf "$verification_directory"' EXIT
    if [[ ! -d "$destination" ]]; then
        checkout="$verification_directory/$(basename "$destination")"
        git init -q "$checkout" || return
        git -C "$checkout" remote add origin "$repository" || return
        git -C "$checkout" fetch --no-tags --depth=1 origin "$revision" || return
        git -C "$checkout" checkout -q --detach "$revision" || return
        git -C "$checkout" apply "$patch" || return
    fi
    [[ "$(git -C "$checkout" rev-parse HEAD)" == "$revision" ]] || {
        echo "Unexpected source revision in $destination; refusing to change it." >&2
        return 1
    }

    # Compare against a fresh index, not the checkout's staged state or stat cache.
    export GIT_INDEX_FILE="$verification_directory/index"
    git -C "$checkout" read-tree "$revision" || return
    git -C "$checkout" apply --cached "$patch" || return

    matches_checkout() {
        local extra_files
        # Include ignored files: an ignored source file can still enter a build.
        extra_files=$(git -C "$checkout" ls-files --others -- "${pathspecs[@]}") || return
        [[ -z "$extra_files" ]] &&
            git -C "$checkout" -c core.fileMode=true -c core.fsmonitor=false \
                diff --quiet --no-ext-diff --no-textconv -- "${pathspecs[@]}"
    }

    if ! matches_checkout; then
        git -C "$checkout" read-tree "$revision" || return
        if ! matches_checkout; then
            echo "Unexpected files or edits in $destination; refusing to build from it. Preserve your changes, move the checkout aside, and retry." >&2
            return 1
        fi
        git -C "$checkout" apply "$patch" || return
        git -C "$checkout" apply --cached "$patch" || return
        matches_checkout || return
    fi
    if [[ "$checkout" != "$destination" ]]; then
        if ! mv -n "$checkout" "$parent/" 2>"$verification_directory/publish-error" && [[ ! -d "$destination" ]]; then
            cat "$verification_directory/publish-error" >&2
            return 1
        fi
        if [[ -d "$checkout" ]]; then
            # Another builder published first. Check that tree against the verified index.
            checkout="$destination"
            test "$(git -C "$checkout" rev-parse HEAD)" = "$revision" && matches_checkout
        fi
    fi
)
