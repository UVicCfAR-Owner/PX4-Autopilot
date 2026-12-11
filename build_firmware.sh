#!/usr/bin/env bash
#
# build_firmware.sh - build and upload PX4 firmware for real hardware.
#
# Layout (shared with start_sitl.sh):
#
#   <root>/
#   ├── setup_px4_dev.sh
#   ├── Dockerfile
#   ├── start_sitl.sh
#   ├── build_firmware.sh
#   ├── DEVELOPMENT.md
#   ├── scripts/
#   └── PX4-Autopilot/
#
# All hardware builds and uploads use the px4_fmu-v6x_default target and the
# same Docker toolchain used for SITL.
#
# Usage:
#   ./build_firmware.sh list [pattern]
#   ./build_firmware.sh build --tag TAG --version VERSION
#   ./build_firmware.sh upload --tag TAG --version VERSION [--port DEVICE]
#   ./build_firmware.sh flash --tag TAG --version VERSION [--port DEVICE]
#   ./build_firmware.sh devices
#   ./build_firmware.sh clean [board]
#
# Environment overrides:
#   PX4_BOARD         optional board target (must be px4_fmu-v6x_default)
#   PX4_DIR           firmware checkout  (default: <script dir>/PX4-Autopilot)
#   PX4_EXPECT_TAG, PX4_EXPECT_VERSION, PX4_EXPECT_BRANCH  release checks
#   PX4_VERSION       toolchain image version (default: v1.18.0)
#   PX4_DOCKER_IMAGE  build image        (default: px4-dev-local:$PX4_VERSION)
#   CCACHE_DIR        compiler cache     (default: $HOME/.ccache)
#
# Uploading requires a USB flight controller. The upload step runs in a
# separate privileged container with /dev mounted so the PX4 bootloader is
# visible. The build itself runs in the normal unprivileged container.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly BOARD_TARGET=px4_fmu-v6x_default

PX4_VERSION="${PX4_VERSION:-v1.18.0}"
PX4_DIR="${PX4_DIR:-$SCRIPT_DIR/PX4-Autopilot}"
PX4_DIR="${PX4_DIR%/}"
PX4_DOCKER_IMAGE="${PX4_DOCKER_IMAGE:-px4-dev-local:${PX4_VERSION}}"
CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"

# Docker bind mounts require absolute paths; normalize overrides.
if command -v realpath >/dev/null 2>&1; then
    PX4_DIR="$(realpath -m "$PX4_DIR")"
    CCACHE_DIR="$(realpath -m "$CCACHE_DIR")"
fi

log()  { printf '\033[1;34m[px4]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[px4]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[px4] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

need_docker() {
    command -v docker >/dev/null 2>&1 || die "docker is not installed"
    docker info >/dev/null 2>&1 || die "docker daemon not running or no permission"
}

require_checkout() {
    [ -d "$PX4_DIR/.git" ] \
        || die "PX4 source not found at $PX4_DIR. Run ./start_sitl.sh setup first."
    [ -f "$PX4_DIR/boards/px4/fmu-v6x/default.px4board" ] \
        || die "PX4 source at $PX4_DIR does not provide $BOARD_TARGET"
}

validate_board_target() {
    [ "$1" = "$BOARD_TARGET" ] \
        || die "unsupported board target '$1'; only $BOARD_TARGET is supported"
}

validate_board_args() {
    validate_board_target "${PX4_BOARD:-$BOARD_TARGET}"
    case "${1:-}" in
        --board)
            [ "$#" -ge 2 ] || die "--board requires a target"
            shift
            ;;
        -*) die "unknown option '$1'" ;;
    esac
    [ "$#" -le 1 ] || die "unexpected argument '$2'"
    [ "$#" -eq 0 ] || validate_board_target "$1"
}

