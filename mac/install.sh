#!/bin/sh
# Установка диктовки GigaAM на macOS.
#
# Запуск из любого места: sh mac/install.sh [--all | --client-only | --plugin-only]
# Без аргументов в терминале — вопрос «что ставить». Идемпотентно:
# повторный запуск безопасен (существующие .env/.venv/токен/конфиги не
# перезаписываются).
#
# Компоненты:
#   сервер (всегда)   — ~/gigaam-stt/ (venv, веса ~240 МБ при первом запуске),
#                       автозапуск launchd, токен
#   клиент (опция)    — системная диктовка в любых приложениях по хоткею
#                       Ctrl+⌥V: ~/.hammerspoon/dictate.lua + орб glass.so
#   плагин (опция)    — голосовой ввод внутри OpenCode (Ctrl+R):
#                       ~/.config/opencode/plugins/gigaam-stt/ (opencode/install.sh)
#
# Системный клиент работает и внутри OpenCode (вставка в активное поле),
# плагин добавляет удобства внутри промпта: ■-индикатор в футере, Enter —
# стоп и автоотправка.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$HOME/gigaam-stt"
HS_DIR="$HOME/.hammerspoon"
TOKEN_FILE="$HOME/.config/opencode/gigaam-stt.token"
PLIST="$HOME/Library/LaunchAgents/com.gigaam-stt.plist"
PLIST_SRC="$ROOT/server/mac/com.gigaam-stt.plist"
PORT=8100

MODE="all"
usage() {
  cat <<EOF
Использование: sh mac/install.sh [РЕЖИМ]
  --all          сервер + системный клиент + плагин OpenCode (по умолчанию)
  --client-only  сервер + системный клиент (диктовка хоткеем в любых приложениях)
  --plugin-only  сервер + плагин OpenCode (голосовой ввод внутри промпта)
  --help         эта справка
Без аргументов в терминале появится вопрос о выборе.
EOF
}
for arg in "$@"; do
  case "$arg" in
    --all)         MODE="all" ;;
    --client-only) MODE="client" ;;
    --plugin-only) MODE="plugin" ;;
    --help)        usage; exit 0 ;;
    *)             printf 'Неизвестный аргумент: %s\n\n' "$arg" >&2; usage >&2; exit 2 ;;
  esac
done
if [ "$#" -eq 0 ] && [ -t 0 ]; then
  printf 'Что установить?\n'
  printf '  1) Всё: системная диктовка (Ctrl+⌥V) + плагин OpenCode\n'
  printf '  2) Только системный клиент (диктовка хоткеем в любых приложениях)\n'
  printf '  3) Только плагин OpenCode (голосовой ввод внутри промпта)\n'
  printf 'Выбор [1]: '
  read -r choice
  case "$choice" in
    2) MODE="client" ;;
    3) MODE="plugin" ;;
    *) MODE="all" ;;
  esac
fi

say()  { printf '==> %s\n' "$*"; }
fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

# --- 1. Зависимости --------------------------------------------------------
say "проверка зависимостей"
command -v curl >/dev/null 2>&1 || fail "curl не найден"
FFMPEG="$(command -v ffmpeg 2>/dev/null || true)"
[ -n "$FFMPEG" ] || fail "ffmpeg не найден — brew install ffmpeg"
if [ "$MODE" != "plugin" ]; then
  command -v clang >/dev/null 2>&1 || fail "clang не найден — установи Xcode Command Line Tools (xcode-select --install)"
  [ -d /Applications/Hammerspoon.app ] || command -v hs >/dev/null 2>&1 \
    || fail "Hammerspoon не найден — brew install --cask hammerspoon"
  case "$FFMPEG" in
    /opt/homebrew/bin/*) ;;
    *) say "ВНИМАНИЕ: ffmpeg по пути $FFMPEG, а клиент диктует /opt/homebrew/bin/ffmpeg"
       say "(на Intel-Mac поправишь FFMPEG в ~/.hammerspoon/dictate.lua вручную)" ;;
  esac
fi

# --- 2. Сервер: файлы (всегда) ---------------------------------------------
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
sed "s|__HOME__|$HOME|g" "$PLIST_SRC" > "$PLIST"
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

# --- 6. Системный клиент: Hammerspoon --------------------------------------
if [ "$MODE" != "plugin" ]; then
  say "установка клиента Hammerspoon"
  mkdir -p "$HS_DIR"
  cp "$ROOT/mac/dictate.lua" "$HS_DIR/dictate.lua"
  if [ ! -f "$HS_DIR/init.lua" ] || ! grep -q 'require("dictate")' "$HS_DIR/init.lua"; then
    echo 'require("dictate")' >> "$HS_DIR/init.lua"
  fi
  say "сборка glass.so и перезапуск Hammerspoon"
  sh "$ROOT/mac/build-glass.sh"
fi

# --- 7. Плагин OpenCode ----------------------------------------------------
if [ "$MODE" != "client" ]; then
  sh "$ROOT/opencode/install.sh"
fi

# --- Итог ------------------------------------------------------------------
cat <<EOF

Готово. Сервер: $APP_DIR (лог: server.log), токен: $TOKEN_FILE
EOF
case "$MODE" in
  client)
    cat <<EOF
Системная диктовка:
  хоткей   Ctrl+⌥V — старт/стоп записи, после стопа текст вставляется
  отмена   Esc во время записи
Первый запуск записи может быть медленнее — сервер прогревается.
EOF
    ;;
  plugin)
    printf 'Плагин OpenCode — см. память выше (хоткей Ctrl+R в промпте).\n'
    ;;
  *)
    cat <<EOF
Системная диктовка:
  хоткей   Ctrl+⌥V — старт/стоп записи, после стопа текст вставляется
  отмена   Esc во время записи
Плагин OpenCode:
  хоткей   Ctrl+R в промпте — старт/стоп, Enter — стоп и автоотправка
Первый запуск записи может быть медленнее — сервер прогревается.
EOF
    ;;
esac