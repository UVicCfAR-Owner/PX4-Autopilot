#!/usr/bin/env bash
#
# Bootstrap this PX4 development workspace from a clean Ubuntu/Debian host.
#
# Default workflow:
#   1. Install host packages (Docker, Git, GDB, OpenOCD, DFU, USB/network tools)
#      and remove ModemManager/brltty, which grab USB serial devices.
#   2. Add the user to docker, dialout, and plugdev.
#   3. Populate missing workspace scripts, Dockerfile, and documentation.
#   4. Clone PX4 with submodules and prepare it for SITL or a tagged build.
#   5. Set up Miniconda3 and a host Python environment with PX4 requirements.
#   6. Build the local Docker image on top of the official px4io/px4-dev base.
#   7. Verify compilers, Python dependencies, USB tools, and debuggers.
#   8. Compile px4_sitl_default and optionally px4_fmu-v6x_default with --board.
#
# This script can be copied by itself or piped from curl. Missing workspace
# files are downloaded from PX4_Dev_Setup in UVicCfAR-Owner/PX4-Autopilot.
# When piped, the current directory becomes the workspace.
#
# Run this script as your normal user; it invokes sudo only for host package
# installation, Docker service setup, and group membership.
#
set -euo pipefail

log()  { printf '\033[1;34m[px4-setup]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[px4-setup]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[px4-setup] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# When piped from stdin there is no BASH_SOURCE file; use the current directory.
_self="${BASH_SOURCE[0]:-$0}"
if [ -f "$_self" ]; then
    SCRIPT_DIR="$(cd "$(dirname "$_self")" && pwd)"
else
    SCRIPT_DIR="$PWD"
fi
unset _self
[ -w "$SCRIPT_DIR" ] || die "workspace directory is not writable: $SCRIPT_DIR"

readonly DEFAULT_WORKSPACE_REF=PX4_Dev_Setup
PX4_WORKSPACE_REF="${PX4_WORKSPACE_REF:-$DEFAULT_WORKSPACE_REF}"
PX4_WORKSPACE_URL="${PX4_WORKSPACE_URL:-https://raw.githubusercontent.com/UVicCfAR-Owner/PX4-Autopilot/$PX4_WORKSPACE_REF}"
PX4_VERSION="${PX4_VERSION:-v1.18.0}"
readonly OFFICIAL_PX4_REPOSITORY=https://github.com/PX4/PX4-Autopilot.git
readonly CONDOR_PX4_REPOSITORY=https://github.com/UVicCfAR-Owner/PX4-Autopilot.git
readonly CONDOR_BRANCH=CfAR-1.18.0-Condor
readonly CONDOR_BASE_TAG=v1.18.0
SOURCE_CHOICE="${PX4_SOURCE:-}"
PX4_REPOSITORY="${PX4_REPOSITORY:-}"
PX4_DIR="${PX4_DIR:-$SCRIPT_DIR/PX4-Autopilot}"
PX4_DIR="$(realpath -m -- "${PX4_DIR%/}")"
[[ "$PX4_DIR" != *:* ]] || die "PX4_DIR must not contain ':' (breaks docker -v): $PX4_DIR"
PX4_DOCKER_IMAGE="${PX4_DOCKER_IMAGE:-px4-dev-local:${PX4_VERSION}}"
PX4_BASE_IMAGE="${PX4_BASE_IMAGE:-px4io/px4-dev:${PX4_VERSION}}"
CCACHE_DIR="$(realpath -m -- "${CCACHE_DIR:-$HOME/.ccache}")"
[[ "$CCACHE_DIR" != *:* ]] || die "CCACHE_DIR must not contain ':' (breaks docker -v): $CCACHE_DIR"

_default_jobs="$(nproc 2>/dev/null || printf '4')"
[ "$_default_jobs" -le 8 ] || _default_jobs=8
PX4_CLONE_JOBS="${PX4_CLONE_JOBS:-$_default_jobs}"
unset _default_jobs

MINICONDA_DIR="${MINICONDA_DIR:-$HOME/miniconda3}"
MINICONDA_DIR="${MINICONDA_DIR%/}"
MINICONDA_URL="${MINICONDA_URL:-}"
MINICONDA_SHA256="${MINICONDA_SHA256:-}"
CONDA_ENV_NAME="${CONDA_ENV_NAME:-px4}"
CONDA_PYTHON_VERSION="${CONDA_PYTHON_VERSION:-3.12}"

SKIP_HOST_INSTALL=0
SKIP_CONDA=0
SKIP_IMAGE_BUILD=0
SKIP_SMOKE_BUILD=0
FILES_ONLY=0
NO_CACHE=0
PULL_BASE=0
INSTALL_GAZEBO=0
BUILD_HARDWARE=0
readonly BOARD_TARGET=px4_fmu-v6x_default
EXPECTED_TAG="${PX4_EXPECT_TAG:-}"
EXPECTED_VERSION="${PX4_EXPECT_VERSION:-}"
EXPECTED_BRANCH="${PX4_EXPECT_BRANCH:-}"

declare -a DOCKER=()
DOCKER_NEEDS_SUDO=0
NEEDS_RELOGIN=0

# Files the setup cannot work without, and files that only improve convenience.
WORKSPACE_REQUIRED=(
    Dockerfile
    start_sitl.sh
    build_firmware.sh
    scripts/verify_px4_firmware.sh
    scripts/firmware_artifact.py
)
WORKSPACE_OPTIONAL=(
    .gitignore
    .gitattributes
    .dockerignore
    README.md
    DEVELOPMENT.md
)

usage() {
    cat <<EOF
PX4 development environment bootstrap

Usage: $0 [options]

Options:
  --source official|condor
                        choose the PX4 source without an interactive prompt
  --board $BOARD_TARGET
                        also compile verified FMUv6X firmware after SITL
  --tag TAG             expected exact PX4 Git tag for --board (required)
  --version VERSION     expected PX4 version for --board (required)
  --branch BRANCH       optionally verify the tag is in a branch's history
  --files-only          populate missing workspace files, then exit
  --skip-host-install   use the already-installed host packages
  --skip-conda          skip the host Miniconda3/Python environment setup
  --skip-image-build    reuse the existing local Docker image
  --skip-smoke-build    do not compile px4_sitl_default
  --pull-base           always pull the base image, even if present locally
  --gazebo              include Gazebo Harmonic in the development image
  --no-cache            rebuild every Dockerfile layer
  -h, --help            show this help

Environment overrides:
  PX4_WORKSPACE_REF     workspace files ref      (default: $DEFAULT_WORKSPACE_REF; use a tag or
                        commit SHA to pin the scripts that get downloaded)
  PX4_WORKSPACE_URL     base URL for missing workspace files
  PX4_VERSION           toolchain image version and default SITL ref (v1.18.0)
  PX4_SOURCE            official or condor (same as --source)
  PX4_REPOSITORY        custom repository URL (instead of --source)
  PX4_DIR               checkout path (default: <script>/PX4-Autopilot)
  PX4_DOCKER_IMAGE      local image tag          (default: px4-dev-local:\$PX4_VERSION)
  PX4_BASE_IMAGE        official PX4 dev image   (default: px4io/px4-dev:\$PX4_VERSION)
  CCACHE_DIR            compiler cache           (default: \$HOME/.ccache)
  PX4_CLONE_JOBS        submodule checkout jobs  (default: min(CPU count, 8))
  PX4_BOARD             set to $BOARD_TARGET to compile FMUv6X
  PX4_EXPECT_TAG, PX4_EXPECT_VERSION, PX4_EXPECT_BRANCH
                        defaults for --tag, --version, and --branch
  PX4_FIRMWARE_LOG      firmware history log path (default: <script dir>/firmware-history.log)
  MINICONDA_DIR         Miniconda3 install path  (default: \$HOME/miniconda3)
  MINICONDA_URL         Miniconda3 installer URL (default: latest for this CPU)
  MINICONDA_SHA256      expected installer SHA256; strongly recommended
  CONDA_ENV_NAME        host Python environment  (default: px4)
  CONDA_PYTHON_VERSION  environment Python       (default: 3.12)

Examples:
  $0
  $0 --source condor
  $0 --files-only
  $0 --board $BOARD_TARGET --tag v1.18.0 --version 1.18.0
  $0 --skip-host-install --skip-smoke-build
EOF
}

validate_board_target() {
    [ "$1" = "$BOARD_TARGET" ] \
        || die "unsupported board target '$1'; only $BOARD_TARGET is supported"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --source)
            [ "$#" -ge 2 ] && [ -n "$2" ] || die "--source requires official or condor"
            SOURCE_CHOICE="$2"
            shift 2
            ;;
        --board)
            [ "$#" -ge 2 ] || die "--board requires a target"
            validate_board_target "$2"
            BUILD_HARDWARE=1
            shift 2
            ;;
        --tag|--version|--branch)
            [ "$#" -ge 2 ] && [[ -n "$2" && "$2" != -* ]] || die "$1 requires a value"
            case "$1" in
                --tag) EXPECTED_TAG="$2" ;;
                --version) EXPECTED_VERSION="$2" ;;
                --branch) EXPECTED_BRANCH="$2" ;;
            esac
            shift 2
            ;;
        --skip-host-install)
            SKIP_HOST_INSTALL=1
            shift
            ;;
        --skip-conda)
            SKIP_CONDA=1
            shift
            ;;
        --files-only)
            FILES_ONLY=1
            shift
            ;;
        --skip-image-build)
            SKIP_IMAGE_BUILD=1
            shift
            ;;
        --skip-smoke-build)
            SKIP_SMOKE_BUILD=1
            shift
            ;;
        --pull-base)
            PULL_BASE=1
            shift
            ;;
        --gazebo)
            INSTALL_GAZEBO=1
            shift
            ;;
        --no-cache)
            NO_CACHE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option '$1' (try: $0 --help)"
            ;;
    esac
