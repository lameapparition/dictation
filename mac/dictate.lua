-- dictate.lua — системная диктовка поверх локального GigaAM STT-сервера (127.0.0.1:8100).
--
--   Ctrl+Option+V  — toggle: 1-е нажатие старт записи, 2-е — стоп и вставка
--   Esc            — отмена записи (работает только пока идёт запись)
--
-- Пайплайн: ffmpeg (avfoundation) -> WAV -> HTTP POST на GigaAM-сервер
-- (тот же эндпоинт, что у плагина opencode gigaam-stt) -> текст вставляется
-- в активное поле через буфер обмена + Cmd+V (надёжно для кириллицы).
-- Тишина (VAD-гейт на сервере) -> пустой текст -> ничего не вставляется.
--
-- Разово нужны разрешения (System Settings -> Privacy & Security):
--   * Accessibility — глобальная горячая клавиша и синтетический Cmd+V
--   * Microphone    — запись звука ffmpeg

local M = {}

-- ============================== Настройки ==============================
local ENDPOINT       = "http://127.0.0.1:8100/v1/audio/transcriptions"
local TOKEN_FILE     = os.getenv("HOME") .. "/.config/opencode/gigaam-stt.token"
local FFMPEG         = "/opt/homebrew/bin/ffmpeg"
local AUDIO_INPUT    = ":0"             -- avfoundation: первый аудиодевайс
local SAMPLE_RATE    = "16000"
local CHANNELS       = "1"
local MAX_SECONDS    = 120              -- авто-стоп как страховка
local CURL_TIMEOUT_S = 120
local ORB_CANVAS     = 68               -- размер canvas (с запасом под свечение), px
local ORB_D          = 30               -- диаметр кружка, px
local ORB_MARGIN     = 48               -- отступ снизу экрана, px
local TMP            = os.getenv("TMPDIR") or "/tmp"
if TMP:sub(-1) ~= "/" then TMP = TMP .. "/" end
-- ========================================================================

local state = "idle" -- idle | recording | stopping | transcribing
local recorder, curlTask
local recordPath
local maxTimer
local escHotkey
local hud

-- ---------------------------------------------------------------- утилиты --

local function notify(message)
  hs.notify.new({ title = "Dictation", informativeText = message }):send()
end

local function readToken()
  local f = io.open(TOKEN_FILE, "r")
  if not f then return nil end
  local token = f:read("*a")
  f:close()
  token = (token:gsub("^%s+", "")):gsub("%s+$", "")
  if token == "" then return nil end
  return token
end

-- Если предыдущий инстанс Hammerspoon умер/перезагрузился посреди записи —
-- прибить осиротевший ffmpeg и убрать остаток аудио. Паттерн строгий
-- (путь к ffmpeg + имя wav), чтобы не задеть посторонние процессы.
local function killStaleRecorder()
  os.execute("pkill -TERM -f '" .. FFMPEG .. ".*gigaam-dictate-' 2>/dev/null; find '"
    .. TMP .. "' -maxdepth 1 -name 'gigaam-dictate-*.wav' -delete 2>/dev/null")
end

-- ------------------------------------------------------------------- HUD --

-- Основной путь — настоящий liquid glass: NSGlassEffectView в прозрачном
-- окне через модуль glass (macOS 26+). Fallback — имитация на hs.canvas
-- (полупрозрачный красный круг со свечением и «дыханием», 30 fps).
local glassOk, glassMod = pcall(require, "glass")
local useGlass = glassOk and glassMod and glassMod.supports_glass()
local glassH

local orbAnim = { timer = nil, t = 0, appear = 0, outT = 0, mode = "recording" }

