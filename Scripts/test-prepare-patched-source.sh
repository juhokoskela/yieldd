#!/bin/bash
set -euo pipefail

script_directory="$(cd "$(dirname "$0")" && pwd)"
source "$script_directory/prepare-patched-source.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
repository="$fixture/upstream"
patch="$fixture/change.patch"
git init -q "$repository"
git -C "$repository" config user.email test@example.invalid
git -C "$repository" config user.name 'Patch fixture'
printf 'original\n' > "$repository/source"
printf 'unrelated\n' > "$repository/other"
printf 'ignored.go\n' > "$repository/.gitignore"
git -C "$repository" add .
git -C "$repository" -c commit.gpgsign=false commit -qm initial
revision=$(git -C "$repository" rev-parse HEAD)
printf 'patched\n' > "$repository/source"
printf 'added\n' > "$repository/added"
git -C "$repository" add source added
git -C "$repository" diff --cached --binary > "$patch"

new_checkout() {
    checkout="$fixture/$1"
    git clone -q "$repository" "$checkout"
}

expect_rejection() {
    local output="$fixture/rejection"
    if prepare_checkout "$repository" "$revision" "$checkout" "$patch" "$@" > "$output" 2>&1; then
        echo "Accepted unexpected checkout changes: $checkout" >&2
        exit 1
    fi
    grep -q 'refusing to' "$output"
}

# Fresh clones and pristine cached checkouts receive exactly the patch. Reuse
# must preserve the real index, including when a caller stages the patched files.
checkout="$fixture/fresh clone"
prepare_checkout "$repository" "$revision" "$checkout" "$patch"
test "$(<"$checkout/source")" = patched
test "$(<"$checkout/added")" = added
git -C "$checkout" diff --cached --quiet
prepare_checkout "$repository" "$revision" "$checkout" "$patch"
git -C "$checkout" add source added
staged_tree=$(git -C "$checkout" write-tree)
prepare_checkout "$repository" "$revision" "$checkout" "$patch"
test "$(git -C "$checkout" write-tree)" = "$staged_tree"

new_checkout clean-cache
prepare_checkout "$repository" "$revision" "$checkout" "$patch"
test "$(<"$checkout/source")" = patched

for state in pristine patched staged; do
    new_checkout "$state-extra-edit"
    if [[ "$state" == patched ]]; then
        prepare_checkout "$repository" "$revision" "$checkout" "$patch"
    fi
    printf 'experimental\n' > "$checkout/other"
    if [[ "$state" == staged ]]; then git -C "$checkout" add other; fi
    before=$(git -C "$checkout" write-tree)
    if [[ "$state" == patched ]]; then
        git -C "$checkout" apply --reverse --check "$patch"
    fi
    expect_rejection
    test "$(<"$checkout/other")" = experimental
    test "$(git -C "$checkout" write-tree)" = "$before"
    if [[ "$state" != patched ]]; then test "$(<"$checkout/source")" = original; fi
done

new_checkout patched-file-edit
prepare_checkout "$repository" "$revision" "$checkout" "$patch"
printf 'extra line\n' >> "$checkout/source"
expect_rejection
test "$(tail -1 "$checkout/source")" = 'extra line'

for extra in untracked.go ignored.go; do
    new_checkout "$extra"
    prepare_checkout "$repository" "$revision" "$checkout" "$patch"
    printf 'unexpected source\n' > "$checkout/$extra"
    expect_rejection
    test -f "$checkout/$extra"
done

new_checkout deleted-file
prepare_checkout "$repository" "$revision" "$checkout" "$patch"
mv "$checkout/other" "$fixture/deleted-other"
expect_rejection
test ! -e "$checkout/other"

new_checkout executable-change
prepare_checkout "$repository" "$revision" "$checkout" "$patch"
git -C "$checkout" config core.fileMode false
chmod +x "$checkout/other"
expect_rejection
test -x "$checkout/other"

for flag in assume-unchanged skip-worktree; do
    new_checkout "$flag"
    prepare_checkout "$repository" "$revision" "$checkout" "$patch"
    git -C "$checkout" update-index "--$flag" other
    printf 'hidden edit\n' > "$checkout/other"
    expect_rejection
    test "$(<"$checkout/other")" = 'hidden edit'
done

new_checkout wrong-revision
git -C "$checkout" -c user.name=Test -c user.email=test@example.invalid \
    -c commit.gpgsign=false commit -qm different --allow-empty
expect_rejection

new_checkout declared-generated-files
mkdir -p "$checkout/generated" "$checkout/.build"
printf 'generated\n' > "$checkout/generated/helper.swift"
printf 'build output\n' > "$checkout/.build/output"
prepare_checkout "$repository" "$revision" "$checkout" "$patch" .build generated/helper.swift
prepare_checkout "$repository" "$revision" "$checkout" "$patch" .build generated/helper.swift
printf 'unexpected sibling\n' > "$checkout/generated/other.swift"
expect_rejection .build generated/helper.swift
test -f "$checkout/generated/other.swift"

first=$(patched_source_directory "$fixture/cache" "$revision" "$patch")
prepare_checkout "$repository" "$revision" "$first" "$patch"
printf 'another patch\n' > "$repository/source"
git -C "$repository" add source
git -C "$repository" diff --cached --binary > "$fixture/next.patch"
second=$(patched_source_directory "$fixture/cache" "$revision" "$fixture/next.patch")
test "$first" != "$second"
prepare_checkout "$repository" "$revision" "$second" "$fixture/next.patch"
test "$(<"$first/source")" = patched
test "$(<"$second/source")" = 'another patch'
test "$(patched_source_directory "$fixture/cache" "$revision" "$patch")" = "$first"
test "$(patched_source_directory "$fixture/cache" different-revision "$patch")" != "$first"
prepare_checkout "$repository" "$revision" "$first" "$patch"
checkout="$first"
printf 'unexpected edit\n' > "$checkout/other"
expect_rejection

# Fetch only the pinned commit when upstream has advanced, then reuse it offline.
git -C "$repository" -c commit.gpgsign=false commit -qm newer
checkout="$fixture/pinned"
if prepare_checkout "file://$fixture/offline" "$revision" "$checkout" "$patch" >/dev/null 2>&1; then exit 1; fi
test ! -e "$checkout"

mkdir -p "$fixture/template/hooks"
printf '#!/bin/sh\ntouch unexpected\n' > "$fixture/template/hooks/post-checkout"
chmod +x "$fixture/template/hooks/post-checkout"
if GIT_TEMPLATE_DIR="$fixture/template" prepare_checkout "file://$repository" "$revision" "$checkout" "$patch" >/dev/null 2>&1; then exit 1; fi
test ! -e "$checkout"

prepare_checkout "file://$repository" "$revision" "$checkout" "$patch" &
first_builder=$!
prepare_checkout "file://$repository" "$revision" "$checkout" "$patch"
wait "$first_builder"
test "$(git -C "$checkout" rev-list --count --all)" = 1
mv "$repository" "$fixture/offline"
prepare_checkout "file://$repository" "$revision" "$checkout" "$patch"

echo 'Patched-source checks passed; unexpected changes were rejected without discarding them.'
