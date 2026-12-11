#!/usr/bin/env bash
#
# start_sitl.sh - PX4 SITL development environment (Docker, SIH or Gazebo).
#
# Layout: this script and the PX4 source live in the same folder:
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
# Firmware : v1.18.0
# Image    : px4-dev-local:v1.18.0 (official px4io/px4-dev base + USB tooling)
# SITL     : sihsim_quadx (built-in SIH) or gz_x500 (Gazebo Harmonic)
# MAVLink  : PX4's default SITL GCS link (PX4 UDP 18570, QGC UDP 14550).
#
# Usage:
#   ./start_sitl.sh setup    # clone firmware if missing + verify docker
#   ./start_sitl.sh build    # compile the SITL binary
#   ./start_sitl.sh sim      # free stale SITL ports, build & launch SITL
#   ./start_sitl.sh gazebo [target] # build & launch Gazebo (default: gz_x500)
#   ./start_sitl.sh debug    # build & run SITL under gdb
#   ./start_sitl.sh ports    # check and free the SITL UDP ports
#   ./start_sitl.sh shell    # interactive shell inside the container
#   ./start_sitl.sh format   # format the source with PX4's astyle rules
#   ./start_sitl.sh update   # pull latest + update submodules
#   ./start_sitl.sh clean    # remove build output
#
# Before launching, `sim` checks the UDP ports bound by SITL. A previous PX4
# process or SITL container is stopped automatically. Any other process holding
# one of those ports is reported instead of being killed.
#
# Environment overrides:
#   PX4_DIR           firmware checkout       (default: <script dir>/PX4-Autopilot)
#   PX4_VERSION       firmware tag             (default: v1.18.0)
#   PX4_DOCKER_IMAGE  Docker image             (default: px4-dev-local:$PX4_VERSION)
#   SITL_AIRFRAME     airframe                (default: sihsim_quadx)
#   GAZEBO_TARGET     Gazebo make target      (default: gz_x500)
#   HEADLESS          1 for Gazebo without GUI (auto when DISPLAY is unset)
#   PX4_GZ_WORLD      Gazebo world            (default: model's default world)
#   MINICONDA_DIR     host Conda installation (default: $HOME/miniconda3)
#   CONDA_ENV_NAME    host PX4 environment    (default: px4)
#   CCACHE_DIR        compiler cache           (default: $HOME/.ccache)
#   PX4_HOME_LAT/LON/ALT  SITL world origin
#   MAGGCS_SITL_AREA  preset origin: sidney | renfrew | chilliwack
#   MAGGCS_SITL_HOME_FILE explicit MagGCS sitl-home.json path
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PX4_VERSION="${PX4_VERSION:-v1.18.0}"
PX4_DIR="${PX4_DIR:-$SCRIPT_DIR/PX4-Autopilot}"
PX4_DOCKER_IMAGE="${PX4_DOCKER_IMAGE:-px4-dev-local:${PX4_VERSION}}"
SITL_AIRFRAME="${SITL_AIRFRAME:-sihsim_quadx}"
GAZEBO_TARGET="${GAZEBO_TARGET:-gz_x500}"
CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"
MINICONDA_DIR="${MINICONDA_DIR:-$HOME/miniconda3}"
CONDA_ENV_NAME="${CONDA_ENV_NAME:-px4}"

# Docker bind mounts require absolute paths; normalize overrides.
if command -v realpath >/dev/null 2>&1; then
    PX4_DIR="$(realpath -m "$PX4_DIR")"
    CCACHE_DIR="$(realpath -m "$CCACHE_DIR")"
fi

