<p align="center">
  <img src="assets/icon.png" width="96" alt="PadPing icon" />
</p>

<h1 align="center">PadPing</h1>

<p align="center">
  Lightweight menu bar / system tray monitor for controller response time (ms) across Bluetooth, wireless dongles, and wired USB.
</p>

<p align="center">
  <img src="assets/preview.png" width="760" alt="PadPing preview with 4 controllers in light and dark mode" />
</p>

## Features

- Live response time (`ms`) and polling rate (`Hz`) in the menu bar / system tray
- Status color indicator (green when stable, yellow when fluctuating, red on high delay)
- Detects Bluetooth, 2.4 GHz wireless adapters/dongles, and wired USB controllers
- Bluetooth signal quality and battery percentage with low-battery warning
- 30-second stability graph and multi-controller switcher (macOS)
- Launch at login support (macOS)

## Installation

### macOS (13+)

Download the latest `.dmg` from [Releases](https://github.com/viniroque3/pad-ping/releases/latest), open it, and drag **PadPing** to **Applications**.

Or build from source (requires Xcode Command Line Tools: `xcode-select --install`):

```bash
git clone https://github.com/viniroque3/pad-ping.git
cd pad-ping
chmod +x macos/build.sh
./macos/build.sh --install
```

Open **PadPing** from Applications or Spotlight.

### Windows (10/11)

Download `PadPing-Windows.exe` from [Releases](https://github.com/viniroque3/pad-ping/releases/latest) and run it directly.

Or run/build from source (requires Python 3.10+):

```powershell
git clone https://github.com/viniroque3/pad-ping.git
cd pad-ping\windows
pip install -r requirements.txt
python padping_win.py
```

Or build a standalone `.exe`:

```powershell
.\build.bat
```

The executable will be generated at `windows\dist\PadPing.exe`.

### Linux

Download `PadPing-Linux` from [Releases](https://github.com/viniroque3/pad-ping/releases/latest), make it executable (`chmod +x PadPing-Linux`), and run it. Make sure your user is in the `input` group (`sudo usermod -aG input $USER`, then log out and back in).

Or install from source (requires Python 3.10+):

```bash
git clone https://github.com/viniroque3/pad-ping.git
cd pad-ping
chmod +x linux/install.sh
./linux/install.sh
```

Launch **PadPing** from your app launcher or run `padping`.

## License

MIT