done

if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
    die "run this script as '$SUDO_USER' without sudo; it requests sudo only when needed"
fi

if [ -n "${PX4_BOARD:-}" ]; then
    validate_board_target "$PX4_BOARD"
    BUILD_HARDWARE=1
fi
case "$SOURCE_CHOICE" in
    ''|official|condor) ;;
    *) die "unknown PX4 source '$SOURCE_CHOICE'; choose official or condor" ;;
esac
if [ -n "$SOURCE_CHOICE" ] && [ -n "$PX4_REPOSITORY" ]; then
    die "use --source/PX4_SOURCE or PX4_REPOSITORY, not both"
fi
if [ "$BUILD_HARDWARE" -eq 1 ] && [ "$FILES_ONLY" -eq 0 ]; then
    [ -n "$EXPECTED_TAG" ] && [ -n "$EXPECTED_VERSION" ] \
        || die "hardware firmware requires --tag and --version with --board"
fi

as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        die "sudo is required to install host dependencies"
    fi
}

install_host_dependencies() {
    [ "$(uname -s)" = Linux ] || die "automatic host setup supports Linux only"
    [ -r /etc/os-release ] || die "cannot identify the host distribution"

    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-} ${ID_LIKE:-}" in
        *ubuntu*|*debian*) ;;
        *)
            die "automatic package installation supports Ubuntu/Debian. Install Docker and Git manually, then use --skip-host-install."
            ;;
    esac

    log "Installing host development dependencies"
    as_root apt-get update
    local packages=(
        build-essential
        ca-certificates
        curl
        dfu-util
        gdb
        gdb-multiarch
        git
        iproute2
        lsof
        openocd
        python3
        usbutils
    )
    [ "$INSTALL_GAZEBO" -eq 0 ] || packages+=(xauth)
    # Do not install docker.io over an existing Docker CE/Desktop package.
    if ! command -v docker >/dev/null 2>&1; then
        packages+=(docker.io)
        # Without buildx, 'docker build' uses the deprecated legacy builder.
        if apt-cache show docker-buildx >/dev/null 2>&1; then
            packages+=(docker-buildx)
        fi
    fi
    as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        "${packages[@]}"

    # ModemManager and brltty claim USB serial devices (/dev/ttyACM*, CP210x,
    # FTDI), which breaks flashing and MAVLink serial links. PX4's own Ubuntu
    # setup removes ModemManager for the same reason.
    log "Removing ModemManager and brltty (they interfere with USB serial links)"
    as_root env DEBIAN_FRONTEND=noninteractive apt-get remove -y modemmanager brltty \
        || warn "could not remove modemmanager/brltty; remove them manually if flashing fails"

    if command -v systemctl >/dev/null 2>&1; then
        as_root systemctl enable --now docker || warn "systemd could not start Docker"
    elif command -v service >/dev/null 2>&1; then
        as_root service docker start || warn "service could not start Docker"
    fi

    local dev_user="${SUDO_USER:-${USER:-$(id -un)}}"
    if [ "$dev_user" != root ]; then
        local group
        for group in docker dialout plugdev; do
            getent group "$group" >/dev/null 2>&1 || as_root groupadd "$group"
            if ! id -nG "$dev_user" | tr ' ' '\n' | grep -qx "$group"; then
                NEEDS_RELOGIN=1
            fi
        done
        # The package install may have outlasted the sudo timestamp.
        if [ "$(id -u)" -ne 0 ]; then sudo -v; fi
        as_root usermod -aG docker,dialout,plugdev "$dev_user"
    fi
}