log()  { printf '\033[1;34m[px4]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[px4]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[px4] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

activate_px4_environment() {
    local conda_sh="$MINICONDA_DIR/etc/profile.d/conda.sh"
    local env_dir="$MINICONDA_DIR/envs/$CONDA_ENV_NAME"

    # --skip-conda is supported by setup; Docker-only workflows still work.
    if [ ! -r "$conda_sh" ] || [ ! -x "$env_dir/bin/python" ]; then
        warn "PX4 Conda environment not found at $env_dir; continuing with Docker only. Run ./setup_px4_dev.sh to create it."
        return 0
    fi

    # shellcheck disable=SC1090
    source "$conda_sh" || die "could not load Conda from $conda_sh"
    conda activate "$env_dir" || die "could not activate the PX4 environment at $env_dir"
    log "Activated host Conda environment: $env_dir"
}

# ---------------------------------------------------------------------------
# SITL world origin: PX4_HOME_* -> preset -> MagGCS settings -> defaults.
# ---------------------------------------------------------------------------
MAGGCS_SITL_HOME_FILE_DEFAULT="$HOME/.config/io.maggcs.desktop/sitl-home.json"
MAGGCS_SITL_HOME_FILE="${MAGGCS_SITL_HOME_FILE:-${MAGGCS_SITL_HOME_FILE_DEFAULT}}"
DEFAULT_HOME_LAT="${DEFAULT_HOME_LAT:-45.4034}"
DEFAULT_HOME_LON="${DEFAULT_HOME_LON:--76.8092}"
DEFAULT_HOME_ALT="${DEFAULT_HOME_ALT:-395}"
#DEFAULT_HOME_LAT="${DEFAULT_HOME_LAT:-48.6493}"
#DEFAULT_HOME_LON="${DEFAULT_HOME_LON:--123.3982}"
#DEFAULT_HOME_ALT="${DEFAULT_HOME_ALT:-5}"
preset_coords() {
    case "${1:-}" in
        renfrew)    printf '%s %s %s\n' 45.4726 -76.6858 120 ;;
        chilliwack) printf '%s %s %s\n' 49.1577 -121.9510 10 ;;
        sidney|"")  printf '%s %s %s\n' 48.6493 -123.3982 5 ;;
        *) return 1 ;;
    esac
}