# ---------------------------------------------------------------------------
# Containers
# ---------------------------------------------------------------------------
docker_build() {
    require_checkout
    need_docker
    mkdir -p "$CCACHE_DIR"

    local tty=()
    [ -t 0 ] && [ -t 1 ] && tty=(-it)

    log "Running in $PX4_DOCKER_IMAGE"
    docker run --rm "${tty[@]}" \
        --init \
        --user "$(id -u):$(id -g)" \
        -e HOME=/tmp \
        -e CCACHE_DIR="$CCACHE_DIR" \
        -v "$PX4_DIR:$PX4_DIR" \
        -v "$CCACHE_DIR:$CCACHE_DIR" \
        -w "$PX4_DIR" \
        "$PX4_DOCKER_IMAGE" \
        bash -lc "$1"
}

docker_upload() {
    require_checkout
    need_docker
    mkdir -p "$CCACHE_DIR"

    local tty=()
    [ -t 0 ] && [ -t 1 ] && tty=(-it)

    # The PX4 bootloader and normal firmware both appear as USB serial
    # devices. Passing the host groups lets the container user open them.
    local group_args=()
    local group gid
    for group in dialout plugdev; do
        gid="$(getent group "$group" 2>/dev/null | cut -d: -f3 || true)"
        if [ -n "$gid" ]; then
            group_args+=(--group-add "$gid")
        fi
    done

    local udev_args=()
    [ -d /run/udev ] && udev_args=(-v /run/udev:/run/udev:ro)

    log "Running USB upload container ($PX4_DOCKER_IMAGE)"
    docker run --rm "${tty[@]}" \
        --init \
        --privileged \
        --network host \
        --user "$(id -u):$(id -g)" \
        "${group_args[@]}" \
        -e HOME=/tmp \
        -e CCACHE_DIR="$CCACHE_DIR" \
        -v "$PX4_DIR:$PX4_DIR" \
        -v "$CCACHE_DIR:$CCACHE_DIR" \
        -v /dev:/dev \
        "${udev_args[@]}" \
        -w "$PX4_DIR" \
        "$PX4_DOCKER_IMAGE" \
        bash -lc "$1"
}

# ---------------------------------------------------------------------------
# Build / upload helpers
# ---------------------------------------------------------------------------
report_firmware() {
    local fw ext found=0
    for ext in px4 bin elf; do
        fw="$PX4_DIR/build/$BOARD_TARGET/$BOARD_TARGET.$ext"
        if [ -f "$fw" ]; then
            log "  $fw ($(du -h "$fw" | cut -f1))"
            found=1
        fi
    done

    if [ "$found" -eq 0 ]; then
        warn "No firmware artifacts found under $PX4_DIR/build/$BOARD_TARGET"
    fi
}

has_serial_device() {
    compgen -G '/dev/ttyACM*' >/dev/null 2>&1 && return 0
    compgen -G '/dev/ttyUSB*' >/dev/null 2>&1 && return 0
    compgen -G '/dev/serial/by-id/*' >/dev/null 2>&1 && return 0
    return 1
}

upload_verified_firmware() (
    local package=$1 digest=$2 uploader=$3 port=$4 force=$5 snapshot operation rc=0
    local -a args=(python3 "$uploader")

    # Give the uploader a private snapshot and verify that exact file. Never
    # call a Make upload target, which could regenerate the package.
    snapshot="$(mktemp --suffix=.px4 "${package%/*}/.verified-upload.XXXXXX")"
    trap 'rm -f -- "$snapshot"' EXIT
    cp -- "$package" "$snapshot"
    verify_px4_package "$snapshot" "$digest" >/dev/null

    [ "$force" -eq 0 ] || args+=(--force)
    [ -z "$port" ] || args+=(--port "$port")
    args+=("$snapshot")
    operation="${snapshot##*/}"
    append_px4_history upload started "$package" "$digest" "$BOARD_TARGET" "$snapshot" \
        --operation-id "$operation"
    log "Uploading verified $package (${port:-USB auto-detect}, SHA-256 $digest)"
    docker_upload "exec $(printf '%q ' "${args[@]}")" || rc=$?
    if [ "$rc" -eq 0 ]; then
        append_px4_history upload success "$package" "$digest" "$BOARD_TARGET" "$snapshot" \
            --operation-id "$operation" --exit-code 0
    else
        append_px4_history upload failed "$package" "$digest" "$BOARD_TARGET" "$snapshot" \
            --operation-id "$operation" --exit-code "$rc"
    fi
    return "$rc"
)

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_list() {
    [ "$#" -le 1 ] || die "usage: $0 list [pattern]"
    if [[ "$BOARD_TARGET" == *"${1:-}"* ]]; then
        printf '%s\n' "$BOARD_TARGET"
    fi
}

