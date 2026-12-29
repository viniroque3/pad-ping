import ctypes
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from typing import Dict, List, Optional

import hid
import pystray
from PIL import Image, ImageDraw


# XInput battery helper (Windows)
class XInputBatteryInformation(ctypes.Structure):
    _fields_ = [("BatteryType", ctypes.c_ubyte), ("BatteryLevel", ctypes.c_ubyte)]


def _load_xinput():
    for dll in ("xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll"):
        try:
            return ctypes.windll.LoadLibrary(dll)
        except OSError:
            continue
    return None


XINPUT = _load_xinput()
BATTERY_LEVELS = {0: 5, 1: 25, 2: 65, 3: 100}  # Empty, Low, Medium, Full


@dataclass
class PadState:
    key: str
    name: str
    connection: str
    deltas: deque = field(default_factory=lambda: deque(maxlen=120))
    history: deque = field(default_factory=lambda: deque([0.0] * 30, maxlen=30))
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


def detect_connection(info: dict) -> str:
    text = f"{info.get('product_string', '')} {info.get('manufacturer_string', '')} {info.get('path', b'')}".lower()
    if "bth" in text or "bluetooth" in text:
        return "Bluetooth"
    if any(k in text for k in ("dongle", "receiver", "adapter", "wireless", "2.4g", "lightspeed")):
        return "Wireless adapter"
    return "Wired"


def make_tray_icon(hex_color: str) -> Image.Image:
    img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    # Minimal white-line gamepad outline with status dot
    d.rounded_rectangle([8, 20, 56, 46], radius=12, outline="white", width=4)
    d.line([18, 33, 28, 33], fill="white", width=3)
    d.line([23, 28, 23, 38], fill="white", width=3)
    d.ellipse([38, 28, 43, 33], outline="white", width=2)
    d.ellipse([44, 34, 49, 39], outline="white", width=2)
    d.ellipse([26, 5, 38, 17], fill=hex_color)
    return img


class PadPingWindows:
    def __init__(self):
        self.pads: Dict[str, PadState] = {}
        self.selected: Optional[str] = None
        self.stop_event = threading.Event()
        self.lock = threading.Lock()
        self.icon = pystray.Icon("PadPing", make_tray_icon("#9aa0a6"), "PadPing")

    def _read_xinput_battery(self) -> Optional[int]:
        if not XINPUT or not hasattr(XINPUT, "XInputGetBatteryInformation"):
            return None
        info = XInputBatteryInformation()
        for idx in range(4):
            res = XINPUT.XInputGetBatteryInformation(idx, 0, ctypes.byref(info))
            if res == 0 and info.BatteryType not in (0, 1):  # Disconnected / Wired
                return BATTERY_LEVELS.get(info.BatteryLevel)
        return None

    def _worker(self, dev_info: dict, key: str):
        try:
            dev = hid.device()
            dev.open_path(dev_info["path"])
            dev.set_nonblocking(False)
        except Exception:
            return

        try:
            while not self.stop_event.is_set():
                data = dev.read(64, timeout_ms=500)
                if not data:
                    continue
                now = time.monotonic()
                with self.lock:
                    pad = self.pads.get(key)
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
                self.pads.pop(key, None)
                if self.selected == key:
                    self.selected = next(iter(self.pads), None)

    def _scanner(self):
        active_threads: Dict[str, threading.Thread] = {}
        while not self.stop_event.is_set():
            try:
                devices = hid.enumerate()
            except Exception:
                devices = []

            for info in devices:
                if info.get("usage_page") == 0x01 and info.get("usage") in (0x04, 0x05, 0x08):
                    key = info["path"].decode("utf-8", errors="ignore")
                    if key not in active_threads or not active_threads[key].is_alive():
                        name = (info.get("product_string") or "Controller").strip()
                        conn = detect_connection(info)
                        with self.lock:
                            self.pads[key] = PadState(key=key, name=name, connection=conn)
                            if self.selected is None:
                                self.selected = key
                        t = threading.Thread(target=self._worker, args=(info, key), daemon=True)
                        active_threads[key] = t
                        t.start()

            bat = self._read_xinput_battery()
            with self.lock:
                for pad in self.pads.values():
                    if pad.deltas and not pad.idle:
                        avg = sum(pad.deltas) / len(pad.deltas)
                        pad.avg_ms = avg
                        pad.hz = int(round(1000.0 / avg)) if avg > 0 else None
                        pad.history.append(avg)
                    else:
                        pad.history.append(0.0)
                    if bat is not None and pad.connection != "Wired":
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
                    for key, pad in self.pads.items():
                        def _select(_icon, _item, k=key):
                            with self.lock:
                                self.selected = k
                            self._refresh_tray()
                        items.append(pystray.MenuItem(pad.name, _select, checked=lambda _i, k=key: self.selected == k))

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
    PadPingWindows().run()
