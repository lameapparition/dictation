// glass.m — Lua-модуль для Hammerspoon: «liquid glass» кружок диктовки.
//
// Создаёт borderless прозрачное NSWindow c NSGlassEffectView (macOS 26+) —
// настоящее «стекло» с рефракцией и блюром фона, тонированное в красный.
// Окно поверх остальных, не ловит мышь, следует за всеми пространствами.
//
// Lua API:
//   glass.supports_glass()        -> bool (доступен ли NSGlassEffectView)
//   glass.new(opts)               -> handle | nil
//        opts = { size    = 30,   -- диаметр кружка, px
//                 margin  = 48,   -- отступ от нижнего края экрана, px
//                 pad     = 20,   -- запас окна вокруг кружка, px
//                 xoff    = 0,    -- смещение по X от центра (px, для экспериментов)
//                 variant = nil,  -- приватный _variant: (0..23), ставится ДО radius
//                 tint    = { r = 1, g = 0.16, b = 0.12, a = 0.6 } }
//   glass.show(h) / glass.hide(h) / glass.destroy(h)
//   glass.set_scale(h, s)         -- масштаб кружка относительно центра («дыхание»)
//   glass.set_tint_alpha(h, a)    -- прозрачность тинта (0..1)
//   glass.set_window_alpha(h, a)  -- прозрачность всего окна (затухание)
//   glass.set_variant(h, v)       -- приватный set_variant: (перестраивает субслои —
//                                   радиус восстанавливается автоматически)
//   glass.set_interaction(h, v)   -- 0=normal, 1=hovered (>=2 может ронять AppKit)
//   glass.set_scrim(h, v)         -- приватный set_scrimState:
//   glass.set_subdued(h, v)       -- приватный set_subduedState:
//   glass.set_lensing(h, v)       -- приватный set_contentLensing: (рефракция)
//   glass.set_state(h, v)         -- попытка setState:/set_activeState: (активное состояние)
//   glass.set_appearance(h, mode) -- 0=light, 1=dark, 2=auto
//   glass.debug_info(h)           -> таблица: класс и respondsToSelector по селекторам
//
// Варианты стекла (reverse-engineered, electron-liquid-glass/qt-liquid-glass):
//   0=regular 1=clear 2=dock 3=appIcons 4=widgets 5=text 6=avplayer 7=facetime
//   8=controlCenter 9=notificationCenter 10=monogram 11=bubbles 12=identity
//   13=focusBorder 14=focusPlatter 15=keyboard 16=sidebar 17=abuttedSidebar
//   18=inspector 19=control 20=loupe 21=slider 22=camera 23=cartouchePopover
//
// Все вызовы выполняются из main thread (так работает Lua-луп Hammerspoon).
// Память: handle — full userdata с __gc (окно освобождается при сборке мусора
// или при закрытии lua_State, т.е. при reload/выходе Hammerspoon).

#include <AppKit/AppKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include "lua.h"
#include "lauxlib.h"

typedef struct {
    NSWindow *win;
    NSView   *glass;
    double    pad;
    double    baseSize;
    double    r, g, b;
} Orb;

// ---------- безопасные вызовы NSGlassEffectView (без зависимости от SDK) ----

typedef void (*MsgVoidDouble)(id, SEL, double);
typedef void (*MsgVoidObject)(id, SEL, id);
typedef void (*MsgVoidLong)(id, SEL, long long);

static BOOL glass_has(id obj, const char *name) {
    return [obj respondsToSelector:sel_registerName(name)];
}

static void glass_call_double(id obj, const char *name, double v) {
    SEL sel = sel_registerName(name);
    if ([obj respondsToSelector:sel])
        ((MsgVoidDouble)objc_msgSend)(obj, sel, v);
}

static void glass_call_object(id obj, const char *name, id arg) {
    SEL sel = sel_registerName(name);
    if ([obj respondsToSelector:sel])
        ((MsgVoidObject)objc_msgSend)(obj, sel, arg);
}