local function orbElements()
  local c = ORB_CANVAS / 2
  local r = ORB_D / 2
  local function glow(id, pad, alpha)
    return { id = id, type = "circle",
      fillColor = { red = 1, green = 0.16, blue = 0.12, alpha = alpha },
      frame = { x = c - r - pad, y = c - r - pad, w = ORB_D + 2 * pad, h = ORB_D + 2 * pad } }
  end
  return {
    glow("glow3", 10, 0.07),
    glow("glow2", 6, 0.10),
    glow("glow1", 3, 0.14),
    { id = "body", type = "circle",
      fillColor = { red = 1, green = 0.16, blue = 0.12, alpha = 0.60 },
      strokeColor = { white = 1, alpha = 0.35 }, strokeWidth = 1,
      frame = { x = c - r, y = c - r, w = ORB_D, h = ORB_D } },
    { id = "sheen", type = "circle",
      fillColor = { white = 1, alpha = 0.04 },
      frame = { x = c - r + 3, y = c - r + 1, w = ORB_D - 6, h = ORB_D - 6 } },
    { id = "glint", type = "circle",
      fillColor = { white = 1, alpha = 0.55 },
      frame = { x = c - r + 4, y = c - r + 3, w = 9, h = 5.5 } },
  }
end

local function applyOrb()
  if not orbAnim.timer then return end
  if useGlass and glassH then
    local dt = 1 / 30
    orbAnim.appear = math.min(1, orbAnim.appear + dt * 5)
    local ease = 1 - (1 - orbAnim.appear) ^ 2
    if orbAnim.mode == "recording" then
      orbAnim.t = orbAnim.t + dt
      local s = math.sin(orbAnim.t * 2 * math.pi / 2.4)
      glassMod.set_scale(glassH, math.max(ease * (1 + 0.06 * s), 0.02))
      glassMod.set_tint_alpha(glassH, (0.72 + 0.13 * (0.5 + 0.5 * s)) * ease)
    elseif orbAnim.mode == "out" then
      orbAnim.outT = orbAnim.outT + dt
      local k = 1 - orbAnim.outT * 6 -- угасание ~0.17 с
      if k <= 0.03 then
        orbAnim.timer:stop(); orbAnim.timer = nil
        glassMod.destroy(glassH); glassH = nil
        return
      end
      glassMod.set_window_alpha(glassH, k)
    else -- спокойный режим: stopping / transcribing
      glassMod.set_scale(glassH, ease * 0.97)
      glassMod.set_tint_alpha(glassH, 0.35 * ease)
    end
    return
  end
  if not hud then return end
  local dt = 1 / 30
  orbAnim.appear = math.min(1, orbAnim.appear + dt * 5)
  local ease = 1 - (1 - orbAnim.appear) ^ 2
  local breathe, bodyA, glowA, rimA, sheenA, glintA
  if orbAnim.mode == "recording" then
    orbAnim.t = orbAnim.t + dt
    local s = math.sin(orbAnim.t * 2 * math.pi / 2.4)
    breathe = 1 + 0.06 * s
    bodyA = 0.58 + 0.10 * (0.5 + 0.5 * s)
    glowA = 0.75 + 0.25 * (0.5 + 0.5 * s)
    rimA, sheenA, glintA = 0.35, 0.04, 0.55
  elseif orbAnim.mode == "out" then
    orbAnim.outT = orbAnim.outT + dt
    local k = 1 - orbAnim.outT * 6 -- угасание ~0.17 с
    if k <= 0.03 then
      orbAnim.timer:stop(); orbAnim.timer = nil
      if hud then hud:delete(); hud = nil end
      return
    end
    breathe = 1
    ease = ease * k
    bodyA, glowA, rimA, sheenA, glintA = 0.55 * k, 0.70 * k, 0.30 * k, 0.04 * k, 0.50 * k
  else -- спокойный режим: stopping / transcribing
    breathe = 0.97
    bodyA, glowA, rimA, sheenA, glintA = 0.35, 0.45, 0.22, 0.03, 0.30
  end
  local scale = ease * breathe
  local c = ORB_CANVAS / 2
  local function circ(id, rad, dy)
    hud[id].frame = { x = c - rad, y = c + (dy or 0) - rad, w = rad * 2, h = rad * 2 }
  end
  circ("glow3", (ORB_D / 2 + 10) * scale)
  hud.glow3.fillColor = { red = 1, green = 0.16, blue = 0.12, alpha = 0.05 * glowA * ease }
  circ("glow2", (ORB_D / 2 + 6) * scale)
  hud.glow2.fillColor = { red = 1, green = 0.16, blue = 0.12, alpha = 0.08 * glowA * ease }
  circ("glow1", (ORB_D / 2 + 3) * scale)
  hud.glow1.fillColor = { red = 1, green = 0.16, blue = 0.12, alpha = 0.11 * glowA * ease }
  circ("body", (ORB_D / 2) * scale)
  hud.body.fillColor = { red = 1, green = 0.16, blue = 0.12, alpha = bodyA * ease }
  hud.body.strokeColor = { white = 1, alpha = rimA * ease }
  circ("sheen", (ORB_D / 2 - 3) * scale, -1.5 * scale)
  hud.sheen.fillColor = { white = 1, alpha = sheenA * ease }
  -- блик (эллипс): позиция и размер масштабируются вместе с кружком
  hud.glint.frame = {
    x = c - (ORB_D / 2) * scale + 4 * scale,
    y = c - (ORB_D / 2) * scale + 3 * scale,
    w = 9 * scale, h = 5.5 * scale,
  }
  hud.glint.fillColor = { white = 1, alpha = glintA * ease }