is_optional_file() {
    local f
    for f in "${WORKSPACE_OPTIONAL[@]}"; do
        if [ "$f" = "$1" ]; then return 0; fi
    done
    return 1
}

install_workspace_files() (
    # Stage every missing file before installing any of them, so an interrupted
    # download can be retried. Existing workspace files may contain local edits.
    local files=("${WORKSPACE_REQUIRED[@]}" "${WORKSPACE_OPTIONAL[@]}")
    local missing=() fetched=() file
    for file in "${files[@]}"; do
        if [ ! -e "$SCRIPT_DIR/$file" ] && [ ! -L "$SCRIPT_DIR/$file" ]; then
            missing+=("$file")
        fi
    done

    if [ "${#missing[@]}" -gt 0 ]; then
        command -v curl >/dev/null 2>&1 \
            || die "curl is required to download workspace files; install curl or run the full setup"

        if [ "$PX4_WORKSPACE_REF" = "$DEFAULT_WORKSPACE_REF" ]; then
            warn "Downloading workspace scripts from the moving '$PX4_WORKSPACE_REF' branch; set PX4_WORKSPACE_REF to a tag or commit SHA to pin them"
        fi

        local staging
        staging="$(mktemp -d "${TMPDIR:-/tmp}/px4-setup.XXXXXX")"
        trap 'rm -rf "$staging"' EXIT

        for file in "${missing[@]}"; do
            log "Downloading workspace file: $file"
            mkdir -p "$staging/$(dirname "$file")"
            if curl --fail --location --silent --show-error --retry 3 \
                --connect-timeout 15 --max-time 120 \
                "${PX4_WORKSPACE_URL%/}/$file" --output "$staging/$file"; then
                fetched+=("$file")
            elif is_optional_file "$file"; then
                warn "optional file not available, skipping: $file"
            else
                die "could not download required file $file from $PX4_WORKSPACE_URL"
            fi
        done

        for file in "${fetched[@]}"; do
            mkdir -p "$SCRIPT_DIR/$(dirname "$file")"
            mv "$staging/$file" "$SCRIPT_DIR/$file"
        done
    fi

    chmod +x "$SCRIPT_DIR/start_sitl.sh" "$SCRIPT_DIR/build_firmware.sh"
    log "Workspace files are ready at $SCRIPT_DIR"
)

