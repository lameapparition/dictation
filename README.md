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
в **int8** (~240 МБ; fp16 — ~450 МБ); inference на CPU быстрый —
RTF ~30–60 (распознавание в десятки раз быстрее реального времени).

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
  промпта: Ctrl+R, ■-индикатор в футере, Enter — стоп и автоотправка).

Только плагин (сервер уже стоит) — автономно: `sh opencode/install.sh`.

Ручные шаги — ниже.

## Архитектура

```
[хоткей-клиент] → [запись с микрофона] → [GigaAM STT-сервер :8100] → [вставка текста]
```

| Каталог | Что |
|---|---|
| `server/` | HTTP-сервер распознавания (FastAPI, CPU-only): gigaam-v4-e2e-rnnt int8 + silero VAD; запускается локально |
| `mac/` | Клиент macOS: Hammerspoon `dictate.lua` (запись ffmpeg/avfoundation → HTTP → вставка) + `glass.m` — ObjC-модуль орба «liquid glass» (NSGlassEffectView) над Dock |
| `linux/` | Клиент Linux (KDE/Wayland): KWin-скрипт хоткея → D-Bus `org.gigaam.Dictate` → `~/bin/dictate` (запись ffmpeg → ydotool-вставка) |
| `opencode/` | Плагин OpenCode: голосовой ввод внутри промпта (`Ctrl+R`) + пример конфига |

Установка — установщиками `mac/install.sh`, `linux/install.sh`,
`opencode/install.sh` (см. «Быстрая установка»).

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
с VAD-сегментацией), запросы по localhost HTTP.

### int8-квантование (по умолчанию)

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

### fp16 (без int8-квантования)

| Метрика | macOS 27.2.1 — M3 Pro, 12 ядер, GIGAAM_THREADS=6 | Arch Linux — Ryzen 7 5800X, 8 ядер / 16 потоков, GIGAAM_THREADS=8 |
|---|---|---|
| Распознавание 11.3 с аудио | 0.40 с end-to-end (сервер: 0.26 с), RTF ~43 | 0.39 с (сервер: 0.34 с), RTF ~34 |
| Распознавание 71.3 с аудио (VAD) | 2.19 с (сервер: 2.12 с), RTF ~34 | 2.62 с (сервер: 2.55 с), RTF ~28 |
| Нагрузка ЦП во время распознавания | ~4.5–6.5 ядер | ~9–10.5 ядер (с учётом hyper-threading) |
| RAM в покое (модель загружена) | ~1.1–1.5 ГБ | ~1.1–1.7 ГБ |
| RAM пик во время распознавания | ~1.3–1.5 ГБ | ~1.8 ГБ |
| Старт до готовности (кэш модели) | ~1.0 с | ~1.5 с |
| Модель на диске (fp16) | ~452 МБ | ~452 МБ |

fp16 примерно в 1.5 раза медленнее int8 и занимает в 2–3 раза больше RAM,
но даёт более точные веса без квантования; первый старт с fp16
дополнительно скачивает модель (~450 МБ).

RTF — во сколько раз распознавание быстрее реального времени. Первый прогон
после старта сервера может быть чуть медленнее последующих (прогрев).

## MacOS-клиент

Как работает: хоткей **Ctrl+⌥V** пишет с микрофона через ffmpeg
(avfoundation), затем текст вставляется в активное поле через буфер обмена
и синтетический Cmd+V (старое содержимое буфера восстанавливается — надёжно
для кириллицы). Индикатор записи — «дышащий» frosted-кружок «liquid glass»
(NSGlassEffectView) над Dock.

Зависимости: Hammerspoon 1.1.1, `ffmpeg` (homebrew), разрешения
**Accessibility** и **Microphone** (System Settings → Privacy & Security —
глобальная горячая клавиша, синтетический Cmd+V и запись звука).

Установка — `mac/install.sh` (см. «Быстрая установка»): кладёт `dictate.lua`
в `~/.hammerspoon/`, подключает `require("dictate")` в `init.lua`, собирает
орб-модуль `glass.so` из `mac/glass.m` и перезапускает Hammerspoon.

