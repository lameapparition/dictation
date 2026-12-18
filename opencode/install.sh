#!/bin/sh
# Установка плагина OpenCode gigaam-stt — голосовой ввод внутри промпта
# OpenCode (Ctrl+R старт/стоп, Enter — стоп и автоотправка, Esc — отмена).
#
# Можно запускать и автономно (только плагин), и из mac/install.sh /
# linux/install.sh. GigaAM STT-сервер (порт 8100) должен быть запущен —
# см. основной README репозитория.
#
# Что ставится:
#   ~/.config/opencode/plugins/gigaam-stt/ — файлы плагина (авто-discovery)
#   ~/.config/opencode/gigaam-stt.json    — конфиг (создаётся, если нет;
#                                          capture-дефолты под платформу)
#   ~/.config/opencode/gigaam-stt.token   — токен (создаётся, если нет)
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
PLUGINS_DIR="$CFG_DIR/plugins/gigaam-stt"
CONFIG_FILE="$CFG_DIR/gigaam-stt.json"
TOKEN_FILE="$CFG_DIR/gigaam-stt.token"
EXAMPLE="$ROOT/opencode/gigaam-stt.json.example"

say() { printf '==> %s\n' "$*"; }
fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

command -v ffmpeg >/dev/null 2>&1 || fail "ffmpeg не найден (нужен для записи: brew install ffmpeg / apt install ffmpeg)"

# --- Файлы плагина ---------------------------------------------------------
say "установка плагина в $PLUGINS_DIR"
mkdir -p "$PLUGINS_DIR"
cp "$ROOT"/opencode/plugins/gigaam-stt/tui.tsx \
   "$ROOT"/opencode/plugins/gigaam-stt/config.ts \
   "$ROOT"/opencode/plugins/gigaam-stt/recorder.ts \
   "$ROOT"/opencode/plugins/gigaam-stt/transcribe.ts \
   "$PLUGINS_DIR/"

# --- Конфиг -----------------------------------------------------------------
if [ -f "$CONFIG_FILE" ]; then
  say "конфиг уже есть — не трогаю: $CONFIG_FILE"
else
  say "создание конфига $CONFIG_FILE"
  [ -f "$EXAMPLE" ] || fail "нет образца конфига: $EXAMPLE"
  case "$(uname -s)" in
    Darwin) cp "$EXAMPLE" "$CONFIG_FILE" ;;  # avfoundation / :0
    *)      sed 's/"avfoundation"/"pulse"/; s/"input": ":0"/"input": "default"/' \
                "$EXAMPLE" > "$CONFIG_FILE" ;;  # pulse / default
  esac
fi

# --- Токен -----------------------------------------------------------------
if [ -s "$TOKEN_FILE" ]; then
  say "токен уже есть — не трогаю: $TOKEN_FILE"
else
  say "генерация токена $TOKEN_FILE"
  mkdir -p "$CFG_DIR"
  openssl rand -hex 32 > "$TOKEN_FILE"
  chmod 600 "$TOKEN_FILE"
fi

# --- Памятки ----------------------------------------------------------------
command -v opencode >/dev/null 2>&1 \
  || say "ВНИМАНИЕ: OpenCode не найден в PATH — плагин заработает после его установки"

cat <<EOF

Плагин установлен. Перезапусти OpenCode.
  хоткей   Ctrl+R — старт/стоп записи (стоп вставляет текст в промпт)
  Enter    во время записи — стоп и автоотправка
  Esc      отмена записи
Конфликт с дефолтным Ctrl+R (переименование сессии) снимается в
~/.config/opencode/cli.json: "keybinds": {"session.rename": "none"}.
Подробности: $PLUGINS_DIR/README.md и opencode/plugins/gigaam-stt/README.md в репо.
EOF