select_docker_command() {
    command -v docker >/dev/null 2>&1 || die "docker is not installed"

    if docker info >/dev/null 2>&1; then
        DOCKER=(docker)
    elif [ "$(id -u)" -eq 0 ]; then
        die "Docker daemon is not running"
    elif command -v sudo >/dev/null 2>&1 && sudo docker info >/dev/null 2>&1; then
        DOCKER=(sudo docker)
        DOCKER_NEEDS_SUDO=1
    else
        die "Docker daemon is unavailable. Start it and verify with: docker info"
    fi
}

select_px4_source() {
    [ -z "$PX4_REPOSITORY" ] || return 0

    if [ -z "$SOURCE_CHOICE" ] && [ ! -d "$PX4_DIR/.git" ] && [ -t 0 ]; then
        printf '\nChoose the PX4 source to download:\n  1) Official PX4 %s (PX4/PX4-Autopilot)\n  2) Condor custom build (%s, UVicCfAR-Owner/PX4-Autopilot)\n' \
            "$PX4_VERSION" "$CONDOR_BRANCH" >&2
        local answer
        while [ -z "$SOURCE_CHOICE" ]; do
            printf 'Source [1/2, default 1]: ' >&2
            IFS= read -r answer || die "source selection canceled; use --source official or --source condor"
            case "$answer" in
                ''|1|official) SOURCE_CHOICE=official ;;
                2|condor) SOURCE_CHOICE=condor ;;
                *) warn "enter 1 for official PX4 or 2 for Condor" ;;
            esac
        done
    fi

    if [ "$SOURCE_CHOICE" = condor ]; then
        PX4_REPOSITORY="$CONDOR_PX4_REPOSITORY"
        EXPECTED_BRANCH="${EXPECTED_BRANCH:-refs/remotes/origin/$CONDOR_BRANCH}"
    else
        PX4_REPOSITORY="$OFFICIAL_PX4_REPOSITORY"
    fi
}