end

local function showOrb(mode)
  if hud then hud:delete(); hud = nil end
  if orbAnim.timer then orbAnim.timer:stop(); orbAnim.timer = nil end
  if useGlass then
    if glassH then glassMod.destroy(glassH); glassH = nil end
    glassH = glassMod.new({
      size = ORB_D, margin = ORB_MARGIN, pad = 20, variant = 11, -- frosted
      tint = { r = 1, g = 0.16, b = 0.12, a = 0.8 },
    })
    if glassH then
      glassMod.show(glassH)
      orbAnim = { timer = hs.timer.doEvery(1 / 30, applyOrb),
                  t = 0, appear = 0, outT = 0, mode = mode or "recording" }
      applyOrb()
      return
    end
    useGlass = false -- модуль не смог создать окно — падаем на canvas
  end
  local f = hs.screen.mainScreen():frame()
  hud = hs.canvas.new({
    x = math.floor((f.w - ORB_CANVAS) / 2) + f.x,
    y = f.h - ORB_MARGIN - ORB_CANVAS,
    w = ORB_CANVAS,
    h = ORB_CANVAS,
  })
  hud:appendElements(orbElements())
  hud:show()
  orbAnim = { timer = hs.timer.doEvery(1 / 30, applyOrb),
              t = 0, appear = 0, outT = 0, mode = mode or "recording" }
  applyOrb()
end

local function setOrbMode(mode)
  if orbAnim.timer then orbAnim.mode = mode end
end

local function hideHUD()
  if not hud and not glassH then return end
  if orbAnim.timer then
    if orbAnim.mode ~= "out" then
      orbAnim.mode = "out"
      orbAnim.outT = 0
    end
  else
    hud:delete()
    hud = nil
  end
end
-- ----------------------------------------------------------- вставка/HTTP --

local function paste(text)
  local old = hs.pasteboard.getContents()
  hs.pasteboard.setContents(text)
  hs.eventtap.keyStroke({"cmd"}, "v")
  hs.timer.doAfter(0.35, function()
    if old ~= nil and old ~= "" then hs.pasteboard.setContents(old) end
  end)
end