resolve_sitl_home() {
    local file="$MAGGCS_SITL_HOME_FILE"
    if [ ! -f "$file" ]; then
        local wsl_file
        for wsl_file in /mnt/c/Users/*/AppData/Roaming/io.maggcs.desktop/sitl-home.json; do
            [ -f "$wsl_file" ] || continue
            file="$wsl_file"
            break
        done
    fi

    local saved_lat="" saved_lon=""
    if [ -f "$file" ]; then
        saved_lat="$(sed -n 's/.*"lat":[[:space:]]*\([-0-9.eE]*\).*/\1/p' "$file" | head -n 1)"
        saved_lon="$(sed -n 's/.*"lon":[[:space:]]*\([-0-9.eE]*\).*/\1/p' "$file" | head -n 1)"
    fi
    if ! [[ "$saved_lat" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then saved_lat=""; fi
    if ! [[ "$saved_lon" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then saved_lon=""; fi

    local area_lat="" area_lon="" area_alt=""
    if [ -n "${MAGGCS_SITL_AREA:-}" ]; then
        read -r area_lat area_lon area_alt < <(preset_coords "$MAGGCS_SITL_AREA") \
            || die "unknown SITL area '$MAGGCS_SITL_AREA' (use sidney, renfrew, or chilliwack)"
    fi

    PX4_HOME_LAT="${PX4_HOME_LAT:-${area_lat:-${saved_lat:-${DEFAULT_HOME_LAT}}}}"
    PX4_HOME_LON="${PX4_HOME_LON:-${area_lon:-${saved_lon:-${DEFAULT_HOME_LON}}}}"
    PX4_HOME_ALT="${PX4_HOME_ALT:-${area_alt:-${DEFAULT_HOME_ALT}}}"
}

need_docker() {
    command -v docker >/dev/null 2>&1 || die "docker is not installed"
    docker info >/dev/null 2>&1 || die "docker daemon not running or no permission"
}

# ---------------------------------------------------------------------------
# Port guards. SITL instance 0 binds these UDP ports on the host network.
# ---------------------------------------------------------------------------
SITL_UDP_PORTS=(
    18570   # GCS / QGroundControl
    14580   # offboard / API
    14280   # onboard payload
    13030   # onboard gimbal
    19450   # SIH HIL link
)

SITL_CONTAINER_ARGS=(
    --label "io.px4.workspace=$PX4_DIR"
    --label io.px4.sitl=true
)
# PX4's console busy-loops on stdin EOF. Keep a container PTY even when the
# caller redirects output or uses non-interactive SSH; docker_run adds -it
# separately when the host terminal can also forward interactive input.
if [ ! -t 0 ] || [ ! -t 1 ]; then
    SITL_CONTAINER_ARGS+=(--tty)
fi

port_in_use() {
    ss -H -lun "sport = :$1" 2>/dev/null | grep -q .
}

port_pids() {
    local port=$1 pids=""
    pids="$(ss -H -lunp "sport = :$port" 2>/dev/null \
        | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u || true)"
    if [ -z "$pids" ] && command -v lsof >/dev/null 2>&1; then
        pids="$(lsof -nP -iUDP:"$port" -t 2>/dev/null | sort -u || true)"
    fi
    printf '%s\n' "$pids"
}

pid_container_id() {
    local pid=$1
    [ -r "/proc/$pid/cgroup" ] || return 0
    sed -n 's#.*docker[-/]\([0-9a-f]\{64\}\).*#\1#p' "/proc/$pid/cgroup" | head -n 1
}

pid_cmdline() {
    tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || true
}

is_px4_process() {
    local pid=$1 comm first
    comm="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
    case "${comm,,}" in
        px4*|*sihsim*) return 0 ;;
    esac
    first="$(pid_cmdline "$pid" | awk '{print $1}')"
    first="${first##*/}"
    case "${first,,}" in
        px4*|*sihsim*) return 0 ;;
        *) return 1 ;;
    esac
}

stop_container() {
    local cid=$1
    log "Stopping stale SITL container ${cid:0:12}"
    docker stop "$cid" >/dev/null 2>&1 || true
}

is_managed_sitl_container() {
    local workspace sitl
    workspace="$(docker inspect -f '{{index .Config.Labels "io.px4.workspace"}}' "$1" 2>/dev/null)" \
        || return 1
    [ "$workspace" = "$PX4_DIR" ] || return 1
    sitl="$(docker inspect -f '{{index .Config.Labels "io.px4.sitl"}}' "$1" 2>/dev/null)" \
        || return 1
    [ "$sitl" = true ]
}

release_sitl_pid() {
    local port=$1 pid=$2 cid cmd
    cid="$(pid_container_id "$pid")"

    if [ -n "$cid" ]; then
        if ! is_managed_sitl_container "$cid"; then
            die "Port $port is held by container ${cid:0:12}, which is not a managed SITL container from this workspace. Refusing to stop it."
        fi
        stop_container "$cid"
        return 0
    fi

    cmd="$(pid_cmdline "$pid")"
    if ! is_px4_process "$pid"; then
        die "Port $port is held by PID $pid ($cmd), which is not a PX4/SITL process. Stop it manually and retry."
    fi

    log "Stopping stale PX4 process PID $pid"
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.1
    done
    kill -9 "$pid" 2>/dev/null || true
}

stop_stale_sitl_containers() {
    local cid netmode
    while read -r cid; do
        [ -n "$cid" ] || continue
        netmode="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$cid" 2>/dev/null || true)"
        [ "$netmode" = "host" ] || continue
        if is_managed_sitl_container "$cid"; then
            stop_container "$cid"
        fi
    done < <(docker ps \
        --filter "label=io.px4.workspace=$PX4_DIR" \
        --filter label=io.px4.sitl=true \
        --format '{{.ID}}' 2>/dev/null || true)
}