cmd_firmware() {
    local action=$1
    shift
    local board="" port="" force=0 uploader=""
    local tag="${PX4_EXPECT_TAG:-}" version="${PX4_EXPECT_VERSION:-}" branch="${PX4_EXPECT_BRANCH:-}"
    local package="$PX4_DIR/build/$BOARD_TARGET/$BOARD_TARGET.px4"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --board)
                [ "$#" -ge 2 ] || die "--board requires a target"
                [ -z "$board" ] || die "board target specified more than once"
                validate_board_target "$2"
                board="$2"
                shift 2
                ;;
            --tag|--version|--branch)
                [ "$#" -ge 2 ] && [[ -n "$2" && "$2" != -* ]] || die "$1 requires a value"
                case "$1" in
                    --tag) tag="$2" ;;
                    --version) version="$2" ;;
                    --branch) branch="$2" ;;
                esac
                shift 2
                ;;
            --port)
                [ "$action" = upload ] || die "--port is only supported with upload/flash"
                [ "$#" -ge 2 ] && [[ -n "$2" && "$2" != -* ]] \
                    || die "--port requires a device (for example /dev/ttyACM0)"
                port="$2"
                shift 2
                ;;
            --force)
                [ "$action" = upload ] || die "--force is only supported with upload/flash"
                force=1
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            -*)
                die "unknown option '$1'"
                ;;
            *)
                [ -z "$board" ] || die "board target specified more than once"
                validate_board_target "$1"
                board="$1"
                shift
                ;;
        esac
    done

    validate_board_target "${PX4_BOARD:-$BOARD_TARGET}"
    [ -n "$tag" ] && [ -n "$version" ] || die "$action requires --tag and --version"
    require_checkout
    command -v python3 >/dev/null 2>&1 || die "install python3 on the host to verify .px4 packages"
    # shellcheck source=scripts/verify_px4_firmware.sh
    source "$SCRIPT_DIR/scripts/verify_px4_firmware.sh"
    verify_px4_source "$PX4_DIR" "$tag" "$version" "$branch"
    log "Verified source: tag $tag, version ${version#v}, commit $PX4_VERIFIED_COMMIT"

    if [ "$action" = build ]; then
        log "Building $BOARD_TARGET"
        rm -f -- "$package.sha256"
        docker_build "make $BOARD_TARGET"
        verify_px4_source "$PX4_DIR" "$tag" "$version" "$branch"
        record_px4_build "$package" "$BOARD_TARGET"
        report_firmware
        return
    fi

    local digest
    digest="$(read_px4_checksum "$package")" || exit 1
    verify_px4_build "$package" "$digest" >/dev/null

    if [ -f "$PX4_DIR/Tools/px4_uploader.py" ]; then
        uploader=Tools/px4_uploader.py
    elif [ -f "$PX4_DIR/Tools/px_uploader.py" ]; then
        uploader=Tools/px_uploader.py
        [ -n "$port" ] || die "this PX4 uploader requires --port (for example /dev/ttyACM0)"
    else
        die "no supported PX4 uploader found in $PX4_DIR/Tools"
    fi
    if [ -n "$port" ]; then
        case "$port" in
            *'*'*|*,*) ;; # Let the uploader expand a glob/list.
            *) [ -e "$port" ] || die "serial port not found: $port" ;;
        esac
    else
        has_serial_device \
            || die "no USB serial device found. Connect the flight controller first, or pass --port /dev/ttyACM0. Run '$0 devices' to inspect."
    fi
    upload_verified_firmware "$package" "$digest" "$uploader" "$port" "$force"
}