static void glass_call_private(id obj, const char *name, long long v) {
    SEL sel = sel_registerName(name);
    if ([obj respondsToSelector:sel])
        ((MsgVoidLong)objc_msgSend)(obj, sel, v);
}

// ---------------------------------------------------------------- утилиты --

static Orb *orb_check(lua_State *L, int idx) {
    return luaL_checkudata(L, idx, "glass.orb");
}

static void orb_free(Orb *o) {
    if (!o->win) return;
    [o->win orderOut:nil];
    [o->glass removeFromSuperview];
    [o->glass release];
    [o->win release];
    o->win = nil;
    o->glass = nil;
}

static int orb_gc(lua_State *L) {
    orb_free(orb_check(L, 1));
    return 0;
}

static double opt_number(lua_State *L, const char *key, double def) {
    lua_getfield(L, -1, key);
    double v = def;
    if (lua_isnumber(L, -1)) v = lua_tonumber(L, -1);
    lua_pop(L, 1);
    return v;
}

static void orb_apply_tint(Orb *o, double a) {
    NSColor *c = [NSColor colorWithRed:o->r green:o->g blue:o->b alpha:a];
    if (glass_has(o->glass, "setTintColor:")) {
        glass_call_object(o->glass, "setTintColor:", c);
    } else if (o->glass.layer) {
        // fallback (как в electron-liquid-glass): цвет слоя
        o->glass.layer.backgroundColor = c.CGColor;
    }
}

static void orb_apply_radius(Orb *o, double radius) {
    if (glass_has(o->glass, "setCornerRadius:")) {
        glass_call_double(o->glass, "setCornerRadius:", radius);
    } else if (o->glass.layer) {
        o->glass.layer.cornerRadius = radius;
        o->glass.layer.masksToBounds = YES;
    }
}

// ------------------------------------------------------------- публичное --

static int glass_supports(lua_State *L) {
    lua_pushboolean(L, NSClassFromString(@"NSGlassEffectView") != Nil);
    return 1;
}