github_repo_key() {
    local url="${1,,}"
    url="${url%/}"
    url="${url%.git}"
    case "$url" in
        https://github.com/*) url="${url#https://github.com/}" ;;
        git@github.com:*) url="${url#git@github.com:}" ;;
        ssh://git@github.com/*) url="${url#ssh://git@github.com/}" ;;
    esac
    printf '%s\n' "$url"
}

clone_condor_source() {
    local branch_ref="refs/remotes/origin/$CONDOR_BRANCH" tag_ref commit

    log "Cloning $CONDOR_BRANCH from $PX4_REPOSITORY into $PX4_DIR"
    git clone --branch "$CONDOR_BRANCH" --single-branch --filter=blob:none \
        -- "$PX4_REPOSITORY" "$PX4_DIR"
    log "Fetching the official $CONDOR_BASE_TAG tag for PX4 version detection"
    git -C "$PX4_DIR" fetch --no-tags "$OFFICIAL_PX4_REPOSITORY" tag "$CONDOR_BASE_TAG"
    git -C "$PX4_DIR" merge-base --is-ancestor "refs/tags/$CONDOR_BASE_TAG" "$branch_ref" \
        || die "$CONDOR_BRANCH is not based on official $CONDOR_BASE_TAG"

    if [ "$BUILD_HARDWARE" -eq 1 ]; then
        tag_ref="refs/tags/${EXPECTED_TAG#refs/tags/}"
        git -C "$PX4_DIR" show-ref --verify --quiet "$tag_ref" \
            || die "tag '$EXPECTED_TAG' not found; fetch or create the Condor firmware tag first"
        commit="$(git -C "$PX4_DIR" rev-parse --verify "$tag_ref^{commit}" 2>/dev/null)" \
            || die "tag '$EXPECTED_TAG' does not point to a PX4 commit"
        git -C "$PX4_DIR" merge-base --is-ancestor "$commit" "$branch_ref" \
            || die "tag '$EXPECTED_TAG' is not in $CONDOR_BRANCH history"
        git -C "$PX4_DIR" switch --detach "$commit"
    fi
    git -C "$PX4_DIR" submodule update --init --recursive --depth 1 --jobs "$PX4_CLONE_JOBS"
}

