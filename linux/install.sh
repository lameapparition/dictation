#!/usr/bin/env bash
# Установка диктовки GigaAM на Linux (KDE Plasma / Wayland).
#
# Запуск из любого места: bash linux/install.sh [--all | --client-only | --plugin-only]
# Без аргументов в терминале — вопрос «что ставить». Идемпотентно:
# повторный запуск безопасен (существующие .env/.venv/токен/конфиги не
# перезаписываются).
#
# Компоненты:
#   сервер (всегда)   — ~/gigaam-stt/ (venv, веса ~240 МБ при первом запуске),
#                       systemd-юнит gigaam-stt, токен
#   клиент (опция)    — системная диктовка в любых приложениях по хоткею
#                       Ctrl+Alt+V: ~/bin/*, KWin-скрипт, юниты gigaam-dictate
#                       и ydotoold
#   плагин (опция)    — голосовой ввод внутри OpenCode (Ctrl+R):
#                       ~/.config/opencode/plugins/gigaam-stt/ (opencode/install.sh)
#
# Системный клиент работает и внутри OpenCode (вставка в активное поле),
# плагин добавляет удобства внутри промпта: ■-индикатор в футере, Enter —
# стоп и автоотправка.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$HOME/gigaam-stt"
BIN_DIR="$HOME/bin"
KWIN_DIR="$HOME/.local/share/kwin/scripts/dictation"
UNIT_DIR="$HOME/.config/systemd/user"
TOKEN_FILE="$HOME/.config/opencode/gigaam-stt.token"
PORT=8100

MODE="all"
usage() {
  cat <<EOF
Использование: bash linux/install.sh [РЕЖИМ]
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
  printf '  1) Всё: системная диктовка (Ctrl+Alt+V) + плагин OpenCode\n'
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
missing=()
for cmd in python3 ffmpeg curl; do
  command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
if [ "${#missing[@]}" -gt 0 ]; then
  fail "не хватает: ${missing[*]}
  Debian/Ubuntu: sudo apt install ffmpeg curl
  Fedora:        sudo dnf install ffmpeg curl
  Arch:          sudo pacman -S ffmpeg curl"
fi
if [ "$MODE" != "plugin" ]; then
  missing=()
  for cmd in wl-copy ydotool ydotoold setsid notify-send; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    fail "для системного клиента не хватает: ${missing[*]}
  Debian/Ubuntu: sudo apt install wl-clipboard ydotool libnotify-bin
  Fedora:        sudo dnf install wl-clipboard ydotool libnotify
  Arch:          sudo pacman -S wl-clipboard ydotool libnotify"
  fi
  python3 -c "import evdev" >/dev/null 2>&1 \
    || say "ВНИМАНИЕ: пакет evdev не найден — отмена по Esc работать не будет" \
           "(Debian/Ubuntu: python3-evdev, Fedora: python-evdev, Arch: python-evdev)"
  command -v kwriteconfig6 >/dev/null 2>&1 \
    || say "ВНИМАНИЕ: kwriteconfig6 не найден — KWin-скрипт придётся включить вручную"
fi

# --- 2. Сервер (всегда) ----------------------------------------------------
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

# --- 4. Сервер: автозапуск и готовность ------------------------------------
say "запуск сервера"
systemctl --user daemon-reload
systemctl --user enable --now gigaam-stt >/dev/null

say "ожидание сервера (первый запуск скачивает веса ~240 МБ)"
i=0
until curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -ge 150 ] && fail "сервер не ответил за 5 минут — см. journalctl --user -u gigaam-stt"
  sleep 2
done
say "сервер работает: http://127.0.0.1:$PORT/health"

# --- 5. Системный клиент ---------------------------------------------------
if [ "$MODE" != "plugin" ]; then
  say "установка клиентов в $BIN_DIR"
  mkdir -p "$BIN_DIR"
  cp "$ROOT/linux/bin/dictate" "$ROOT/linux/bin/dictate-dbus.py" "$ROOT/linux/bin/dictate-esc-watch" "$BIN_DIR/"
  chmod +x "$BIN_DIR/dictate" "$BIN_DIR/dictate-dbus.py" "$BIN_DIR/dictate-esc-watch"

  say "установка KWin-скрипта"
  mkdir -p "$KWIN_DIR/contents/code"
  cp "$ROOT/linux/kwin/dictation/contents/code/main.js" "$KWIN_DIR/contents/code/main.js"
  cp "$ROOT/linux/kwin/dictation/metadata.json" "$KWIN_DIR/metadata.json"

  say "установка systemd-юнитов и запуск сервисов"
  mkdir -p "$UNIT_DIR"
  cp "$ROOT/linux/systemd/gigaam-dictate.service" "$ROOT/linux/systemd/ydotoold.service" "$UNIT_DIR/"
  systemctl --user daemon-reload
  systemctl --user enable --now gigaam-dictate ydotoold >/dev/null

  if command -v kwriteconfig6 >/dev/null 2>&1; then
    kwriteconfig6 --file kwinrc --group Script --key dictationEnabled true
  fi
fi

# --- 6. Плагин OpenCode ----------------------------------------------------
if [ "$MODE" != "client" ]; then
  bash "$ROOT/opencode/install.sh"
fi

# --- Итог ------------------------------------------------------------------
printf 'Готово. Сервер: %s (логи: journalctl --user -u gigaam-stt), токен: %s\n' "$APP_DIR" "$TOKEN_FILE"
case "$MODE" in
  client)
    cat <<EOF
Системная диктовка:
  хоткей   Ctrl+Alt+V — старт/стоп записи, после стопа текст вставляется
  отмена   Esc во время записи

ВНИМАНИЕ: если KWin-скрипт ещё не загружен (свежая установка), включи его
в «Параметры системы → Рабочий стол → Скрипты KWin → Dictation» или
перезайди в сессию — хоткей появится только после загрузки скрипта.
EOF
    ;;
  plugin)
    printf 'Плагин OpenCode — см. память выше (хоткей Ctrl+R в промпте).\n'
    ;;
  *)
    cat <<EOF
Системная диктовка:
  хоткей   Ctrl+Alt+V — старт/стоп записи, после стопа текст вставляется
  отмена   Esc во время записи
Плагин OpenCode:
  хоткей   Ctrl+R в промпте — старт/стоп, Enter — стоп и автоотправка

ВНИМАНИЕ: если KWin-скрипт ещё не загружен (свежая установка), включи его
в «Параметры системы → Рабочий стол → Скрипты KWin → Dictation» или
перезайди в сессию — хоткей появится только после загрузки скрипта.
EOF
    ;;
esac