static int glass_new(lua_State *L) {
    if (NSClassFromString(@"NSGlassEffectView") == Nil) {
        lua_pushnil(L);
        return 1;
    }
    if (lua_gettop(L) < 1) lua_newtable(L);
    luaL_checktype(L, 1, LUA_TTABLE);

    double size   = opt_number(L, "size", 30);
    double margin = opt_number(L, "margin", 48);
    double pad    = opt_number(L, "pad", 20);
    double xoff   = opt_number(L, "xoff", 0);
    lua_getfield(L, -1, "variant");
    double variant = lua_isnumber(L, -1) ? lua_tonumber(L, -1) : -1; // -1 = не задавать
    lua_pop(L, 1);
    double r = 1, g = 0.16, b = 0.12, a = 0.6;
    lua_getfield(L, -1, "tint");
    if (lua_istable(L, -1)) {
        lua_getfield(L, -1, "r"); if (lua_isnumber(L, -1)) r = lua_tonumber(L, -1); lua_pop(L, 1);
        lua_getfield(L, -1, "g"); if (lua_isnumber(L, -1)) g = lua_tonumber(L, -1); lua_pop(L, 1);
        lua_getfield(L, -1, "b"); if (lua_isnumber(L, -1)) b = lua_tonumber(L, -1); lua_pop(L, 1);
        lua_getfield(L, -1, "a"); if (lua_isnumber(L, -1)) a = lua_tonumber(L, -1); lua_pop(L, 1);
    }
    lua_pop(L, 1); // tint

    // Позиция: по центру снизу (+ xoff), но выше Dock. В Cocoa origin —
    // слева-снизу. visibleFrame.origin.y — верхняя граница зоны Dock (низ
    // видимой области); прижимаем baseline к ней с зазором, чтобы orb не
    // прятался за Dock. Если margin уже больше — уважаем его.
    NSScreen *screen = [NSScreen mainScreen];
    NSRect sf = [screen frame];
    NSRect vf = [screen visibleFrame];
    double winW = size + 2 * pad;
    double winX = (sf.size.width - winW) / 2.0 + xoff;
    double baseY = margin;
    double minBase = vf.origin.y + 8; // зазор над зоной Dock
    if (baseY < minBase) baseY = minBase;

    NSWindow *win = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(winX, baseY, winW, winW)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:NO];
    [win setOpaque:NO];
    [win setBackgroundColor:[NSColor clearColor]];
    [win setHasShadow:NO];
    [win setIgnoresMouseEvents:YES];
    [win setReleasedWhenClosed:NO];
    // Уровень statusBar (25) — выше окна Dock (его слой ~20), но ниже
    // всплывающих меню (101): индикатор не должен прятаться за Dock.
    [win setLevel:NSStatusWindowLevel];
    [win setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces
                             | NSWindowCollectionBehaviorStationary
                             | NSWindowCollectionBehaviorFullScreenAuxiliary
                             | NSWindowCollectionBehaviorIgnoresCycle];

    Class glassCls = NSClassFromString(@"NSGlassEffectView");
    NSView *glass = [[glassCls alloc] initWithFrame:NSMakeRect(pad, pad, size, size)];
    glass.wantsLayer = YES;

    Orb tmp; // временный для применения тинта/радиуса
    tmp.glass = glass;
    tmp.r = r; tmp.g = g; tmp.b = b;

    // Порядок важен: variant перестраивает субслои и может сбросить радиус,
    // поэтому variant — ПЕРВЫМ, потом радиус и тинт (вывод qt-liquid-glass).
    if (variant >= 0)
        glass_call_private(glass, "set_variant:", (long long)variant);
    orb_apply_radius(&tmp, size / 2.0);
    orb_apply_tint(&tmp, a);

    [[win contentView] addSubview:glass];

    Orb *o = lua_newuserdatauv(L, sizeof(Orb), 0);
    o->win = win;
    o->glass = glass;
    o->pad = pad;
    o->baseSize = size;
    o->r = r; o->g = g; o->b = b;

    if (luaL_newmetatable(L, "glass.orb")) { // создан впервые — ставим __gc
        lua_pushcfunction(L, orb_gc);
        lua_setfield(L, -2, "__gc");
    }
    lua_setmetatable(L, -2);
    return 1;
}

static int glass_show(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (o->win) [o->win orderFrontRegardless];
    return 0;
}

static int glass_hide(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (o->win) [o->win orderOut:nil];
    return 0;
}

static int glass_destroy(lua_State *L) {
    orb_free(orb_check(L, 1));
    return 0;
}

// Масштаб кружка относительно центра окна + пропорциональный corner radius.
static int glass_set_scale(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (!o->win) return 0;
    double s = luaL_checknumber(L, 2);
    double cur = o->baseSize * s;
    double cx = o->pad + o->baseSize / 2.0; // окно квадратное — центр по обеим осям
    [o->glass setFrame:NSMakeRect(cx - cur / 2.0, cx - cur / 2.0, cur, cur)];
    orb_apply_radius(o, cur / 2.0);
    return 0;
}

static int glass_set_tint_alpha(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (!o->win) return 0;
    orb_apply_tint(o, luaL_checknumber(L, 2));
    return 0;
}

static int glass_set_window_alpha(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (o->win) [o->win setAlphaValue:luaL_checknumber(L, 2)];
    return 0;
}

// Приватный вариант стиля. Смена variant перестраивает субслои и может сбросить
// радиус — восстанавливаем его сразу (анимация тоже переприменяет каждый кадр).
static int glass_set_variant(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (!o->win) return 0;
    glass_call_private(o->glass, "set_variant:", (long long)luaL_checknumber(L, 2));
    orb_apply_radius(o, o->baseSize / 2.0);
    return 0;
}

