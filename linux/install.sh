#!/usr/bin/env bash
# Установка диктовки GigaAM на Linux (KDE Plasma / Wayland).
#
# Запуск из любого места: bash linux/install.sh
# Идемпотентно: повторный запуск безопасен (существующие .env/.venv/токен
# не перезаписываются).
#
# Что ставится:
#   ~/gigaam-stt/                          — сервер (venv, веса ~240 МБ при первом запуске)
#   ~/bin/dictate, dictate-dbus.py, dictate-esc-watch — клиенты
#   ~/.local/share/kwin/scripts/dictation/ — KWin-скрипт (хоткей Ctrl+Alt+V)
#   ~/.config/systemd/user/                — юниты gigaam-stt, gigaam-dictate, ydotoold
#   ~/.config/opencode/gigaam-stt.token    — общий токен сервера и клиентов
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$HOME/gigaam-stt"
BIN_DIR="$HOME/bin"
KWIN_DIR="$HOME/.local/share/kwin/scripts/dictation"
UNIT_DIR="$HOME/.config/systemd/user"
TOKEN_FILE="$HOME/.config/opencode/gigaam-stt.token"
PORT=8100

say()  { printf '==> %s\n' "$*"; }
fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

# --- 1. Зависимости --------------------------------------------------------
say "проверка зависимостей"
missing=()
for cmd in python3 ffmpeg wl-copy ydotool ydotoold setsid notify-send curl; do
  command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
if [ "${#missing[@]}" -gt 0 ]; then
  fail "не хватает: ${missing[*]}
  Debian/Ubuntu: sudo apt install ffmpeg wl-clipboard ydotool libnotify-bin curl
  Fedora:        sudo dnf install ffmpeg wl-clipboard ydotool libnotify curl
  Arch:          sudo pacman -S ffmpeg wl-clipboard ydotool libnotify curl"
fi
python3 -c "import evdev" >/dev/null 2>&1 \
  || say "ВНИМАНИЕ: пакет evdev не найден — отмена по Esc работать не будет" \
         "(Debian/Ubuntu: python3-evdev, Fedora: python-evdev, Arch: python-evdev)"
command -v kwriteconfig6 >/dev/null 2>&1 \
  || say "ВНИМАНИЕ: kwriteconfig6 не найден — KWin-скрипт придётся включить вручную"

# --- 2. Сервер -------------------------------------------------------------
say "развёртывание сервера в $APP_DIR"
mkdir -p "$APP_DIR" "$UNIT_DIR"
cp "$ROOT/server/server.py" "$ROOT/server/smoke.py" "$ROOT/server/requirements.txt" "$APP_DIR/"
cp "$ROOT/server/linux/gigaam-stt.service" "$UNIT_DIR/gigaam-stt.service"
[ -d "$APP_DIR/tests" ] || cp -R "$ROOT/server/tests" "$APP_DIR/"

if [ ! -x "$APP_DIR/.venv/bin/python" ]; then
  say "создание venv"
  python3 -m venv "$APP_DIR/.venv"
fi
if ! "$APP_DIR/.venv/bin/python" -c "import onnx_asr" >/dev/null 2>&1; then
  say "установка зависимостей сервера (onnx-asr и пр.)"
  "$APP_DIR/.venv/bin/pip" install -q -r "$APP_DIR/requirements.txt"
else
  say "зависимости сервера уже установлены — пропуск"
fi

# --- 3. Токен --------------------------------------------------------------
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

# --- 4. Клиенты ------------------------------------------------------------
say "установка клиентов в $BIN_DIR"
mkdir -p "$BIN_DIR"
cp "$ROOT/linux/bin/dictate" "$ROOT/linux/bin/dictate-dbus.py" "$ROOT/linux/bin/dictate-esc-watch" "$BIN_DIR/"
chmod +x "$BIN_DIR/dictate" "$BIN_DIR/dictate-dbus.py" "$BIN_DIR/dictate-esc-watch"

# --- 5. KWin-скрипт --------------------------------------------------------
say "установка KWin-скрипта"
mkdir -p "$KWIN_DIR/contents/code"
cp "$ROOT/linux/kwin/dictation/contents/code/main.js" "$KWIN_DIR/contents/code/main.js"
cp "$ROOT/linux/kwin/dictation/metadata.json" "$KWIN_DIR/metadata.json"

# --- 6. systemd-юниты ------------------------------------------------------
say "установка systemd-юнитов и запуск сервисов"
mkdir -p "$UNIT_DIR"
cp "$ROOT/linux/systemd/gigaam-dictate.service" "$ROOT/linux/systemd/ydotoold.service" "$UNIT_DIR/"
systemctl --user daemon-reload
systemctl --user enable --now gigaam-stt gigaam-dictate ydotoold >/dev/null

say "ожидание сервера (первый запуск скачивает веса ~240 МБ)"
i=0
until curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -ge 150 ] && fail "сервер не ответил за 5 минут — см. journalctl --user -u gigaam-stt"
  sleep 2
done
say "сервер работает: http://127.0.0.1:$PORT/health"

# --- 7. Включение KWin-скрипта --------------------------------------------
if command -v kwriteconfig6 >/dev/null 2>&1; then
  kwriteconfig6 --file kwinrc --group Script --key dictationEnabled true
fi

cat <<EOF

Готово. Диктовка:
  хоткей   Ctrl+Alt+V — старт/стоп записи, после стопа текст вставляется
  отмена   Esc во время записи
  сервер   $APP_DIR (логи: journalctl --user -u gigaam-stt)
  токен    $TOKEN_FILE

ВНИМАНИЕ: если KWin-скрипт ещё не загружен (свежая установка), включи его
в «Параметры системы → Рабочий стол → Скрипты KWin → Dictation» или
перезайди в сессию — хоткей появится только после загрузки скрипта.
EOF