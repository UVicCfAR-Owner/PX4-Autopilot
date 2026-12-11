#!/usr/bin/env bash
# Build PX4 v1.18.0 with Bartington F32 support for FMUv6X.
set -euo pipefail

readonly TARGET=px4_fmu-v6x_default
readonly APPLY_SCRIPT=apply-bartington-f32-patch.sh

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
用法：bash patch/setup-build-px4-v6x.sh [--setup] [--upload]

  默认：检查或应用同目录的 Bartington F32 接收补丁，补齐构建工具并生成 .px4。
  --setup   运行 PX4 官方 Ubuntu 安装脚本，安装完整的 NuttX 构建依赖，跳过仿真工具。
  --upload  仅用于飞控直接接在本机 USB 的原生 Linux，编译后确认再刷写。
  -h, --help  显示帮助。

脚本和补丁放在 PX4-Autopilot/patch/，默认在上一级源码目录编译。
可用 PX4_REPO=/path/to/PX4-Autopilot 或 PX4_DIR= 指定源码路径。
WSL 或远程构建建议将生成的 .px4 传给连接飞控的电脑，用 QGroundControl 刷写。
EOF
}

setup=0
upload=0
for arg in "$@"; do
    case "$arg" in
        --setup) setup=1 ;;
        --upload) upload=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "不认识的选项：$arg。用 --help 查看用法。" ;;
    esac
done

[[ "$(uname -s)" == Linux ]] || die '请在 Ubuntu 或 WSL2 的 Linux 终端运行。'
if (( upload )); then
    kernel_release="$(uname -r)"
    if [[ -n "${WSL_DISTRO_NAME:-}${WSL_INTEROP:-}" || "${kernel_release,,}" == *microsoft* ]]; then
        die '本脚本在 WSL2 下只编译；请去掉 --upload，再用 Windows 上的 QGroundControl 刷写。'
    fi
    [[ -t 0 ]] || die '--upload 需要在交互式终端确认后才会刷写。'
fi

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
apply_script="$script_dir/$APPLY_SCRIPT"
[[ -f "$apply_script" ]] || die "请把打补丁脚本放在同一个目录：$apply_script"

repo="${PX4_REPO:-${PX4_DIR:-$script_dir/..}}"
cd -- "$repo" || die "找不到 PX4 源码目录：$repo"
[[ -f Tools/setup/ubuntu.sh && -f boards/px4/fmu-v6x/default.px4board ]] || die 'PX4_REPO 必须是 PX4-Autopilot 源码根目录。'
command -v git >/dev/null || die '请先安装 Git。'

submodules="$(git submodule status --recursive)"
if grep -qE '^[+U]' <<< "$submodules"; then
    die '检测到子模块版本与仓库记录不同或有冲突；未修改子模块。请先检查 git submodule status --recursive。'
fi

PX4_REPO="$PWD" bash "$apply_script"

if (( setup )) || ! command -v arm-none-eabi-gcc >/dev/null || ! command -v arm-none-eabi-g++ >/dev/null; then
    printf '使用 PX4 官方 Ubuntu 安装脚本补齐 NuttX 构建依赖。\n'
    bash Tools/setup/ubuntu.sh --no-sim-tools
elif ! command -v cmake >/dev/null || ! command -v ninja >/dev/null; then
    printf '补装 CMake 和 Ninja。\n'
    sudo apt-get update
    sudo apt-get install -y cmake ninja-build
fi
hash -r

for tool in cmake ninja make python3 arm-none-eabi-gcc arm-none-eabi-g++; do
    command -v "$tool" >/dev/null || die "仍找不到 $tool。检查安装输出和 PATH，或用 --setup 补齐依赖。"
done

if grep -q '^-' <<< "$submodules"; then
    git submodule update --init --recursive
fi

make "$TARGET"

build_dir="$PWD/build/$TARGET"
firmware="$build_dir/$TARGET.px4"
[[ -s "$firmware" ]] || die "编译未生成固件：$firmware"
header="$(find "$build_dir" -type f -path '*/dsdlc_generated/com/mag/equipment/ahrs/MagneticFieldStrengthF32.hpp' -print -quit)"
[[ -n "$header" ]] || die '未找到生成的 Bartington F32 头文件，不刷写。'
grep -Fq 'DefaultDataTypeID = 20060' "$header" || die 'F32 头文件的消息 ID 不匹配。'
grep -Fq '0xC0132213B39CCE18ULL' "$header" || die 'F32 头文件的类型签名不匹配。'

printf '\nFMUv6X 固件：%s\n' "$firmware"
sha256sum -- "$firmware"

if (( upload )); then
    printf '请备份参数、拆桨，关闭 QGroundControl，并只连接确认是 FMUv6X 的飞控。\n'
    read -r -p '输入 FMUV6X 确认刷写：' confirm || die '未确认，未刷写。'
    [[ "$confirm" == FMUV6X ]] || die '未确认，未刷写。'
    make "$TARGET" upload
else
    printf '未刷写。用 QGroundControl 的 Firmware → Advanced settings → Custom firmware file 选择上述 .px4。\n'
fi