checkout_source() {
    command -v git >/dev/null 2>&1 || die "git is not installed"
    local source_ref="$PX4_VERSION" base_ref="$PX4_VERSION" origin
    if [ "$BUILD_HARDWARE" -eq 1 ]; then
        source_ref="${EXPECTED_TAG#refs/tags/}"
        git check-ref-format "refs/tags/$source_ref" || die "invalid tag '$EXPECTED_TAG'"
    fi

    if [ -d "$PX4_DIR/.git" ]; then
        if [ -n "$SOURCE_CHOICE" ]; then
            origin="$(git -C "$PX4_DIR" config --get remote.origin.url || true)"
            [ "$(github_repo_key "$origin")" = "$(github_repo_key "$PX4_REPOSITORY")" ] \
                || die "existing checkout at $PX4_DIR is not from $PX4_REPOSITORY; choose a different PX4_DIR"
        fi
        if [ "$BUILD_HARDWARE" -eq 1 ]; then
            log "Using existing PX4 checkout without changing its refs or submodules"
            return 0
        fi
        [ "$SOURCE_CHOICE" != condor ] || base_ref="refs/tags/$CONDOR_BASE_TAG"
        if ! git -C "$PX4_DIR" merge-base --is-ancestor -- "$base_ref" HEAD 2>/dev/null; then
            local current
            current="$(git -C "$PX4_DIR" describe --tags --always 2>/dev/null || printf 'unknown')"
            die "existing PX4 checkout at $PX4_DIR ($current) is not based on '$base_ref'. Keep it intact and set PX4_DIR to a fresh path."
        fi
        log "Using existing PX4 checkout at $PX4_DIR (local changes are preserved)"
        git -C "$PX4_DIR" submodule sync --recursive
        git -C "$PX4_DIR" submodule update --init --recursive --jobs "$PX4_CLONE_JOBS"
        return 0
    fi

    if [ "$SOURCE_CHOICE" = condor ]; then
        clone_condor_source
        return
    fi
    log "Cloning PX4 $source_ref from $PX4_REPOSITORY into $PX4_DIR"
    git clone --branch "$source_ref" --depth 1 --recurse-submodules --shallow-submodules \
        --jobs "$PX4_CLONE_JOBS" -- "$PX4_REPOSITORY" "$PX4_DIR"
}

