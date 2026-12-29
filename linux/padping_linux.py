import glob
import os
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from typing import Dict, List, Optional

import evdev
import pystray
from PIL import Image, ImageDraw


@dataclass
class PadState:
    path: str
    name: str
    connection: str
    deltas: deque = field(default_factory=lambda: deque(maxlen=120))
    last_ts: float = 0.0
    avg_ms: Optional[float] = None
    hz: Optional[int] = None
    battery: Optional[int] = None

    @property
    def idle(self) -> bool:
        return (time.monotonic() - self.last_ts) > 2.0

    @property
    def color(self) -> str:
        if self.avg_ms is None or self.idle:
            return "#9aa0a6"
        if self.avg_ms > 30:
            return "#ef4444"
        if self.avg_ms > 16:
            return "#f59e0b"
        return "#22c55e"


def is_gamepad(dev: evdev.InputDevice) -> bool:
    caps = dev.capabilities()
    if evdev.ecodes.EV_KEY not in caps:
        return False
    keys = set(caps[evdev.ecodes.EV_KEY])
    return bool(keys & {evdev.ecodes.BTN_GAMEPAD, evdev.ecodes.BTN_SOUTH, evdev.ecodes.BTN_TRIGGER})


def detect_connection(dev: evdev.InputDevice) -> str:
    # BUS_BLUETOOTH = 0x05, BUS_USB = 0x03
    if dev.info.bustype == 0x05:
        return "Bluetooth"
    lower = dev.name.lower()
    if any(k in lower for k in ("dongle", "receiver", "adapter", "wireless", "2.4g")):
        return "Wireless adapter"
    return "Wired"


def read_controller_battery() -> Optional[int]:
    for cap_file in glob.glob("/sys/class/power_supply/*/capacity"):
        folder = os.path.dirname(cap_file).lower()
        if any(k in folder for k in ("sony", "dualsense", "nintendo", "xbox", "hid", "gamepad", "controller")):
            try:
                with open(cap_file, "r", encoding="utf-8") as f:
                    return int(f.read().strip())
            except Exception:
                continue
    return None


def make_tray_icon(hex_color: str) -> Image.Image:
    img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle([8, 20, 56, 46], radius=12, outline="white", width=4)
    d.line([18, 33, 28, 33], fill="white", width=3)
    d.line([23, 28, 23, 38], fill="white", width=3)
    d.ellipse([38, 28, 43, 33], outline="white", width=2)
    d.ellipse([44, 34, 49, 39], outline="white", width=2)
    d.ellipse([26, 5, 38, 17], fill=hex_color)
    return img


class PadPingLinux:
    def __init__(self):
        self.pads: Dict[str, PadState] = {}
        self.selected: Optional[str] = None
        self.stop_event = threading.Event()
        self.lock = threading.Lock()
        self.icon = pystray.Icon("PadPing", make_tray_icon("#9aa0a6"), "PadPing")

    def _reader(self, path: str):
        try:
            dev = evdev.InputDevice(path)
        except Exception:
            return
        try:
            for event in dev.read_loop():
                if self.stop_event.is_set():
                    break
                if event.type != evdev.ecodes.EV_SYN:
                    continue
                now = time.monotonic()
                with self.lock:
                    pad = self.pads.get(path)
                    if not pad:
                        break
                    if pad.last_ts > 0:
                        dt = (now - pad.last_ts) * 1000.0
                        if 0.2 <= dt <= 250.0:
                            pad.deltas.append(dt)
                    pad.last_ts = now
        except Exception:
            pass
        finally:
            try:
                dev.close()
            except Exception:
                pass
            with self.lock:
                self.pads.pop(path, None)
                if self.selected == path:
                    self.selected = next(iter(self.pads), None)

    def _scanner(self):
        threads: Dict[str, threading.Thread] = {}
        while not self.stop_event.is_set():
            for path in evdev.list_devices():
                if path in threads and threads[path].is_alive():
                    continue
                try:
                    dev = evdev.InputDevice(path)
                    if is_gamepad(dev):
                        name = dev.name.strip() or "Controller"
                        conn = detect_connection(dev)
                        dev.close()
                        with self.lock:
                            self.pads[path] = PadState(path=path, name=name, connection=conn)
                            if self.selected is None:
                                self.selected = path
                        t = threading.Thread(target=self._reader, args=(path,), daemon=True)
                        threads[path] = t
                        t.start()
                    else:
                        dev.close()
                except Exception:
                    continue

            bat = read_controller_battery()
            with self.lock:
                for pad in self.pads.values():
                    if pad.deltas and not pad.idle:
                        avg = sum(pad.deltas) / len(pad.deltas)
                        pad.avg_ms = avg
                        pad.hz = int(round(1000.0 / avg)) if avg > 0 else None
                    if bat is not None:
                        pad.battery = bat

            self._refresh_tray()
            self.stop_event.wait(1.0)

    def _primary(self) -> Optional[PadState]:
        if self.selected and self.selected in self.pads:
            return self.pads[self.selected]
        return next(iter(self.pads.values()), None)

    def _build_menu(self) -> pystray.Menu:
        items: List[pystray.MenuItem] = []
        with self.lock:
            primary = self._primary()
            if not primary:
                items.append(pystray.MenuItem("No controller connected", None, enabled=False))
            else:
                if primary.avg_ms is not None and not primary.idle:
                    items.append(pystray.MenuItem(f"{primary.name}: {primary.avg_ms:.0f} ms ({primary.hz} Hz)", None, enabled=False))
                else:
                    items.append(pystray.MenuItem(f"{primary.name}: Idle (move stick)", None, enabled=False))
                items.append(pystray.MenuItem(f"Connection: {primary.connection}", None, enabled=False))
                if primary.battery is not None:
                    low = " (Low)" if primary.battery <= 20 else ""
                    items.append(pystray.MenuItem(f"Battery: {primary.battery}%{low}", None, enabled=False))

                if len(self.pads) > 1:
                    items.append(pystray.Menu.SEPARATOR)
                    for path, pad in self.pads.items():
                        def _select(_icon, _item, p=path):
                            with self.lock:
                                self.selected = p
                            self._refresh_tray()
                        items.append(pystray.MenuItem(pad.name, _select, checked=lambda _i, p=path: self.selected == p))

        items.append(pystray.Menu.SEPARATOR)
        items.append(pystray.MenuItem("Quit", self.quit))
        return pystray.Menu(*items)

    def _refresh_tray(self):
        with self.lock:
            primary = self._primary()
            if not primary:
                self.icon.icon = make_tray_icon("#9aa0a6")
                self.icon.title = "PadPing — No controller"
            else:
                self.icon.icon = make_tray_icon(primary.color)
                if primary.avg_ms is not None and not primary.idle:
                    self.icon.title = f"PadPing — {primary.avg_ms:.0f} ms ({primary.hz} Hz)"
                else:
                    self.icon.title = f"PadPing — {primary.name} (Idle)"
        self.icon.menu = self._build_menu()

    def quit(self, *_args):
        self.stop_event.set()
        self.icon.stop()

    def run(self):
        threading.Thread(target=self._scanner, daemon=True).start()
        self.icon.run()


if __name__ == "__main__":
    PadPingLinux().run()
