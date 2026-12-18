#!/bin/sh
# Установка диктовки GigaAM на macOS: STT-сервер (launchd) + клиент Hammerspoon.
#
# Запуск из любого места: sh mac/install.sh
# Идемпотентно: повторный запуск безопасен (существующие .env/.venv/токен
# не перезаписываются).
#
# Что ставится:
#   ~/gigaam-stt/                    — сервер (venv, веса ~240 МБ при первом запуске)
#   ~/Library/LaunchAgents/com.gigaam-stt.plist — автозапуск сервера
#   ~/.hammerspoon/dictate.lua       — клиент (хоткей Ctrl+⌥V)
#   ~/.hammerspoon/glass.so          — орб «liquid glass» (сборка clang'ом)
#   ~/.config/opencode/gigaam-stt.token — общий токен сервера и клиентов
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$HOME/gigaam-stt"
HS_DIR="$HOME/.hammerspoon"
TOKEN_FILE="$HOME/.config/opencode/gigaam-stt.token"
PLIST="$HOME/Library/LaunchAgents/com.gigaam-stt.plist"
PLIST_SRC="$ROOT/server/mac/com.gigaam-stt.plist"
PORT=8100

say()  { printf '==> %s\n' "$*"; }
fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

# --- 1. Зависимости -------------------------------------------------------
say "проверка зависимостей"
command -v clang   >/dev/null 2>&1 || fail "clang не найден — установи Xcode Command Line Tools (xcode-select --install)"
[ -d /Applications/Hammerspoon.app ] || command -v hs >/dev/null 2>&1 \
  || fail "Hammerspoon не найден — brew install --cask hammerspoon"
FFMPEG="$(command -v ffmpeg 2>/dev/null || true)"
[ -n "$FFMPEG" ] || fail "ffmpeg не найден — brew install ffmpeg"
case "$FFMPEG" in
  /opt/homebrew/bin/*) ;;
  *) say "ВНИМАНИЕ: ffmpeg по пути $FFMPEG, а клиент диктует /opt/homebrew/bin/ffmpeg"
     say "(на Intel-Mac поправишь FFMPEG в ~/.hammerspoon/dictate.lua вручную)" ;;
esac
command -v curl >/dev/null 2>&1 || fail "curl не найден"

# --- 2. Сервер: файлы ------------------------------------------------------
say "развёртывание сервера в $APP_DIR"
mkdir -p "$APP_DIR"
cp "$ROOT/server/server.py" "$ROOT/server/smoke.py" "$ROOT/server/requirements.txt" "$APP_DIR/"
cp "$ROOT/server/mac/run.sh" "$APP_DIR/run.sh"
chmod +x "$APP_DIR/run.sh"
[ -d "$APP_DIR/tests" ] || cp -R "$ROOT/server/tests" "$APP_DIR/"

# --- 3. Сервер: venv + зависимости ----------------------------------------
if [ ! -x "$APP_DIR/.venv/bin/python" ]; then
  say "создание venv (Python 3.12)"
  if command -v uv >/dev/null 2>&1; then
    uv venv --python 3.12 "$APP_DIR/.venv"
  elif [ -x "$HOME/.local/bin/uv" ]; then
    "$HOME/.local/bin/uv" venv --python 3.12 "$APP_DIR/.venv"
  else
    python3 -m venv "$APP_DIR/.venv"
  fi
fi
if ! "$APP_DIR/.venv/bin/python" -c "import onnx_asr" >/dev/null 2>&1; then
  say "установка зависимостей сервера (onnx-asr и пр.)"
  if command -v uv >/dev/null 2>&1; then
    uv pip install --python "$APP_DIR/.venv/bin/python" -r "$APP_DIR/requirements.txt"
  else
    "$APP_DIR/.venv/bin/pip" install -q -r "$APP_DIR/requirements.txt"
  fi
else
  say "зависимости сервера уже установлены — пропуск"
fi

# --- 4. Токен --------------------------------------------------------------
mkdir -p "$(dirname "$TOKEN_FILE")"
if [ ! -s "$TOKEN_FILE" ]; then
  say "генерация токена"
  openssl rand -hex 32 > "$TOKEN_FILE"
  chmod 600 "$TOKEN_FILE"
fi
if [ ! -f "$APP_DIR/.env" ]; then
  say "создание .env сервера"
  printf 'GIGAAM_API_TOKEN=%s\n' "$(cat "$TOKEN_FILE")" > "$APP_DIR/.env"
fi
chmod 600 "$APP_DIR/.env" "$TOKEN_FILE"

# --- 5. launchd ------------------------------------------------------------
say "установка launchd-агента"
mkdir -p "$HOME/Library/LaunchAgents"
sed "s|/Users/yegorplatonov|$HOME|g" "$PLIST_SRC" > "$PLIST"
# bootout асинхронный: сразу после него bootstrap может упасть с I/O error —
# ретраим.
launchctl bootout "gui/$(id -u)/com.gigaam-stt" 2>/dev/null || true
sleep 1
i=0
until launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; do
  i=$((i + 1))
  [ "$i" -ge 10 ] && fail "launchctl bootstrap не удался — проверь launchctl print gui/$(id -u)/com.gigaam-stt"
  sleep 1
done

say "ожидание сервера (первый запуск скачивает веса ~240 МБ)"
i=0
until curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -ge 150 ] && fail "сервер не ответил за 5 минут — см. $APP_DIR/server.log"
  sleep 2
done
say "сервер работает: http://127.0.0.1:$PORT/health"

# --- 6. Hammerspoon --------------------------------------------------------
say "установка клиента Hammerspoon"
mkdir -p "$HS_DIR"
cp "$ROOT/mac/dictate.lua" "$HS_DIR/dictate.lua"
if [ ! -f "$HS_DIR/init.lua" ] || ! grep -q 'require("dictate")' "$HS_DIR/init.lua"; then
  echo 'require("dictate")' >> "$HS_DIR/init.lua"
fi
say "сборка glass.so и перезапуск Hammerspoon"
sh "$ROOT/mac/build-glass.sh"

cat <<EOF

Готово. Диктовка:
  хоткей   Ctrl+⌥V — старт/стоп записи, после стопа текст вставляется
  отмена   Esc во время записи
  сервер   $APP_DIR (лог: server.log)
  токен    $TOKEN_FILE
Первый запуск записи может быть медленнее — сервер прогревается.
EOF