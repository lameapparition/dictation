# gigaam-stt — плагин голосового ввода для OpenCode

Минимальный V2-плагин: запись с микрофона → GigaAM STT (локальный сервер,
порт 8100) → вставка текста в промпт. Без внешних зависимостей (ffmpeg нужен
только для кодирования аудио в WAV 16 кГц моно).

## Управление

- `Ctrl+R` — старт записи; второй `Ctrl+R` — стоп и вставка текста в промпт.
- `Enter` во время записи — стоп и автоотправка.
- `Esc` — отмена записи.
- TUI-индикатор в начале футера (слева от пути, левый клик): в покое —
  зелёный квадрат ■ и надпись «record» (клик — старт записи); во время
  записи — бегущий красный квадрат по полым клеткам ⬝ (в том же стиле,
  что индикатор «модель думает» в футере OpenCode) и «recording»
  (клик — стоп и вставка). Стоп — `Ctrl+R` или `Enter`, отмена — `Esc`.
  Во время транскрибации индикатор скрыт (отмена — `Esc`). Путь и
  подсказки справа остаются видимыми. Требуется терминал с поддержкой
  мыши (SGR); хоткеи работают всегда.
- Конфликт с дефолтным `Ctrl+R` (переименование сессии) снимается:
  `"keybinds": {"session.rename": "none"}` в `~/.config/opencode/cli.json`.
- Если вы ничего не сказали (или только шум), серверный VAD-гейт (silero)
  вернёт пустой текст — в промпт ничего не вставится, покажется тост
  «No speech detected».

## Файлы плагина

- `tui.tsx` — хоткей, ■-индикатор состояния в футере промпта, вставка текста
- `config.ts` — чтение/валидация `gigaam-stt.json`; guard endpoint'ов:
  только https или private/local хосты (loopback, RFC1918, `*.local`)
- `recorder.ts` — запись через ffmpeg → WAV 16 кГц моно
- `transcribe.ts` — multipart-запрос к STT, `Authorization: Bearer`, парсинг `text`

## Конфиг: `~/.config/opencode/gigaam-stt.json`

Образец — `opencode/gigaam-stt.json.example` в корень репо. Если файла нет,
используются дефолты: endpoint `http://127.0.0.1:8100/v1/audio/transcriptions`,
запись автоматически (macOS: avfoundation `:0`, Linux: pulse `default`).

| Поле | Смысл |
|---|---|
| `keybind` | хоткей записи (по умолчанию `ctrl+r`) |
| `capture.ffmpegPath` | путь к ffmpeg (по умолчанию `ffmpeg` из PATH) |
| `capture.inputFormat` / `input` | macOS: `avfoundation` / `:0`; Linux: `pulse` / `default` |
| `capture.sampleRate`, `channels` | 16000, 1 |
| `capture.maxSeconds` | лимит записи (120) |
| `capture.minBytes` | порог «запись не пустая» |
| `provider.endpoint` | STT-сервер (по умолчанию локальный; guard: https или private-хосты) |
| `provider.model` | `gigaam-v4-e2e-rnnt` (игнорируется сервером) |
| `provider.apiKeyEnv` | имя env-переменной с токеном (имеет приоритет над файлом) |
| `provider.apiKeyFile` | файл с токеном; относительный путь — от каталога конфига |
| `provider.language` | `ru`/`en` или `""` (авто-определение) |
| `provider.timeoutSeconds` | таймаут запроса (120) |
| `output.appendTrailingSpace` | добавлять пробел после вставки |

## Токен

`~/.config/opencode/gigaam-stt.token` (chmod 600, одна строка) — отправляется как
`Authorization: Bearer <token>`. Сервер без валидного токена отвечает 401.

Смена токена: обновить файл токена и `~/gigaam-stt/.env` на машине с сервером →
перезапустить сервер (launchd-агент / `systemctl --user restart gigaam-stt`) →
перезапустить OpenCode.

## Установка

1. Скопировать 4 файла (`tui.tsx`, `config.ts`, `recorder.ts`, `transcribe.ts`)
   в `~/.config/opencode/plugins/gigaam-stt/` — авто-discovery, без npm-зависимостей.
2. Создать `~/.config/opencode/gigaam-stt.json` (по образцу) и
   `gigaam-stt.token` (chmod 600).
3. ffmpeg в PATH (macOS: `brew install ffmpeg`).
4. Перезапустить OpenCode (после любых изменений кода плагина и `cli.json`).

## Сервер и системная диктовка

GigaAM STT-сервер (порт 8100) — тот же, что используется для системной
диктовки в любых программах (глобальная горячая клавиша Ctrl+Alt+V /
Ctrl+⌥V): см. основной README репозитория (`server/`, `mac/`, `linux/`).