ensure_sitl_ports_free() {
    command -v ss >/dev/null 2>&1 || die "ss (iproute2) is required to check SITL ports"

    local port pids pid released=0
    for port in "${SITL_UDP_PORTS[@]}"; do
        port_in_use "$port" || continue

        log "Port $port is already in use, releasing it..."
        pids="$(port_pids "$port")"
        if [ -n "$pids" ]; then
            for pid in $pids; do
                release_sitl_pid "$port" "$pid"
            done
        fi

        # If ss cannot expose the PID, only stop managed SITL containers from
        # this workspace, never firmware-upload or interactive-shell containers.
        if port_in_use "$port"; then
            stop_stale_sitl_containers
        fi

        for _ in $(seq 1 50); do
            port_in_use "$port" || break
            sleep 0.2
        done
        if port_in_use "$port"; then
            die "Port $port is still in use. Inspect with: sudo ss -lunp 'sport = :$port'"
        fi
        released=1
    done

    if [ "$released" -eq 1 ]; then
        log "SITL ports released."
    fi
}

require_checkout() {
    [ -d "$PX4_DIR/.git" ] || die "PX4 not found at $PX4_DIR, run: $0 setup"
}

clone_repo() {
    if [ -d "$PX4_DIR/.git" ]; then
        git -C "$PX4_DIR" merge-base --is-ancestor -- "$PX4_VERSION" HEAD 2>/dev/null \
            || die "existing PX4 checkout at $PX4_DIR is not based on '$PX4_VERSION'. Keep it intact and set PX4_DIR to a fresh path."
        log "PX4 already present at $PX4_DIR"
    else
        log "Cloning PX4-Autopilot $PX4_VERSION into $PX4_DIR"
        git clone --branch "$PX4_VERSION" --depth 1 --recurse-submodules \
            https://github.com/PX4/PX4-Autopilot.git "$PX4_DIR"
    fi
    log "Syncing submodules"
    git -C "$PX4_DIR" submodule update --init --recursive
}

docker_run() {
    local command=$1
    shift
    require_checkout
    need_docker
    mkdir -p "$CCACHE_DIR"

    local tty=()
    [ -t 0 ] && [ -t 1 ] && tty=(-it)

    local home_env=()
    if [ -n "${PX4_HOME_LAT:-}" ]; then
        home_env=(
            -e "PX4_HOME_LAT=$PX4_HOME_LAT"
            -e "PX4_HOME_LON=$PX4_HOME_LON"
            -e "PX4_HOME_ALT=$PX4_HOME_ALT"
        )
    fi

    log "Running in $PX4_DOCKER_IMAGE"
    docker run --rm "${tty[@]}" \
        --init \
        --network host \
        "$@" \
        --user "$(id -u):$(id -g)" \
        -e HOME=/tmp \
        -e CCACHE_DIR="$CCACHE_DIR" \
        -v "$PX4_DIR:$PX4_DIR" \
        -v "$CCACHE_DIR:$CCACHE_DIR" \
        "${home_env[@]}" \
        -w "$PX4_DIR" \
        "$PX4_DOCKER_IMAGE" \
        bash -lc "$command"
}

cmd_setup() {
    need_docker
    clone_repo
    log "Setup complete."
    log "Next:  $0 build   (compile SITL)"
    log "       $0 sim     (build + launch PX4 SITL)"
}

cmd_build() {
    docker_run "make px4_sitl_default"
}

cmd_sim() {
    resolve_sitl_home
    need_docker
    ensure_sitl_ports_free
    log "Launching PX4 SITL airframe '$SITL_AIRFRAME' (no Gazebo)."
    log "SITL origin: $PX4_HOME_LAT, $PX4_HOME_LON, ${PX4_HOME_ALT} m"
    log "For the default MAVLink connection, run QGroundControl on this host (UDP 14550)."
    docker_run "make -- px4_sitl $(printf '%q' "$SITL_AIRFRAME")" \
        "${SITL_CONTAINER_ARGS[@]}"
}

