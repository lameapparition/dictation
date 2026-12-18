#!/usr/bin/env python3
"""org.gigaam.Dictate — D-Bus сервис системной диктовки (GigaAM).

Владеет именем org.gigaam.Dictate в сессионной шине и по вызову метода
Toggle запускает ~/bin/dictate (toggle-скрипт: старт/стоп записи).

Вызывается KWin-скриптом «dictation» при нажатии глобальной горячей
клавиши Ctrl+Alt+V (см. ~/.local/share/kwin/scripts/dictation/).

Запускается как systemd user-сервис gigaam-dictate.service.
"""

import os
import subprocess
import sys

import dbus
import dbus.service
import dbus.mainloop.glib
from gi.repository import GLib

NAME = "org.gigaam.Dictate"
OBJ_PATH = "/org/gigaam/Dictate"
IFACE = "org.gigaam.Dictate"
# Скрипт диктовки лежит рядом (в ~/bin)
SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dictate")


class DictateObject(dbus.service.Object):
    @dbus.service.method(IFACE, in_signature="", out_signature="")
    def Toggle(self):
        # Отсоединённый процесс: toggle-скрипт сам управляет состоянием
        # записи (флаг-файл, ffmpeg, транскрибация, вставка).
        subprocess.Popen(
            [SCRIPT],
            start_new_session=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    @dbus.service.method(IFACE, in_signature="", out_signature="")
    def Ping(self):
        """Проверка живости (для диагностики)."""


def main():
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    try:
        bus.request_name(
            NAME,
            dbus.bus.NAME_FLAG_REPLACE_EXISTING
            | dbus.bus.NAME_FLAG_ALLOW_REPLACEMENT,
        )
    except dbus.exceptions.DBusException as exc:
        print(f"gigaam-dictate: не удалось занять {NAME}: {exc}", file=sys.stderr)
        return 1
    DictateObject(bus, OBJ_PATH)
    loop = GLib.MainLoop()
    try:
        loop.run()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())