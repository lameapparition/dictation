# Dictation — системная голосовая диктовка (GigaAM STT)

Горячая клавиша **Ctrl+Alt+V** (на Mac — **Ctrl+⌥V**) переключает диктовку:

1. первое нажатие — старт записи (орб-индикатор);
2. второе нажатие — стоп, аудио отправляется на GigaAM STT-сервер,
   распознанный текст вставляется в активное поле.

Детали поведения:

- **Тишина → ничего не вставляется**: VAD-гейт (silero) на сервере отсекает
  пустую запись и фоновый шум.
- **Авто-стоп через 120 с**: страховка от забытой записи.
- **Esc — отмена записи**: аудио выбрасывается без транскрибации.
  Наблюдатель отмены живёт только во время записи, поэтому обычный Esc
  в приложениях не затрагивается (macOS — хоткей Hammerspoon, Linux —
  evdev-наблюдатель `dictate-esc-watch`).

Одинаковый хоткей и API на macOS и Linux. Веса модели заквантованы
в **int8** (~240 МБ вместо ~950 МБ); inference на CPU быстрый —
RTF ~50 (распознавание примерно в 50 раз быстрее реального времени).

Протестировано на:

- **macOS 27.2.1** — Apple Silicon, Hammerspoon 1.1.1;
- **Arch Linux** (rolling на декабрь 2026) — ядро 7.3.8-zen,
  KDE Plasma/KWin 6.8.4, Wayland.

На других версиях возможны отличия — детали зависимостей в разделах ниже.

## Быстрая установка

Из корня репо, одной командой на каждой машине (идемпотентно — повторный
запуск безопасен):

```bash
sh mac/install.sh      # macOS
bash linux/install.sh  # Linux/KDE
```

Установщики проверяют зависимости, генерируют общий токен, разворачивают
сервер в `~/gigaam-stt/` (venv + зависимости) и настраивают автозапуск.
В терминале спросить «что ставить» — или задать флагами:

- `--all` (по умолчанию) — сервер + системный клиент + плагин OpenCode;
- `--client-only` — сервер + системный клиент (диктовка хоткеем
  Ctrl+Alt+V / Ctrl+⌥V в любых приложениях, включая OpenCode);
- `--plugin-only` — сервер + плагин OpenCode (голосовой ввод внутри
  промпта: Ctrl+R, кнопка 🎤 в футере, Enter — стоп и автоотправка).

Только плагин (сервер уже стоит) — автономно: `sh opencode/install.sh`.

Ручные шаги — ниже.

## Архитектура

```
[хоткей-клиент] → [запись с микрофона] → [GigaAM STT-сервер :8100] → [вставка текста]
```

| Каталог | Что |
|---|---|
| `server/` | HTTP-сервер распознавания (FastAPI, CPU-only): gigaam-v4-e2e-rnnt int8 + silero VAD; запускается локально на каждой машине |
| `mac/` | Клиент macOS: Hammerspoon `dictate.lua` (запись ffmpeg/avfoundation → HTTP → вставка) + `glass.m` — ObjC-модуль орба «liquid glass» (NSGlassEffectView) над Dock; `install.sh` — установка стека |
| `linux/` | Клиент Linux (KDE/Wayland): KWin-скрипт хоткея → D-Bus `org.gigaam.Dictate` → `~/bin/dictate` (запись ffmpeg → ydotool-вставка); `install.sh` — установка всего стека |
| `opencode/` | Плагин OpenCode: голосовой ввод внутри промпта (`Ctrl+R`) + пример конфига; `install.sh` — автономная установка плагина |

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

- **macOS**: скопируй `server/mac/run.sh` в `~/gigaam-stt/` и
  `server/mac/com.gigaam-stt.plist` в `~/Library/LaunchAgents/`
  (в plist плейсхолдер `__HOME__` — замени на путь своего домашнего
  каталога; `mac/install.sh` делает это сам),
  затем `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.gigaam-stt.plist`
  (RunAtLoad + KeepAlive; логи в `~/gigaam-stt/server.log`).
- **Linux**: код сервера — в `~/gigaam-stt/` (юнит ссылается на `%h/gigaam-stt`),
  user-юнит `server/linux/gigaam-stt.service`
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
| `GIGAAM_HOST` | 127.0.0.1 | адрес бинда |
| `GIGAAM_PORT` | 8100 | порт |
| `GIGAAM_MODEL` | gigaam-v4-e2e-rnnt | id модели onnx-asr |
| `GIGAAM_QUANT` | int8 | квантование (int8/fp16) |
| `GIGAAM_THREADS` | 8 | intra-op потоки onnxruntime |
| `GIGAAM_VAD_MAX_S` | 25 | порог длины для обхода VAD-сегментации |
| `GIGAAM_MAX_UPLOAD_MB` | 200 | лимит загружаемого файла |
| `GIGAAM_API_TOKEN` | — | Bearer-токен (в `.env`, chmod 600) |