cmd_gazebo() (
    [ "$#" -le 1 ] || die "usage: $0 gazebo [gz_target]"
    local target="${1:-$GAZEBO_TARGET}"
    [[ "$target" =~ ^gz_[A-Za-z0-9_]+$ ]] \
        || die "invalid Gazebo target '$target' (for example gz_x500 or gz_standard_vtol)"
    require_checkout
    need_docker

    # Check before stopping an existing simulator. The default SIH image may
    # have been built without the optional Gazebo dependencies.
    docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e DISPLAY= \
        "$PX4_DOCKER_IMAGE" bash -lc \
        'command -v gz >/dev/null && versions="$(gz sim --versions 2>/dev/null)" && [ -n "$versions" ]' \
        || die "Gazebo is unavailable in $PX4_DOCKER_IMAGE. Rebuild with: ./setup_px4_dev.sh --gazebo --skip-host-install --skip-conda"

    local headless="${HEADLESS:-0}" xauth_file="" device gid
    local gazebo_args=(
        "${SITL_CONTAINER_ARGS[@]}"
        --shm-size=512m
        -e DISPLAY=
    )
    case "$headless" in
        0|1) ;;
        *) die "HEADLESS must be 0 or 1" ;;
    esac
    if [ "$headless" -eq 0 ] && [ -z "${DISPLAY:-}" ]; then
        warn "DISPLAY is unset; starting Gazebo headless (HEADLESS=1)."
        headless=1
    fi

    if [ "$headless" -eq 1 ]; then
        gazebo_args+=(-e HEADLESS=1)
    else
        command -v xauth >/dev/null 2>&1 \
            || die "xauth is required for the Gazebo GUI; install xauth or use HEADLESS=1"
        local host_xauth="${XAUTHORITY:-$HOME/.Xauthority}"
        [ -r "$host_xauth" ] \
            || die "X11 authority file is not readable: $host_xauth (or use HEADLESS=1)"
        xauth_file="$(mktemp "${TMPDIR:-/tmp}/px4-xauth.XXXXXX")"
        trap 'rm -f "$xauth_file"' EXIT
        # FamilyWild cookies work across the host/container hostname boundary.
        # This avoids granting all local users access with xhost +local:.
        xauth -f "$host_xauth" nlist "$DISPLAY" \
            | sed 's/^..../ffff/' | xauth -f "$xauth_file" nmerge - \
            || die "could not prepare X11 authentication for Gazebo"
        [ -s "$xauth_file" ] || die "no X11 cookie found for DISPLAY=$DISPLAY"
        gazebo_args+=(
            -e "DISPLAY=$DISPLAY" -e HEADLESS=
            -e QT_QPA_PLATFORM=xcb -e QT_X11_NO_MITSHM=1
            -e XAUTHORITY=/tmp/px4-xauthority
            -v "$xauth_file:/tmp/px4-xauthority:ro"
        )
        if [ -d /tmp/.X11-unix ]; then
            gazebo_args+=(-v /tmp/.X11-unix:/tmp/.X11-unix:ro)
        fi
    fi

    # Use Linux render devices without making the container privileged.
    if [ -d /dev/dri ]; then
        gazebo_args+=(--device /dev/dri:/dev/dri)
        for device in /dev/dri/card* /dev/dri/renderD*; do
            [ -e "$device" ] || continue
            gid="$(stat -c '%g' "$device")"
            gazebo_args+=(--group-add "$gid")
        done
    fi
    local variable
    for variable in PX4_GZ_WORLD PX4_SIM_SPEED_FACTOR PX4_GZ_SIM_RENDER_ENGINE \
        LIBGL_ALWAYS_SOFTWARE SVGA_VGPU10; do
        if [ -n "${!variable:-}" ]; then
            gazebo_args+=(-e "$variable=${!variable}")
        fi
    done

    resolve_sitl_home
    ensure_sitl_ports_free
    log "Launching Gazebo Harmonic target '$target' (headless=$headless)."
    log "SITL origin: $PX4_HOME_LAT, $PX4_HOME_LON, ${PX4_HOME_ALT} m"
    # A previous SIH-only build cached missing Gazebo libraries. Reconfigure
    # that build without deleting its outputs so gz_bridge is enabled now.
    docker_run "set -e; \
        if [ -f build/px4_sitl_default/CMakeCache.txt ]; then \
            cmake -S . -B build/px4_sitl_default; \
        fi; \
        make -- px4_sitl $(printf '%q' "$target")" "${gazebo_args[@]}"
)