Настройки — в начале `dictate.lua`: endpoint сервера, путь к токену, путь к
ffmpeg, устройство записи, таймер авто-стопа, размер и отступ орба. Токен
— `~/.config/opencode/gigaam-stt.token` (общий для всех компонентов).
Внешний вид орба можно подобрать вживую через `mac/showcase.lua`.

## Linux-клиент

Как работает (KDE Plasma, Wayland и XWayland): KWin-скрипт ловит хоткей
**Ctrl+Alt+V** → D-Bus-сервис `org.gigaam.Dictate` → `~/bin/dictate` пишет
с микрофона (ffmpeg/pulse) и отправляет на сервер → текст вставляется через
`wl-copy` + синтетический Ctrl+V от `ydotool` (работает и для XWayland-
приложений). Отмену по Esc обеспечивает evdev-наблюдатель
`dictate-esc-watch` — активен только во время записи.

Зависимости: `ffmpeg`, `ydotool` + демон `ydotoold`, `wl-clipboard`,
Python 3 (`dbus`, `gi`), `python-evdev` (для отмены по Esc), KWin.

Установка — `linux/install.sh` (см. «Быстрая установка»): разложит клиенты,
KWin-скрипт и systemd-юниты (сервер, D-Bus-сервис, `ydotoold`) и запустит их.
После свежей установки включите скрипт Dictation в настройках KWin
(или перезайдите в сессию) — хоткей появится только после его загрузки.

Настройки — в начале `~/bin/dictate`: endpoint сервера, путь к токену,
таймер авто-стопа, параметры записи. Токен — тот же файл, что и на macOS.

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

Отдельный компонент стека — диктовка прямо в промпте OpenCode.
Системная диктовка работает и внутри OpenCode (вставка в активное поле),
а плагин добавляет удобства именно промпта:

- **Ctrl+R** — старт/стоп записи (стоп вставляет текст в промпт);
- **Enter** во время записи — стоп и автоотправка;
- **Esc** — отмена записи;
- **■-индикатор в футере** — зелёный квадрат и «record» в покое, бегущий
  красный квадрат по полым клеткам и «recording» во время записи;
  клик — старт/стоп;
- исходники — `opencode/plugins/gigaam-stt/` (TypeScript, без npm-
  зависимостей; ffmpeg нужен только для записи).

Установка — `opencode/install.sh` (либо через `mac/install.sh` /
`linux/install.sh` в режимах `--all` / `--plugin-only`, см. «Быстрая
установка»): кладёт файлы плагина в `~/.config/opencode/plugins/gigaam-stt/`
(авто-discovery OpenCode), создаёт конфиг `gigaam-stt.json`, если его нет
(дефолты записи под платформу: macOS — `avfoundation`/`:0`, Linux —
`pulse`/`default`), и токен, если его нет. Существующие файлы не
перезаписывает.

Перезапустите OpenCode после установки. Токен — `gigaam-stt.token` рядом
с конфигом; он должен совпадать с `GIGAAM_API_TOKEN` в `.env` сервера
(иначе 401). Если Ctrl+R конфликтует с дефолтным переименованием сессии —
выставьте `"keybinds": {"session.rename": "none"}` в
`~/.config/opencode/cli.json`.

Endpoint по умолчанию — локальный сервер `http://127.0.0.1:8100/...`
(guard конфига плагина: только https или private/local хосты). Полная
таблица полей — в `opencode/plugins/gigaam-stt/README.md`.

## Благодарности

Орб «liquid glass» на macOS опирается на исследования приватного
API Apple `NSGlassEffectView`:

- [electron-liquid-glass](https://github.com/Meridius-Labs/electron-liquid-glass)
  — реверс-инжиниринг приватного API и соответствие вариантов стекла;
- [qt-liquid-glass](https://github.com/fsalinas26/qt-liquid-glass)
  — нативный порт и выводы о порядке настройки эффекта.

Код этих проектов не используется: орб — самостоятельный ObjC-модуль
для Hammerspoon (`mac/glass.m`), заимствованы только результаты
исследований и приёмы.