local function transcribe(path)
  state = "transcribing"
  local token = readToken()
  if not token then
    hideHUD()
    state = "idle"
    notify("Токен не найден: " .. TOKEN_FILE)
    return
  end
  curlTask = hs.task.new("/usr/bin/curl", function(code, stdout, stderr)
    curlTask = nil
    if state ~= "transcribing" then return end -- отменено пользователем
    if code ~= 0 or stdout == nil or stdout == "" then
      hideHUD(); state = "idle"
      notify("Сервер GigaAM недоступен: " .. ((stderr ~= nil and stderr ~= "") and stderr or ("curl exit " .. tostring(code))))
      return
    end
    local ok, payload = pcall(hs.json.decode, stdout)
    if ok and type(payload) == "table" and type(payload.detail) == "string" then
      -- сервер вернул ошибку (401/400/500): {"detail": "..."}
      hideHUD(); state = "idle"
      notify("Ошибка сервера GigaAM: " .. payload.detail)
      return
    end
    if not ok or type(payload) ~= "table" or type(payload.text) ~= "string" then
      hideHUD(); state = "idle"
      notify("Неожиданный ответ сервера")
      return
    end
    local text = (payload.text:gsub("^%s+", "")):gsub("%s+$", "")
    os.remove(path)
    if text == "" then
      hideHUD(); state = "idle"
      notify("Речь не обнаружена — ничего не вставлено")
    else
      paste(text)
      hideHUD(); state = "idle"
    end
  end, {
    "-s", "--max-time", tostring(CURL_TIMEOUT_S),
    "-H", "Authorization: Bearer " .. token,
    "-F", "file=@" .. path,
    ENDPOINT,
  })
  curlTask:start()
end

-- ------------------------------------------------------- поток состояний --

local function onRecorderExit(code, _stdout, stderr)
  if state == "stopping" then
    transcribe(recordPath)
  elseif state == "recording" then
    -- рекордер умер сам (девайс отвалился и т.п.)
    hideHUD()
    state = "idle"
    if maxTimer then maxTimer:stop(); maxTimer = nil end
    if escHotkey then escHotkey:delete(); escHotkey = nil end
    notify("Запись прервалась: " .. ((stderr ~= nil and stderr ~= "") and stderr:sub(1, 120) or "ffmpeg error"))
  end
  -- state == "idle": отмена — тихо чистим
end

local function bindEsc()
  if escHotkey then return end
  escHotkey = hs.hotkey.bind({}, "escape", function() M.cancel() end)
end

local function unbindEsc()
  if escHotkey then escHotkey:delete(); escHotkey = nil end
end

function M.start()
  if state ~= "idle" then return end
  state = "recording"
  recordPath = TMP .. "gigaam-dictate-" .. os.time() .. ".wav"
  recorder = hs.task.new(FFMPEG, onRecorderExit, {
    "-hide_banner", "-nostdin", "-loglevel", "warning",
    "-f", "avfoundation", "-i", AUDIO_INPUT,
    "-vn", "-acodec", "pcm_s16le", "-ar", SAMPLE_RATE, "-ac", CHANNELS,
    "-y", recordPath,
  })
  if not recorder:start() then
    hideHUD()
    state = "idle"
    notify("Не удалось запустить ffmpeg: " .. FFMPEG)
    return
  end
  showOrb("recording")
  maxTimer = hs.timer.doAfter(MAX_SECONDS, function()
    if state == "recording" then M.stop() end
  end)
  bindEsc()
end

function M.stop()
  if state ~= "recording" then return end
  state = "stopping"
  unbindEsc()
  if maxTimer then maxTimer:stop(); maxTimer = nil end
  setOrbMode("calm")
  if recorder then recorder:terminate() end
end

function M.cancel()
  if state == "recording" then
    state = "idle"
    unbindEsc()
    if maxTimer then maxTimer:stop(); maxTimer = nil end
    hideHUD()
    if recorder then recorder:terminate() end
    if recordPath then os.remove(recordPath); recordPath = nil end
  elseif state == "transcribing" then
    state = "idle"
    hideHUD()
    if curlTask then curlTask:terminate(); curlTask = nil end
  elseif state == "stopping" then
    state = "idle"
    hideHUD()
    if recorder then recorder:terminate() end
    if recordPath then os.remove(recordPath); recordPath = nil end
  end
end

-- ------------------------------------------------------------ инициализация --

killStaleRecorder()

hs.hotkey.bind({ "ctrl", "alt" }, "V", function()
  if state == "idle" then
    M.start()
  elseif state == "recording" then
    M.stop()
  else
    M.cancel()
  end
end)

hs.notify.new({ title = "Dictation", informativeText = "Готова: Ctrl+⌥V — запись, ещё раз — вставка" }):send()

return M