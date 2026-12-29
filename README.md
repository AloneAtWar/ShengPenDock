# ShengPenDock

**Clean-room macOS menu-bar companion app and AppKit event probe for Xiaomi Focus Pen 1st-Gen (`M80p`, VID `0x0022` / PID `0x4D80`) on Xiaomi Pad 6S Pro (`sheng`) running macOS 27.3 (`UniXNU-sheng`).**

> **License & Independence**: 100% clean-room `BSD-2-Clause-Patent` with zero GPL code. The `UniXNU-sheng` pure-kernel `IOHIDEventService` stylus driver (`ShengPenHidService`) works completely standalone — `ShengPenDock.app` is strictly optional for magnetic dock monitoring, battery display, profile-based workflows, 3-key short/long press mapping, smooth stylus scrolling, and per-profile kernel feel hot-switching.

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

## Language (v1.1)

Open **Settings… → Language** (**偏好设置… → 语言**) and choose **English** or **简体中文**. The change takes effect immediately and is saved across restarts. Until you choose, each launch scans macOS preferred languages in order. The first Chinese entry (including Traditional Chinese) selects Simplified Chinese. The first English entry selects English. If neither matches, English is used. For example, Japanese followed by Chinese selects Simplified Chinese. Upgrading keeps your profiles, custom names and button mappings.

## Features

- **Profile-Centric Workflows (`情景模式`)**: Up to 12 persisted profiles with automatic one-time migration from `v2.2.0`:
  - **Built-in Tablet (`tablet`)**: Smart Touch-Drag continuous scrolling (`10 pt` threshold, `1.2×` speed, natural scroll + momentum, creative-app bypass), Lower = 0 ms continuous Smooth Scroll Down with native momentum coast, Upper = 0 ms continuous Smooth Scroll Up with native momentum coast, Focus = Short press cycle profile / Long press area screenshot (`⌘⇧4`), Kernel Feel auto-sync (`hover_move=0, lift_drop=55, tap_slop=90, pmax=4095`).
  - **Built-in Drawing (`drawing`)**: Native pressure/tilt passthrough (`scrollMode=OFF`, zero mouse/pointer event tapping for zero frame drop), Lower = Undo (`⌘Z`), Upper = Redo (`⌘⇧Z`), Focus = Short press cycle profile / Long press area screenshot (`⌘⇧4`), Kernel Feel auto-sync (`hover_move=1, lift_drop=55, tap_slop=40, pmax=4095`).
  - **Custom Profiles**: Clone, rename, delete (with safe fallback to `tablet`), and one-click factory reset for built-in profiles.
- **Unified 3-Button Short + Long Press Engine (6 Action Slots)**: Independent Short Press and Long Press actions on Lower (`0x4E`), Upper (`0x4B`), and Focus (`0x6E`) with per-profile threshold (`300–800 ms`, default `420 ms`). Continuous hold actions (`SCROLL_DOWN` / `SCROLL_UP` / `HOLD_SCROLL`) with Long Press set to `无 (NONE)` fire at **0 ms** on KeyDown; discrete actions (Profile Switch, Screenshot, Undo, etc.) cleanly distinguish short press (`< longPressMs`) vs long press (`>= longPressMs`) and do nothing when held with Long Press set to `无 (NONE)`. Strict `80 ms` Keyboard-only HID correlation (`UsagePage = 0x07` / Report 2) ensures the Xiaomi Magnetic Keyboard's `PageUp`/`PageDown` keys are never hijacked.
- **Zero-Frame-Drop Dynamic `CGEventTap`**: Automatically tailors the `CGEventTap` mask per active profile — in Drawing Mode (or any profile with `scrollMode=OFF` and no `HOLD_SCROLL`), taps **only** keyboard events (`KeyDown`/`KeyUp`) with zero pointer/drag/proximity interception, and stops the tap completely when all actions are unbound.
- **Scheme D Ultra-Compact Fixed-Width `22 pt` Retina Menu Bar Icon**: Strictly identical `26 pt` menu bar width whether battery digits are ON (stacked horizontal stylus + bold monospaced digits) or OFF (diagonal stylus + micro battery fill bar), with native light/dark adaptation and semantic charging/low-battery tints.
- **Per-Profile Kernel Feel `sysctl` Auto-Sync (~15 ms)**: Diff-batched, allowlisted writes for `kern.unixnu_pen_{hover_move,lift_drop,tap_slop,pmax}` (`lift_drop` 0..90, `tap_slop` 0..200, `pmax` 1024..16383). Headless profile switches silently use `sudo -n` and never interrupt work with password dialogs.
- **Magnetic Dock Telemetry & Diagnostic Tools**: Reads `ShengBattery`'s `ShengPenState` (active-low `Hall3`/`Hall4`, wireless TX power, dock SoC, misalignment alerts), undocked BLE battery via `dlsym(IOPSCopyPowerSourcesByType)` (CoreBluetooth + IOKit only), headless CLI (`--status`, `--pair`, `--daemon`), and `PenEventProbe.app`.

## Permissions & Optional Passwordless Sysctl

### Accessibility & Input Monitoring (TCC)

Button remapping and smart scrolling use a dynamic `CGEventTap` (Accessibility) and passive Keyboard-only `IOHIDManager` observer (optional Input Monitoring). After rebuilding an ad-hoc signed app, reset the stale Accessibility entry cleanly with:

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
printf '#include "ShengPenDockCore.h"\n#include "ShengPenSettingsCore.h"\n#include "ShengPenLocalization.h"\nint main(void){return 0;}\n' \
  | cc -std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -I src -x c - -lm -o /tmp/c11_check
/tmp/c11_check
```

### macOS arm64 App Bundles (`ShengPenDock.app` + `PenEventProbe.app`)

On macOS (arm64, Xcode Command Line Tools installed):

```sh
bash scripts/build-macos.sh dist
# Or specify an explicit release version:
bash scripts/build-macos.sh dist 1.1.0
```

## License

`BSD-2-Clause-Patent` — see [LICENSE](LICENSE).
