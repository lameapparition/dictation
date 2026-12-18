# Dictation — системная голосовая диктовка (GigaAM STT)

Горячая клавиша **Ctrl+Alt+V** (на Mac — **Ctrl+⌥V**) переключает диктовку:

1. первое нажатие — старт записи (орб-индикатор);
2. второе нажатие — стоп, аудио отправляется на GigaAM STT-сервер,
   распознанный текст вставляется в активное поле.

Тишина → ничего не вставляется (silero VAD-гейт: модель не галлюцинирует
«Okay.»/«Bye» на пустом аудио). Авто-стоп через 120 с — страховка.
Esc — отмена записи.

Одинаковый хоткей и API на обеих машинах (Mac + Linux/myPC), веса модели
заквантованы в **int8** (~240 МБ вместо ~950 МБ), inference быстрый
(RTF ~50 на CPU).

## Архитектура

```
[хоткей-клиент] → [запись с микрофона] → [GigaAM STT-сервер :8100] → [вставка текста]
```

| Каталог | Что |
|---|---|
| `server/` | HTTP-сервер распознавания (FastAPI, CPU-only): gigaam-v4-e2e-rnnt int8 + silero VAD. Общий для обеих машин |
| `mac/` | Клиент macOS: Hammerspoon `dictate.lua` (запись ffmpeg/avfoundation → HTTP → вставка) + `glass.m` — ObjC-модуль орба «liquid glass» (NSGlassEffectView) над Dock |
| `linux/` | Клиент Linux (KDE/Wayland): KWin-скрипт хоткея → D-Bus `org.gigaam.Dictate` → `~/bin/dictate` (запись ffmpeg → ydotool-вставка) |

## Сервер

Модель скачивается автоматически при первом запуске (HF hub, int8-варианты),
VAD — тоже. Нужен `ffmpeg` в PATH.

```bash
cd server
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -r requirements.txt
cp .env.example .env   # вписать токен, chmod 600 .env
.venv/bin/python server.py
```

### Автозапуск

- **macOS**: `server/mac/run.sh` + LaunchAgent `server/mac/com.gigaam-stt.plist`
  → `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.gigaam-stt.plist`
  (RunAtLoad + KeepAlive; логи в `~/gigaam-stt/server.log`).
- **Linux**: user-юнит `server/linux/gigaam-stt.service`
  → `~/.config/systemd/user/`, `systemctl --user daemon-reload &&
  systemctl --user enable --now gigaam-stt` (+ `loginctl enable-linger $USER`
  для автозапуска без логина).

### Эндпоинты

- `POST /transcribe` — multipart `file` (wav/mp3/ogg/m4a — всё через ffmpeg),
  query `language` (ru/en). Ответ: `{text, segments, duration_s, processing_s, rtf}`.
- `POST /v1/audio/transcriptions` — OpenAI-совместимый: поля `file`, `language`,
  `response_format` (`json`|`text`), `model` игнорируется.
- `GET /health` — готовность (без авторизации).

Короткое аудио (≤ `GIGAAM_VAD_MAX_S`, по умолчанию 25 с) распознаётся одним
куском после VAD-гейта; длинное режется silero VAD на сегменты с таймингами.

### Переменные окружения

| Переменная | По умолчанию | Смысл |
|---|---|---|
| `GIGAAM_HOST` | 127.0.0.1 | адрес бинда (на myPC для LAN — 0.0.0.0) |
| `GIGAAM_PORT` | 8100 | порт |
| `GIGAAM_MODEL` | gigaam-v4-e2e-rnnt | id модели onnx-asr |
| `GIGAAM_QUANT` | int8 | квантование (int8/fp16) |
| `GIGAAM_THREADS` | 6 | intra-op потоки onnxruntime |
| `GIGAAM_VAD_MAX_S` | 25 | порог длины для обхода VAD-сегментации |
| `GIGAAM_MAX_UPLOAD_MB` | 200 | лимит загружаемого файла |
| `GIGAAM_API_TOKEN` | — | Bearer-токен (в `.env`, chmod 600) |

## Mac-клиент

Зависимости: Hammerspoon 1.1.1, `ffmpeg` (homebrew), разрешение на микрофон
для Hammerspoon.

1. `dictate.lua` → `~/.hammerspoon/dictate.lua`, в `~/.hammerspoon/init.lua`
   добавить `require("dictate")`.
2. Собрать и установить орб-модуль: `mac/build-glass.sh` (кладёт `glass.so`
   в `~/.hammerspoon/`, перезапускает Hammerspoon). Заголовки Lua 5.4 —
   в `mac/glass-headers/`.
3. Токен для сервера: `~/.config/opencode/gigaam-stt.token` (используется
   и диктовкой, и плагином OpenCode).

Орб: красный frosted-кружок (variant 11) «liquid glass» над Dock,
«дышит» во время записи. Стиль/позицию можно подобрать через `mac/showcase.lua`.

## Linux-клиент (myPC, KDE/Wayland)

Зависимости: `ffmpeg`, `ydotool` + демон `ydotoold`, Python 3 (dbus), KWin.

1. `linux/bin/dictate`, `linux/bin/dictate-dbus.py` → `~/bin/` (chmod +x).
2. D-Bus: `linux/dbus/org.gigaam.Dictate.service` → `~/.local/share/dbus-1/services/`.
3. Юниты: `linux/systemd/gigaam-dictate.service` (dbus-сервис),
   `linux/systemd/ydotoold.service` → `~/.config/systemd/user/`,
   `systemctl --user enable --now gigaam-dictate ydotoold`.
4. KWin-скрипт: `linux/kwin/dictation/` → `~/.local/share/kwin/scripts/dictation/`,
   включить в настройках KWin.

Вставка текста — через `ydotool key` (Ctrl+V); синтетический хоткей для
тестов: `YDOTOOL_SOCKET=/run/user/1000/ydotoold.socket ydotool key -d 120 29 56 47`.

## Тесты

```bash
cd server
.venv/bin/python smoke.py                     # или:
TOKEN=$(grep -oP '(?<=GIGAAM_API_TOKEN=).*' .env)
curl -H "Authorization: Bearer $TOKEN" -F "file=@tests/example.wav" \
  http://127.0.0.1:8100/transcribe
```

Примеры аудио в `server/tests/` (ru/en, короткие и длинные).

## Плагин OpenCode (gigaam-stt)

Конфиг `~/.config/opencode/gigaam-stt.json`: провайдер `openai-compatible`,
endpoint `http://127.0.0.1:8100/v1/audio/transcriptions` (на обеих машинах
сервер теперь локальный), токен — `provider.apiKeyFile` →
`~/.config/opencode/gigaam-stt.token`.