cmd_debug() {
    resolve_sitl_home
    need_docker
    ensure_sitl_ports_free

    log "Building SITL and starting gdb."
    log "In gdb: 'run' to start, Ctrl-C to break, 'bt' for a backtrace, 'quit' to exit."
    docker_run "make px4_sitl_default && \
        cd build/px4_sitl_default/rootfs && \
        exec env PX4_SIM_MODEL=sihsim_quadx PX4_SIMULATOR=sihsim \
        gdb -q -iex 'set debuginfod enabled off' -iex 'set disable-randomization off' \
        -iex 'handle SIGCONT nostop noprint pass' \
        --args ../bin/px4" \
        "${SITL_CONTAINER_ARGS[@]}"
}

cmd_ports() {
    need_docker
    ensure_sitl_ports_free
    log "SITL ports are free."
}

cmd_shell() {
    log "Opening an interactive shell inside the PX4 dev container."
    docker_run "bash"
}

cmd_update() {
    need_docker
    require_checkout
    log "Updating firmware + submodules"
    git -C "$PX4_DIR" fetch --tags
    git -C "$PX4_DIR" pull --ff-only || warn "pull skipped (detached tag?)"
    git -C "$PX4_DIR" submodule update --init --recursive
}

cmd_format() {
    log "Formatting source with PX4's astyle rules (this touches all source files)."
    docker_run "make format"
}

cmd_clean() {
    require_checkout
    log "Removing $PX4_DIR/build"
    rm -rf "$PX4_DIR"/build "$PX4_DIR"/build-*
}

usage() {
    cat <<EOF
PX4 SITL development environment (Docker, $PX4_VERSION)

Layout: $(basename "$0") and PX4-Autopilot/ share the same folder.

  $0 setup    clone firmware if missing and verify docker
  $0 build    compile the SITL binary (px4_sitl_default)
  $0 sim      free stale SITL ports, then build and launch PX4 SITL
                           ($SITL_AIRFRAME, SIH, no Gazebo)
  $0 gazebo [target]  launch Gazebo Harmonic ($GAZEBO_TARGET by default)
  $0 debug    build SITL and run it under gdb
  $0 ports    check and free the SITL UDP ports
  $0 shell    interactive shell in the dev container
  $0 format   format source with PX4's astyle rules
  $0 update   pull latest firmware + submodules
  $0 clean    delete build output

Environment overrides:
  PX4_DIR           firmware checkout    (default: <script dir>/PX4-Autopilot)
  PX4_VERSION       firmware tag         (default: v1.18.0)
  PX4_DOCKER_IMAGE  dev image            (default: px4-dev-local:\$PX4_VERSION)
  SITL_AIRFRAME     airframe             (default: sihsim_quadx)
  GAZEBO_TARGET     Gazebo make target   (default: gz_x500)
  HEADLESS          1 for no Gazebo GUI (auto when DISPLAY is unset)
  PX4_GZ_WORLD      Gazebo world
  MINICONDA_DIR     host Conda install   (default: \$HOME/miniconda3)
  CONDA_ENV_NAME    host PX4 environment (default: px4)
  CCACHE_DIR        ccache location       (default: \$HOME/.ccache)
  PX4_HOME_LAT/LON/ALT  SITL world origin
EOF
}

activate_px4_environment

case "${1:-}" in
    setup)  cmd_setup ;;
    build)  cmd_build ;;
    sim|run) cmd_sim ;;
    gazebo) shift; cmd_gazebo "$@" ;;
    debug)  cmd_debug ;;
    ports)  cmd_ports ;;
    shell)  cmd_shell ;;
    format) cmd_format ;;
    update) cmd_update ;;
    clean)  cmd_clean ;;
    ""|-h|--help|help) usage ;;
    *) die "unknown command '$1' (try: $0 --help)" ;;
esac
