#!/usr/bin/env bash
# 依赖：scons（pip install scons）+ MinGW-w64 GCC 16+（mingw64/ 或 CLOTH_MINGW_BIN 或 PATH）
set -e
cd "$(dirname "$0")"

if [ -n "$CLOTH_MINGW_BIN" ] && [ -x "$CLOTH_MINGW_BIN/g++.exe" ]; then
    export PATH="$CLOTH_MINGW_BIN:$PATH"
elif [ -x "./mingw64/bin/g++.exe" ]; then
    export PATH="$PWD/mingw64/bin:$PATH"
fi
g++ --version | head -1

if command -v scons >/dev/null 2>&1; then
    SCONS_CMD=(scons)
elif python -c "import SCons" >/dev/null 2>&1; then
    SCONS_CMD=(python -m SCons)
else
    echo "错误：找不到 scons，请先 pip install scons" >&2
    exit 1
fi

"${SCONS_CMD[@]}" platform=windows target=editor arch=x86_64 use_mingw=yes -j24 "$@"
