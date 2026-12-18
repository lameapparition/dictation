"use strict";

// Глобальная горячая клавиша диктовки (GigaAM).
// При нажатии дёргаем D-Bus метод org.gigaam.Dictate.Toggle —
// сервис gigaam-dictate (dictate-dbus.py) запускает ~/bin/dictate
// (toggle: старт/стоп записи).

function toggleDictation() {
    callDBus("org.gigaam.Dictate", "/org/gigaam/Dictate", "org.gigaam.Dictate", "Toggle");
}

registerShortcut("Dictation", "Toggle GigaAM dictation (record / stop+paste)", "Ctrl+Alt+V", toggleDictation);