// 0=normal, 1=hovered. Значения >= 2 могут ронять AppKit (Swift precondition) —
// обрезаем. Пробуем set_interactionState:, затем set_interaction:.
static int glass_set_interaction(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (!o->win) return 0;
    long long v = (long long)luaL_checknumber(L, 2);
    if (v < 0) v = 0;
    if (v > 1) v = 1;
    if (glass_has(o->glass, "set_interactionState:"))
        glass_call_private(o->glass, "set_interactionState:", v);
    else if (glass_has(o->glass, "set_interaction:"))
        glass_call_private(o->glass, "set_interaction:", v);
    return 0;
}

static int glass_set_scrim(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (o->win) glass_call_private(o->glass, "set_scrimState:", (long long)luaL_checknumber(L, 2));
    return 0;
}

static int glass_set_subdued(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (o->win) glass_call_private(o->glass, "set_subduedState:", (long long)luaL_checknumber(L, 2));
    return 0;
}

static int glass_set_lensing(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (o->win) glass_call_private(o->glass, "set_contentLensing:", (long long)luaL_checknumber(L, 2));
    return 0;
}

// Попытка «активного» состояния стекла (аналог NSVisualEffectView.state).
static int glass_set_state(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (!o->win) return 0;
    long long v = (long long)luaL_checknumber(L, 2);
    if (glass_has(o->glass, "setState:"))
        glass_call_private(o->glass, "setState:", v);
    else if (glass_has(o->glass, "set_activeState:"))
        glass_call_private(o->glass, "set_activeState:", v);
    else if (glass_has(o->glass, "set_state:"))
        glass_call_private(o->glass, "set_state:", v);
    return 0;
}

// 0=light, 1=dark, 2=auto (public NSView.appearance + приватный adaptive).
static int glass_set_appearance(lua_State *L) {
    Orb *o = orb_check(L, 1);
    if (!o->win) return 0;
    int mode = (int)luaL_checknumber(L, 2);
    if (mode == 0)      o->glass.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    else if (mode == 1) o->glass.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    else                o->glass.appearance = nil;
    int clamped = mode < 0 ? 0 : (mode > 2 ? 2 : mode);
    glass_call_private(o->glass, "set_adaptiveAppearance:", (long long)clamped);
    return 0;
}

// Отладка: класс и наличие селекторов.
static int glass_debug_info(lua_State *L) {
    Orb *o = orb_check(L, 1);
    lua_newtable(L);
    lua_pushstring(L, object_getClassName(o->glass ?: (id)o->win));
    lua_setfield(L, -2, "cls");
    static const char *sels[] = {
        "setTintColor:", "setCornerRadius:", "set_variant:", "set_scrimState:",
        "set_subduedState:", "set_contentLensing:", "set_interactionState:",
        "set_interaction:", "_setPath:", "setBlendingMode:", "setState:",
        "set_activeState:", "set_state:", "set_adaptiveAppearance:",
    };
    for (size_t i = 0; i < sizeof(sels) / sizeof(sels[0]); i++) {
        lua_pushboolean(L, o->glass && glass_has(o->glass, sels[i]));
        lua_setfield(L, -2, sels[i]);
    }
    return 1;
}

static const luaL_Reg glass_funcs[] = {
    { "supports_glass",    glass_supports },
    { "new",               glass_new },
    { "show",              glass_show },
    { "hide",              glass_hide },
    { "destroy",           glass_destroy },
    { "set_scale",         glass_set_scale },
    { "set_tint_alpha",    glass_set_tint_alpha },
    { "set_window_alpha",  glass_set_window_alpha },
    { "set_variant",       glass_set_variant },
    { "set_interaction",   glass_set_interaction },
    { "set_scrim",         glass_set_scrim },
    { "set_subdued",       glass_set_subdued },
    { "set_lensing",       glass_set_lensing },
    { "set_state",         glass_set_state },
    { "set_appearance",    glass_set_appearance },
    { "debug_info",        glass_debug_info },
    { NULL, NULL },
};

int luaopen_glass(lua_State *L) {
    luaL_newlib(L, glass_funcs);
    return 1;
}
