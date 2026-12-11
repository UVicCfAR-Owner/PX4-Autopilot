#!/usr/bin/env bash
# Apply the complete Bartington F32 receiver patch for PX4 v1.18.0.
set -euo pipefail

readonly BASE_TAG=v1.18.0
readonly PATCH_NAME=px4-v1.18.0-bartington-f32.patch

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

check_only=0
for arg in "$@"; do
    case "$arg" in
        --check) check_only=1 ;;
        -h|--help)
            cat <<'EOF'
用法：bash patch/apply-bartington-f32-patch.sh [--check]
  默认：应用面向 PX4 v1.18.0 的完整 F32 接收补丁，包含传感器 ID 和 CAN 优先级显示。
  --check   只检查，不写入源码。

脚本和补丁放在 PX4-Autopilot/patch/，默认使用该目录的上一级作为源码目录。
可用 PX4_REPO= 或 PX4_DIR= 指定其他源码路径。
此脚本不安装依赖、不编译、不刷写，也不会自动回退旧补丁或本地改动。
EOF
            exit 0 ;;
        *) die "不认识的选项：$arg。用 --help 查看用法。" ;;
    esac
done

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
patch_file="$script_dir/$PATCH_NAME"
[[ -f "$patch_file" ]] || die "请把补丁与脚本放在同一个目录：$patch_file"

repo="${PX4_REPO:-${PX4_DIR:-$script_dir/..}}"
cd -- "$repo" || die "找不到 PX4 源码目录：$repo"
command -v git >/dev/null || die '请先安装 Git。'
toplevel="$(git rev-parse --show-toplevel 2>/dev/null)" || die '请先克隆 PX4 v1.18.0 源码。'
[[ "$(cd -- "$toplevel" && pwd -P)" == "$(pwd -P)" \
    && -f src/drivers/uavcan/CMakeLists.txt && -f Tools/setup/ubuntu.sh ]] \
    || die 'PX4_REPO 必须是 PX4-Autopilot Git 源码根目录；请先完成源码初始化。'
base="$(git describe --tags --match 'v[0-9]*' --abbrev=0 2>/dev/null)" || die "未找到 PX4 版本标签；需要 $BASE_TAG 源码。"
[[ "$base" == "$BASE_TAG" ]] || die "脚本按 $BASE_TAG 验证，当前最近的版本标签是 $base。"

if [[ -e msg/BartingtonMagSample.msg || -L msg/BartingtonMagSample.msg ]] \
    || grep -qsF -e 'BartingtonMagSample.msg' -e 'bartington_mag_sample' -- \
        msg/CMakeLists.txt src/drivers/uavcan/sensors/mag.cpp src/drivers/uavcan/sensors/mag.hpp \
        src/modules/logger/logged_topics.cpp; then
    die '检测到旧 F32 ULog 改动；请按 patch/README.md 回退旧补丁，或换用原始 v1.18.0 源码。未修改源码。'
fi

if git apply --reverse --check -- "$patch_file" >/dev/null 2>&1; then
    printf 'Bartington F32 完整补丁已应用，跳过。\n'
    exit 0
fi

git apply --check --whitespace=error-all -- "$patch_file" \
    || die '补丁与现有改动或旧版 F32 接收代码冲突；未修改源码。请使用原始 v1.18.0 源码。'
if (( check_only )); then
    printf '检查通过：可以应用 %s；未修改源码。\n' "$PATCH_NAME"
else
    git apply --whitespace=error-all -- "$patch_file"
    printf '已应用 %s\n' "$PATCH_NAME"
fi
