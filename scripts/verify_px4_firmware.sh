#!/usr/bin/env bash
# Shared hardware build checks; sourced by setup_px4_dev.sh and build_firmware.sh.

PX4_VERIFIED_COMMIT=""
PX4_VERIFIED_PACKAGE_IDENTITY=""
PX4_VERIFIED_VERSION_DESCRIPTION=""
PX4_VERIFIED_TAG=""
PX4_VERIFIED_VERSION=""
PX4_VERIFIED_BRANCH=""

verify_px4_tag_on_branch() {
    local source=$1 commit=$2 branch=$3 ref="" candidate tip
    case "$branch" in
        refs/heads/*|refs/remotes/*) ref="$branch" ;;
        refs/*) die "'$branch' is not a branch ref" ;;
        *)
            for candidate in "refs/heads/$branch" "refs/remotes/$branch"; do
                if git -C "$source" show-ref --verify --quiet "$candidate"; then
                    [ -z "$ref" ] || die "ambiguous branch '$branch'; use its full Git ref"
                    ref="$candidate"
                fi
            done
            ;;
    esac
    if [ -z "$ref" ] || ! git check-ref-format "$ref" \
        || ! git -C "$source" show-ref --verify --quiet "$ref" \
        || ! tip="$(git -C "$source" rev-parse --verify "$ref^{commit}" 2>/dev/null)"; then
        die "branch '$branch' not found in $source; fetch or create the branch ref first"
    fi
    git -C "$source" merge-base --is-ancestor "$commit" "$tip" \
        || die "tag commit $commit is not in '$branch' history; check the branch and fetch missing history"
}

verify_px4_source() {
    local source=$1 tag=$2 version="${3#v}" branch=$4
    local ref="refs/tags/${tag#refs/tags/}" commit head description actual_version identity status submodules
    local version_format='^[0-9]+\.[0-9]+\.[0-9]+(-(dev|alpha[0-9]+|beta[0-9]+|rc[0-9]+|[0-9]+\.[0-9]+\.[0-9]+(-(dev|alpha[0-9]+|beta[0-9]+)|-?rc[0-9]+)?))?$'

    [ -n "$tag" ] && [ -n "$version" ] || die "hardware firmware requires --tag and --version"
    [[ "$version" =~ $version_format ]] || die "invalid PX4 version '$version' (example: 1.18.0 or 1.18.0-1.0.0)"
    command -v git >/dev/null 2>&1 || die "git is required to verify the PX4 source"
    git check-ref-format "$ref" || die "invalid tag '$tag'"
    git -C "$source" show-ref --verify --quiet "$ref" \
        || die "tag '$tag' not found in $source; fetch the intended tag first"
    commit="$(git -C "$source" rev-parse --verify "$ref^{commit}" 2>/dev/null)" \
        || die "tag '$tag' does not point to a PX4 commit"
    head="$(git -C "$source" rev-parse --verify HEAD 2>/dev/null)" \
        || die "cannot read the PX4 commit in $source"
    [ "$head" = "$commit" ] || die "PX4 HEAD is $head, but tag '$tag' points to $commit; check out the tag first"
    [ -z "$branch" ] || verify_px4_tag_on_branch "$source" "$commit" "$branch"

    # Match the version derivation in the PX4 CMake build, not the .px4
    # packaging format's separate "version" field.
    description="$(git -C "$source" describe --exclude 'ext/*' --tags --match 'v[0-9]*' 2>/dev/null)" \
        || die "no reachable PX4 version tag in $source; fetch the PX4 release tags and history"
    actual_version="${description#v}"
    if [[ "$actual_version" =~ ^(.+)-[0-9]+-g[0-9a-f]+$ ]]; then
        actual_version="${BASH_REMATCH[1]}"
    fi
    [ "$actual_version" = "$version" ] \
        || die "PX4 version is '$actual_version' ($description), expected '$version'"
    identity="$(git -C "$source" describe --exclude 'ext/*' --always --tags)" \
        || die "cannot determine the .px4 Git identity in $source"

    status="$(git -C "$source" status --porcelain=v1 --untracked-files=all --ignore-submodules=none)" \
        || die "cannot check PX4 worktree status"
    [ -z "$status" ] \
        || die "PX4 source has local changes (${status%%$'\n'*}); use a clean checkout or tag a commit containing the intended changes"
    submodules="$(git -C "$source" submodule status --recursive)" || die "cannot check PX4 submodules"
    if grep -q '^[-+U]' <<< "$submodules"; then
        die "PX4 submodules do not match the tagged checkout; inspect git submodule status --recursive"
    fi

    if [ -n "$PX4_VERIFIED_COMMIT" ] && { [ "$commit" != "$PX4_VERIFIED_COMMIT" ] \
        || [ "$identity" != "$PX4_VERIFIED_PACKAGE_IDENTITY" ] \
        || [ "$description" != "$PX4_VERIFIED_VERSION_DESCRIPTION" ]; }; then
        die "PX4 commit or version changed during the operation; refusing to use the build"
    fi
    PX4_VERIFIED_COMMIT="$commit"
    PX4_VERIFIED_PACKAGE_IDENTITY="$identity"
    PX4_VERIFIED_VERSION_DESCRIPTION="$description"
    PX4_VERIFIED_TAG="${tag#refs/tags/}"
    PX4_VERIFIED_VERSION="$actual_version"
    PX4_VERIFIED_BRANCH="${branch:-$(git -C "$source" symbolic-ref --quiet --short HEAD || true)}"
}

verify_px4_package() {
    local package=$1 expected_sha256="${2:-}"
    [ -f "$package" ] || die "firmware package not found: $package"
    command -v python3 >/dev/null 2>&1 || die "python3 is required to verify the .px4 package"
    python3 "$SCRIPT_DIR/scripts/firmware_artifact.py" "$package" \
        "$PX4_VERIFIED_COMMIT" "$PX4_VERIFIED_PACKAGE_IDENTITY" "$expected_sha256" \
        || die "unverified firmware: $package; rebuild for the selected tag and version"
}

verify_px4_build() {
    local package=$1 header="${1%/*}/src/lib/version/build_git_version.h"
    if ! grep -Fxq "#define PX4_GIT_VERSION_STR \"$PX4_VERIFIED_COMMIT\"" "$header" 2>/dev/null \
        || ! grep -Fxq "#define PX4_GIT_TAG_STR \"$PX4_VERIFIED_VERSION_DESCRIPTION\"" "$header" 2>/dev/null; then
        die "generated PX4 version does not match the selected commit/version; review and rebuild the board output"
    fi
    verify_px4_package "$package" "${2:-}"
}

append_px4_history() {
    local action=$1 status=$2 package=$3 digest=$4 board=$5 payload=$6
    local history="${PX4_FIRMWARE_LOG:-$SCRIPT_DIR/firmware-history.log}"
    shift 6
    python3 "$SCRIPT_DIR/scripts/firmware_artifact.py" "$payload" \
        "$PX4_VERIFIED_COMMIT" "$PX4_VERIFIED_PACKAGE_IDENTITY" "$digest" \
        --history "$history" --action "$action" --status "$status" \
        --artifact "$package" --board "$board" --tag "$PX4_VERIFIED_TAG" \
        --branch "$PX4_VERIFIED_BRANCH" --version "$PX4_VERIFIED_VERSION" "$@" \
        || die "cannot record firmware history in $history"
}

record_px4_build() (
    local package=$1 board=$2 sidecar="$1.sha256" digest temporary
    digest="$(verify_px4_build "$package")" || exit 1

    # The digest and package metadata were checked on the same bytes. Publish
    # the standard sha256sum record all at once, never a partial write.
    temporary="$(mktemp -- "$sidecar.XXXXXX")"
    trap 'rm -f -- "$temporary"' EXIT
    printf '%s  %s\n' "$digest" "${package##*/}" > "$temporary"
    append_px4_history build success "$package" "$digest" "$board" "$package" --exit-code 0
    mv -T -- "$temporary" "$sidecar"
    log "Firmware SHA-256: $digest"
    log "Checksum file: $sidecar"
)

read_px4_checksum() {
    local package=$1 sidecar="$1.sha256" digest
    local -a records=()
    [ -f "$sidecar" ] || die "missing firmware SHA-256 record: $sidecar; run build before upload"
    mapfile -t records < "$sidecar" || die "cannot read firmware SHA-256 record: $sidecar"
    [ "${#records[@]}" -eq 1 ] || die "invalid firmware SHA-256 record: $sidecar"
    digest="${records[0]%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] && [ "${records[0]}" = "$digest  ${package##*/}" ] \
        || die "invalid firmware SHA-256 record: $sidecar"
    printf '%s\n' "$digest"
}
