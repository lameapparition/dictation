#!/bin/sh
# Пересборка glass.so — ObjC-модуль Hammerspoon для орба «liquid glass».
# Hammerspoon 1.1.1 (PUC Lua 5.4, без LuaJIT/ffi) → бинарный bundle.
#
# ВАЖНО: никогда не перезаписывай ~/.hammerspoon/glass.so на месте —
# его держит mmapped-ом работающий Hammerspoon. Собираем во временный
# файл и только потом mv -f.
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-/tmp/glass-new.so}"

clang -O2 -Wall -bundle -undefined dynamic_lookup \
  -I"$DIR/glass-headers" \
  "$DIR/glass.m" -o "$OUT" \
  -framework AppKit -framework CoreGraphics

codesign --force --sign - "$OUT"
mv -f "$OUT" "$HOME/.hammerspoon/glass.so"

pkill -x Hammerspoon 2>/dev/null || true
sleep 1.5
open -a Hammerspoon
echo "glass.so установлен в ~/.hammerspoon/, Hammerspoon перезапущен"