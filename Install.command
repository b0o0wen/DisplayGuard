#!/bin/bash
# DisplayGuard 0.2.1 · Interactive installer. --check never installs anything.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in
    ""|--check|--from-source) ;;
    *) echo "Usage: bash Install.command [--check | --from-source]"; exit 2 ;;
esac
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "请在 Apple 芯片 Mac 上使用原生终端运行此安装程序。"
    exit 1
fi
app=./DisplayGuard.app
if [[ "${1:-}" == --from-source || ! -d "$app" ]]; then
    if ! /usr/bin/xcrun --find clang >/dev/null 2>&1; then
        echo "请先运行 xcode-select --install 安装 Xcode 命令行工具。"
        exit 1
    fi
    bash source/build.sh
    app=./source/build/DisplayGuard.app
fi
binary="$app/Contents/MacOS/DisplayGuard"
/usr/bin/codesign --verify --strict "$app"
"$binary" selftest
if [[ "${1:-}" == --check ]]; then
    echo "预检通过。未安装、未启动、未改动权限。"
    exit 0
fi
printf '\n%s\n' "DisplayGuard 0.2.1 · 检测通过并确认后才会安装到 ~/Applications，登录后在菜单栏运行。"
"$binary" setup --calibrate
