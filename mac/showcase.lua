-- showcase.lua — подбор стиля/позиции орба диктовки (glass-модуль).
-- Запуск из корня репо: hs -c "dofile('$PWD/mac/showcase.lua')"
-- ($PWD раскрывает shell; require("glass") берётся из ~/.hammerspoon).
-- Ряд орбов над Dock «дышит» DURATION секунд, потом исчезает сам.
-- Варианты (electron-liquid-glass js/variants.ts):
--   0=regular 2=dock 8=controlCenter 11=frosted 16=sidebar
--   19=chromatic 23=popover. Production-выбор: 11 (frosted).

local g = require("glass")

local DURATION = 45
local SIZE     = 30
local MARGIN   = 48   -- модуль сам поднимает orb выше зоны Dock (visibleFrame)
local TINT     = { r = 1, g = 0.16, b = 0.12, a = 0.85 }

-- слева направо; nil-variant = baseline (регулярный)
local ROW = {
  { name = "baseline",      variant = nil },
  { name = "sidebar",       variant = 16 },
  { name = "dock",          variant = 2 },
  { name = "popover",       variant = 23 },
  { name = "controlCenter", variant = 8 },
  { name = "frosted",       variant = 11 },
  { name = "chromatic",     variant = 19 },
}

local handles, names = {}, {}
for i, cfg in ipairs(ROW) do
  local xoff = (i - 1) * 75 - (#ROW - 1) * 37.5
  local opts = { size = SIZE, margin = MARGIN, pad = 20, xoff = xoff, tint = TINT }
  if cfg.variant then opts.variant = cfg.variant end
  local h = g.new(opts)
  if h then
    g.show(h)
    handles[#handles + 1] = h
    names[#names + 1] = cfg.name
  end
end

local t = 0
local timer = hs.timer.doEvery(1 / 30, function()
  t = t + 1 / 30
  local s = math.sin(t * 2 * math.pi / 2.4)
  for _, h in ipairs(handles) do
    g.set_scale(h, 1 + 0.06 * s)
    g.set_tint_alpha(h, 0.75 + 0.10 * (0.5 + 0.5 * s))
  end
end)

hs.timer.doAfter(DURATION, function()
  timer:stop()
  for _, h in ipairs(handles) do g.destroy(h) end
end)

print("showcase: " .. table.concat(names, " | ") .. " — " .. DURATION .. "s")