cmd_devices() {
    need_docker

    echo "Serial devices:"
    local found=0 pattern
    for pattern in /dev/ttyACM* /dev/ttyUSB*; do
        if [ -e "$pattern" ]; then
            ls -l "$pattern"
            found=1
        fi
    done
    [ "$found" -eq 1 ] || echo "  none"

    echo
    echo "/dev/serial/by-id:"
    if [ -d /dev/serial/by-id ]; then
        ls -l /dev/serial/by-id 2>/dev/null || true
    else
        echo "  none"
    fi

    echo
    echo "User groups: $(id -nG)"
    echo "Board target: $BOARD_TARGET"

    if command -v lsusb >/dev/null 2>&1; then
        echo
        echo "PX4-like USB devices:"
        lsusb 2>/dev/null \
            | grep -Ei 'px4|pixhawk|3d robotics|holybro|matek|cuav|auterion|ark|proficnc|bitcraze|gumstix' \
            || echo "  none detected"
    fi
}

cmd_clean() {
    validate_board_args "$@"
    require_checkout
    log "Removing $PX4_DIR/build/$BOARD_TARGET"
    rm -rf "$PX4_DIR/build/$BOARD_TARGET"
}

usage() {
    cat <<EOF
PX4 firmware build/upload (Docker, $PX4_VERSION)

  $0 list [pattern]       show the supported board target
  $0 build --tag TAG --version VERSION        build, verify, and record SHA-256
  $0 upload --tag TAG --version VERSION       verify and upload an existing build
  $0 flash --tag TAG --version VERSION        alias for upload
  $0 devices              show serial/USB devices and group info
  $0 clean [board]        remove the FMUv6X build directory

Board selection:
  Only $BOARD_TARGET is supported. Omit the board argument, or
  pass that exact target positionally, with --board, or via PX4_BOARD.

Release checks for build/upload/flash:
  --tag TAG               required: PX4 source HEAD must be this exact Git tag
  --version VERSION       required: PX4 version (e.g. 1.18.0 or 1.18.0-1.0.0)
  --branch BRANCH         optional: the tag must be in this branch's history
                          (e.g. origin/CfAR-1.18.0-Condor; fetch it first)

Upload options:
  --port DEVICE           use a specific port (for example /dev/ttyACM0)
  --force                 pass --force to the uploader; release and SHA-256 checks still run

Build writes a .px4.sha256 record next to the firmware after verification.
Upload requires that record and never recompiles or rewrites it.

Examples:
  $0 list
  $0 build --tag v1.18.0 --version 1.18.0
  $0 upload --tag v1.18.0 --version 1.18.0 --port /dev/ttyACM0

Environment overrides:
  PX4_BOARD         optional explicit target (must be $BOARD_TARGET)
  PX4_EXPECT_TAG, PX4_EXPECT_VERSION, PX4_EXPECT_BRANCH
                    defaults for --tag, --version, and --branch
  PX4_FIRMWARE_LOG   firmware history log path (default: <script dir>/firmware-history.log)
  PX4_DIR           firmware checkout    (default: <script dir>/PX4-Autopilot)
  PX4_VERSION       toolchain image version (default: v1.18.0)
  PX4_DOCKER_IMAGE  build image          (default: px4-dev-local:\$PX4_VERSION)
  CCACHE_DIR        ccache location       (default: \$HOME/.ccache)

Upload runs in a separate privileged container with /dev mounted so the PX4
bootloader is visible. The build itself runs in the normal unprivileged
container. Connect the flight controller by USB before using upload/flash.
EOF
}

case "${1:-}" in
    list|boards)    shift; cmd_list "$@" ;;
    build)          shift; cmd_firmware build "$@" ;;
    upload|flash)   shift; cmd_firmware upload "$@" ;;
    devices|usb)    cmd_devices ;;
    clean)          shift; cmd_clean "$@" ;;
    ""|-h|--help|help) usage ;;
    *) die "unknown command '$1' (try: $0 --help)" ;;
esac
