# ShengPenDock

**Clean-room macOS menu-bar companion app (`v1.0.0`) and AppKit event probe for Xiaomi Focus Pen 1st-Gen (`M80p`, VID `0x0022` / PID `0x4D80`) on Xiaomi Pad 6S Pro (`sheng`) running macOS 27.3 (`UniXNU-sheng`).**

> **License & Independence**: 100% clean-room `BSD-2-Clause-Patent` with zero GPL code. The `UniXNU-sheng` pure-kernel `IOHIDEventService` stylus driver (`ShengPenHidService`) works completely standalone — `ShengPenDock.app` is strictly optional for magnetic dock monitoring, battery display, profile-based workflows, 3-key short/long press mapping, Focus air-mouse filtering, and per-profile kernel feel hot-switching.

## Download & Install

Prebuilt macOS arm64 packages (`.dmg` drag-to-Applications installer, `.zip`, `.tar.gz`, `PenEventProbe`, CLI tools, and `SHA256SUMS.txt`) are published on **[GitHub Releases](https://github.com/AloneAtWar/ShengPenDock/releases/latest)**.

1. Download **`ShengPenDock-v1.0.0-macos-arm64.dmg`** (or the latest release) from [Releases](https://github.com/AloneAtWar/ShengPenDock/releases/latest), open the disk image, and drag **`ShengPenDock.app`** into **`Applications`**.
2. Clear the macOS quarantine attribute (releases are ad-hoc signed without an Apple Developer ID):

   ```sh
   xattr -cr /Applications/ShengPenDock.app
   ```

3. Open **`ShengPenDock.app`** and grant **Accessibility** (and optionally **Input Monitoring** for passive HID correlation) in **System Settings -> Privacy & Security**.
4. **Upgrading from an older build?** Reset the stale Accessibility entry before re-enabling (ad-hoc signatures change the CDHash across builds):

   ```sh
   tccutil reset Accessibility com.unixnu.sheng-pen-dock
   ```

## Features (v1.0.0)

- **Profile-Centric Workflows (`情景模式`)**: Up to 12 persisted profiles with automatic one-time migration from `v2.2.0`:
  - **Built-in `平板模式` (`tablet`)**: Smart Touch-Drag continuous scrolling (`10 pt` threshold, `1.2×` speed, natural scroll + momentum, creative-app bypass), Lower = 0 ms continuous Smooth Scroll Down with native momentum coast, Upper = 0 ms continuous Smooth Scroll Up with native momentum coast, Focus = Short press cycle profile / Long press area screenshot (`⌘⇧4`), Kernel Feel auto-sync (`hover_move=0, lift_drop=55, tap_slop=90, pmax=4095`).
  - **Built-in `绘图模式` (`drawing`)**: Native pressure/tilt passthrough (`scrollMode=OFF`), Lower = Undo (`⌘Z`), Upper = Redo (`⌘⇧Z`), Focus = Short press cycle profile / Long press area screenshot (`⌘⇧4`), Kernel Feel auto-sync (`hover_move=1, lift_drop=55, tap_slop=40, pmax=4095`).
  - **Custom Profiles**: Clone, rename, delete (with safe fallback to `tablet`), and one-click factory reset for built-in profiles.
- **Unified 3-Button Short + Long Press Engine (6 Action Slots)**: Independent Short Press and Long Press actions on Lower (`0x4E`), Upper (`0x4B`), and Focus (`0x6E`) with per-profile threshold (`300–800 ms`, default `420 ms`). Continuous hold actions (`SCROLL_DOWN` / `SCROLL_UP` / `HOLD_SCROLL`) with Long Press set to `无 (NONE)` fire at **0 ms** on KeyDown; discrete actions (Profile Switch, Screenshot, Undo, etc.) cleanly distinguish short press (`< longPressMs`) vs long press (`>= longPressMs`) and do nothing when held with Long Press set to `无 (NONE)`. Strict `80 ms` HID key correlation ensures the Xiaomi Magnetic Keyboard's `PageUp`/`PageDown` keys are never hijacked.
- **Focus Key Air-Mouse Default-OFF Visual Cursor Lock**: Passively observes `0022:4D80` Mouse HID reports (zero device seizure) and visually locks the hardware cursor at its pre-movement anchor while suppressing unintended Focus-key IMU cursor drift by default, keeping stylus strokes, tablet-point hover, and keyboard trackpad 100% untouched. Works immediately while holding the Focus key even before Input Monitoring is granted, and catches pre/post-key IMU packets once Input Monitoring is enabled. Toggling ON or quitting immediately restores native BLE Report ID 1 air-mouse behavior.
- **Scheme D Ultra-Compact Fixed-Width `22 pt` Retina Menu Bar Icon**: Strictly identical `26 pt` menu bar width whether battery digits are ON (stacked horizontal stylus + bold monospaced digits) or OFF (diagonal stylus + micro battery fill bar), with native light/dark adaptation and semantic charging/low-battery tints.
- **Per-Profile Kernel Feel `sysctl` Auto-Sync (~15 ms)**: Diff-batched, allowlisted writes for `kern.unixnu_pen_{hover_move,lift_drop,tap_slop,pmax}` (`lift_drop` 0..90, `tap_slop` 0..200, `pmax` 1024..16383). Headless profile switches silently use `sudo -n` and never interrupt work with password dialogs.
- **Magnetic Dock Telemetry & Diagnostic Tools**: Reads `ShengBattery`'s `ShengPenState` (active-low `Hall3`/`Hall4`, wireless TX power, dock SoC, misalignment alerts), undocked BLE battery via `dlsym(IOPSCopyPowerSourcesByType)` (zero `IOBluetooth` linkage), headless CLI (`--status`, `--pair`, `--daemon`), and `PenEventProbe.app`.

## Permissions & Optional Passwordless Sysctl

### Accessibility & Input Monitoring (TCC)

Button remapping, Focus air-mouse filtering, and smart scrolling use a passive `CGEventTap` (Accessibility) and passive `IOHIDManager` observer (Input Monitoring). After rebuilding an ad-hoc signed app, reset the stale Accessibility entry cleanly with:

```sh
tccutil reset Accessibility com.unixnu.sheng-pen-dock
```

### Optional Least-Privilege Sudoers for ~15 ms Per-Profile Kernel Feel Sync

Without sudoers, headless profile switches stay non-blocking (showing a brief HUD hint) while manual edits inside Preferences support standard macOS authentication prompts. For instant ~15 ms passwordless profile hot-switching, install a tightly scoped sudoers rule covering **only** the 4 allowlisted OIDs:

```sh
sudo visudo -f /etc/sudoers.d/sheng-pen-sysctl
```

```sudoers
# Allow admin users to adjust only the 4 allowlisted UniXNU stylus feel OIDs
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_hover_move=[01]
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_lift_drop=[0-9]*
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_tap_slop=[0-9]*
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_pmax=[0-9]*
```

## Build & Test

### Host Unit Tests (Portable C++20 / C11)

```sh
# C++20 unit test suite
c++ -std=c++20 -O2 -Wall -Wextra -Werror tests/test_sheng_pen_dock.cpp -o /tmp/test_sheng_pen_dock
/tmp/test_sheng_pen_dock

# Pure C11 header check (-Wpedantic)
printf '#include "ShengPenDockCore.h"\n#include "ShengPenSettingsCore.h"\nint main(void){return 0;}\n' \
  | cc -std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -I src -x c - -lm -o /tmp/c11_check
/tmp/c11_check
```

### macOS arm64 App Bundles (`ShengPenDock.app` + `PenEventProbe.app`)

On macOS (arm64, Xcode Command Line Tools installed):

```sh
bash scripts/build-macos.sh dist
# Or specify an explicit release version:
bash scripts/build-macos.sh dist 1.0.0
```

## License

`BSD-2-Clause-Patent` — see [LICENSE](LICENSE).