## Производительность

Замеры на тестовых аудио из `server/tests/` (русская речь: 11.3 с и 71.3 с
с VAD-сегментацией), int8-квантование, запросы по localhost HTTP:

| Метрика | macOS 27.2.1 — M3 Pro, 12 ядер, GIGAAM_THREADS=6 | Arch Linux — Ryzen 7 5800X, 8 ядер / 16 потоков, GIGAAM_THREADS=8 |
|---|---|---|
| Распознавание 11.3 с аудио | 0.33 с end-to-end (сервер: 0.21 с), RTF ~55 | 0.32 с (сервер: 0.27 с), RTF ~42 |
| Распознавание 71.3 с аудио (VAD) | 1.23 с (сервер: 1.16 с), RTF ~61 | 1.87 с (сервер: 1.8 с), RTF ~40 |
| Нагрузка ЦП во время распознавания | ~4.5–7 ядер | ~9–11 ядер (с учётом hyper-threading) |
| RAM в покое (модель загружена) | ~460 МБ | ~520–580 МБ |
| RAM пик во время распознавания | ~500 МБ | ~660 МБ |
| Старт до готовности (кэш модели) | ~0.7 с | ~1.0 с |
| Модель на диске (int8) | ~248 МБ | ~245 МБ |
| venv с зависимостями | ~144 МБ | ~213 МБ |

RTF — во сколько раз распознавание быстрее реального времени. Первый прогон
после старта сервера может быть чуть медленнее последующих (прогрев).

## MacOS-клиент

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

## Linux-клиент

Зависимости: `ffmpeg`, `ydotool` + демон `ydotoold`, `wl-copy` (пакет
wl-clipboard), Python 3 (dbus, gi), KWin; для отмены по Esc — `python-evdev`
(пакет evdev для Python 3).

1. `linux/bin/dictate`, `linux/bin/dictate-dbus.py`,
   `linux/bin/dictate-esc-watch` → `~/bin/` (chmod +x).
2. Юниты: `linux/systemd/gigaam-dictate.service` (dbus-сервис),
   `linux/systemd/ydotoold.service` → `~/.config/systemd/user/`,
   `systemctl --user enable --now gigaam-dictate ydotoold`.
3. KWin-скрипт: `linux/kwin/dictation/` → `~/.local/share/kwin/scripts/dictation/`,
   включить в настройках KWin.

Вставка текста — через `ydotool key` (Ctrl+V); синтетический хоткей для
тестов (toggle: запись ↔ стоп+вставка):
`YDOTOOL_SOCKET=/run/user/1000/ydotoold.socket ydotool key -d 200 29:1 56:1 47:1 47:0 56:0 29:0`.

## Тесты

```bash
cd server
.venv/bin/python smoke.py                     # или:
TOKEN=$(sed -n 's/^GIGAAM_API_TOKEN=//p' .env)
curl -H "Authorization: Bearer $TOKEN" -F "file=@tests/example.wav" \
  http://127.0.0.1:8100/transcribe
```

Примеры аудио в `server/tests/` (ru/en, короткие и длинные).

## Плагин OpenCode (голосовой ввод внутри OpenCode)

Отдельный компонент стека: диктовка прямо в промпте OpenCode — `Ctrl+R`
старт/стоп (стоп вставляет текст), `Enter` — стоп и автоотправка, `Esc` —
отмена, кнопка 🎤 в футере. Исходники — в `opencode/plugins/gigaam-stt/`
(TypeScript, без npm-зависимостей; ffmpeg нужен только для записи).

Установка:

1. Скопируй `opencode/plugins/gigaam-stt/*.ts(x)` →
   `~/.config/opencode/plugins/gigaam-stt/` (авто-discovery плагинов).
2. `opencode/gigaam-stt.json.example` → `~/.config/opencode/gigaam-stt.json`
   (на Linux — `pulse`/`default` вместо `avfoundation`/`:0`) и там же
   `gigaam-stt.token` (chmod 600, тот же токен, что у сервера).
3. Разрешение конфликта с дефолтным `Ctrl+R` (переименование сессии):
   `"keybinds": {"session.rename": "none"}` в `~/.config/opencode/cli.json`.
4. Перезапусти OpenCode.

Endpoint по умолчанию — локальный сервер `http://127.0.0.1:8100/...`
(guard конфига: только https или private/local хосты). Подробности и
полная таблица полей — в `opencode/plugins/gigaam-stt/README.md`.