setup_conda_env() (
    [ "$(uname -s)" = Linux ] || die "Miniconda3 setup supports Linux only"
    [[ "$MINICONDA_DIR" = /* ]] || die "MINICONDA_DIR must be an absolute path"
    if ! [[ "$CONDA_ENV_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        || [ "$CONDA_ENV_NAME" = base ] || [ "$CONDA_ENV_NAME" = root ]; then
        die "invalid conda environment name '$CONDA_ENV_NAME'"
    fi

    local requirements="$PX4_DIR/Tools/setup/requirements.txt"
    [ -f "$requirements" ] || die "PX4 Python requirements not found: $requirements"

    local conda_bin="$MINICONDA_DIR/bin/conda"
    if [ ! -x "$conda_bin" ]; then
        if [ -e "$MINICONDA_DIR" ] || [ -L "$MINICONDA_DIR" ]; then
            die "$MINICONDA_DIR exists but has no executable bin/conda; choose another MINICONDA_DIR"
        fi
        command -v curl >/dev/null 2>&1 || die "curl is required to install Miniconda3"

        local arch staging url
        arch="$(uname -m)"
        case "$arch" in
            x86_64|aarch64) ;;
            *) die "Miniconda3 installer is unavailable for Linux $arch" ;;
        esac
        url="${MINICONDA_URL:-https://repo.anaconda.com/miniconda/Miniconda3-latest-Linux-$arch.sh}"

        staging="$(mktemp -d "${TMPDIR:-/tmp}/px4-setup.XXXXXX")"
        trap 'rm -rf "$staging"' EXIT

        log "Downloading Miniconda3 installer"
        curl --fail --location --silent --show-error --retry 3 \
            --connect-timeout 15 --max-time 900 \
            "$url" --output "$staging/miniconda.sh" \
            || die "could not download the Miniconda3 installer"

        if [ -n "$MINICONDA_SHA256" ]; then
            printf '%s  %s\n' "$MINICONDA_SHA256" "$staging/miniconda.sh" \
                | sha256sum --check --status \
                || die "Miniconda3 installer SHA256 mismatch"
            log "Miniconda3 installer checksum verified"
        else
            warn "MINICONDA_SHA256 not set; installer integrity is not verified (set MINICONDA_URL and MINICONDA_SHA256 to pin it)"
        fi

        log "Installing Miniconda3 into $MINICONDA_DIR"
        mkdir -p "$(dirname "$MINICONDA_DIR")"
        bash "$staging/miniconda.sh" -b -p "$MINICONDA_DIR" \
            || die "Miniconda3 installation failed"
    else
        log "Using existing Miniconda3 at $MINICONDA_DIR"
    fi

    local env_dir="$MINICONDA_DIR/envs/$CONDA_ENV_NAME" conda_action=create
    if [ -f "$env_dir/conda-meta/history" ]; then
        conda_action=install
    elif [ -e "$env_dir" ] || [ -L "$env_dir" ]; then
        die "$env_dir exists but is not a conda environment"
    fi

    log "Preparing conda environment '$CONDA_ENV_NAME' (Python $CONDA_PYTHON_VERSION)"
    # Use an explicit channel so provisioning does not depend on default channels.
    "$conda_bin" "$conda_action" --yes --prefix "$env_dir" \
        --override-channels --channel conda-forge "python=$CONDA_PYTHON_VERSION" pip \
        || die "could not prepare the conda environment '$CONDA_ENV_NAME'"

    log "Installing PX4 Python requirements into '$CONDA_ENV_NAME'"
    "$conda_bin" run --no-capture-output --prefix "$env_dir" \
        python -m pip install --disable-pip-version-check -r "$requirements" \
        || die "could not install PX4 Python requirements into '$CONDA_ENV_NAME'"

    log "Verifying the host Python environment"
    "$conda_bin" run --no-capture-output --prefix "$env_dir" \
        python -c 'import jinja2, kconfiglib, lxml, serial, yaml; print("Conda Python modules: jinja2 kconfiglib lxml pyserial yaml OK")' \
        || die "the conda environment is missing essential PX4 Python modules"

    log "Initializing conda for Bash"
    "$conda_bin" init bash || die "could not initialize conda for Bash"
    # Keep the conda 'base' Python off PATH in new shells so it cannot leak
    # into PX4 host builds; use 'conda activate $CONDA_ENV_NAME' explicitly.
    "$conda_bin" config --set auto_activate_base false \
        || warn "could not disable conda auto_activate_base"
)

build_image() {
    local args=(
        build
        --build-arg "PX4_BASE_IMAGE=$PX4_BASE_IMAGE"
        --build-arg "PX4_VERSION=$PX4_VERSION"
        --build-arg "INSTALL_GAZEBO=$INSTALL_GAZEBO"
        --tag "$PX4_DOCKER_IMAGE"
        --file "$SCRIPT_DIR/Dockerfile"
    )

    # Pull only when needed, so rebuilds work offline once the base is cached.
    if [ "$PULL_BASE" -eq 1 ] \
        || ! "${DOCKER[@]}" image inspect "$PX4_BASE_IMAGE" >/dev/null 2>&1; then
        args+=(--pull)
    else
        log "Base image $PX4_BASE_IMAGE is present locally; skipping pull (use --pull-base to refresh)"
    fi
    if [ "$NO_CACHE" -eq 1 ]; then
        args+=(--no-cache)
    fi

    # The Dockerfile has no COPY/ADD, so build with an empty context. This
    # avoids sending the multi-GB PX4 checkout to the daemon on legacy builders.
    local ctx rc=0
    ctx="$(mktemp -d "${TMPDIR:-/tmp}/px4-docker-ctx.XXXXXX")"
    args+=("$ctx")

    log "Building local Docker image $PX4_DOCKER_IMAGE from $PX4_BASE_IMAGE"
    "${DOCKER[@]}" "${args[@]}" || rc=$?
    rm -rf "$ctx"
    return "$rc"
}

verify_image() {
    "${DOCKER[@]}" image inspect "$PX4_DOCKER_IMAGE" >/dev/null 2>&1 \
        || die "Docker image not found: $PX4_DOCKER_IMAGE"

    log "Verifying compilers and essential libraries"
    "${DOCKER[@]}" run --rm "$PX4_DOCKER_IMAGE" bash -lc '
        set -e
        printf "Host compiler: "; gcc --version | head -n 1
        printf "ARM compiler:  "; arm-none-eabi-gcc --version | head -n 1
        printf "CMake:         "; cmake --version | head -n 1
        printf "Ninja:         "; ninja --version
        printf "GDB:           "; gdb --version | head -n 1
        printf "GDB multiarch: "; gdb-multiarch --version | head -n 1
        printf "DFU:           "; dfu-util --version 2>&1 | head -n 1
        python3 -c "import jinja2, kconfiglib, lxml, serial, yaml; print(\"Python modules: jinja2 kconfiglib lxml pyserial yaml OK\")"
    '
}

container_build() {
    local target=$1
    mkdir -p "$CCACHE_DIR"

    log "Compiling $target"
    "${DOCKER[@]}" run --rm \
        --init \
        --user "$(id -u):$(id -g)" \
        -e HOME=/tmp \
        -e CCACHE_DIR="$CCACHE_DIR" \
        -v "$PX4_DIR:$PX4_DIR" \
        -v "$CCACHE_DIR:$CCACHE_DIR" \
        -w "$PX4_DIR" \
        "$PX4_DOCKER_IMAGE" \
        bash -lc "make $(printf '%q' "$target")"
}

main() {
    if [ "$FILES_ONLY" -eq 1 ]; then
        install_workspace_files
        return 0
    fi

    select_px4_source
    if [ "$BUILD_HARDWARE" -eq 1 ] && [ "$SOURCE_CHOICE" != condor ] \
        && [ -n "$EXPECTED_BRANCH" ] && [ ! -d "$PX4_DIR/.git" ]; then
        die "--branch requires an existing checkout with the branch history already fetched"
    fi

    if [ "$SKIP_HOST_INSTALL" -eq 0 ]; then
        install_host_dependencies
    fi

    install_workspace_files
    select_docker_command
    checkout_source
    if [ "$BUILD_HARDWARE" -eq 1 ]; then
        command -v python3 >/dev/null 2>&1 || die "install python3 on the host to verify .px4 packages"
        # shellcheck source=scripts/verify_px4_firmware.sh
        source "$SCRIPT_DIR/scripts/verify_px4_firmware.sh"
        verify_px4_source "$PX4_DIR" "$EXPECTED_TAG" "$EXPECTED_VERSION" "$EXPECTED_BRANCH"
        log "Verified source: tag $EXPECTED_TAG, version ${EXPECTED_VERSION#v}, commit $PX4_VERIFIED_COMMIT"
    fi

    if [ "$SKIP_CONDA" -eq 0 ]; then
        setup_conda_env
    fi

    if [ "$SKIP_IMAGE_BUILD" -eq 0 ]; then
        build_image
    fi

    verify_image

    if [ "$INSTALL_GAZEBO" -eq 1 ]; then
        log "Verifying Gazebo Harmonic"
        "${DOCKER[@]}" run --rm -e DISPLAY= "$PX4_DOCKER_IMAGE" \
            bash -lc 'set -e; command -v gz >/dev/null; gz sim --versions'
    fi

    if [ "$SKIP_SMOKE_BUILD" -eq 0 ]; then
        container_build px4_sitl_default
    fi

    if [ "$BUILD_HARDWARE" -eq 1 ]; then
        local package="$PX4_DIR/build/$BOARD_TARGET/$BOARD_TARGET.px4"
        verify_px4_source "$PX4_DIR" "$EXPECTED_TAG" "$EXPECTED_VERSION" "$EXPECTED_BRANCH"
        rm -f -- "$package.sha256"
        container_build "$BOARD_TARGET"
        verify_px4_source "$PX4_DIR" "$EXPECTED_TAG" "$EXPECTED_VERSION" "$EXPECTED_BRANCH"
        record_px4_build "$package" "$BOARD_TARGET"
    fi

    echo
    log "PX4 development environment is ready."
    log "Source: $PX4_DIR"
    log "Image:  $PX4_DOCKER_IMAGE"
    local source_env=""
    if [ "$PX4_DIR" != "$(realpath -m -- "$SCRIPT_DIR/PX4-Autopilot")" ]; then
        source_env="PX4_DIR=$(printf '%q' "$PX4_DIR") "
        log "For this checkout, export PX4_DIR=$(printf '%q' "$PX4_DIR") in your shell."
    fi
    log "Next:   ${source_env}./start_sitl.sh sim"
    if [ "$INSTALL_GAZEBO" -eq 1 ]; then
        log "Gazebo: ${source_env}./start_sitl.sh gazebo"
    fi
    log "         ./build_firmware.sh list"

    if [ "$SKIP_CONDA" -eq 0 ]; then
        log "Conda:  $MINICONDA_DIR/envs/$CONDA_ENV_NAME"
        log "Python: conda activate $CONDA_ENV_NAME (in a new Bash shell)"
    fi

    if [ "$NEEDS_RELOGIN" -eq 1 ] || [ "$DOCKER_NEEDS_SUDO" -eq 1 ]; then
        warn "Log out and back in once so your new docker/dialout/plugdev group membership takes effect (needed for Docker without sudo and for USB serial access)."
    fi
}

main
