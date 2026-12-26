# ShengPenDock

**Clean-room macOS menu-bar companion app (`v2.2.0`) and AppKit event probe for Xiaomi Focus Pen 1st-Gen (`M80p`, VID `0x0022` / PID `0x4D80`) on Xiaomi Pad 6S Pro (`sheng`) running macOS 27.3 (`UniXNU-sheng`).**

> **License & Independence**: 100% clean-room `BSD-2-Clause-Patent` with zero GPL code. The `UniXNU-sheng` pure-kernel `IOHIDEventService` stylus driver (`ShengPenHidService`) works completely standalone — `ShengPenDock.app` is strictly optional for magnetic dock monitoring, battery display, scroll ergonomics, button remapping, and live feel toggles.

## Download & Install

Prebuilt macOS arm64 packages (`.dmg` drag-to-Applications installer, `.zip`, `.tar.gz`, `PenEventProbe`, CLI tools, and `SHA256SUMS.txt`) are published on **[GitHub Releases](https://github.com/AloneAtWar/ShengPenDock/releases/latest)**.

1. Download **`ShengPenDock-v2.2.0-macos-arm64.dmg`** (or the latest release) from [Releases](https://github.com/AloneAtWar/ShengPenDock/releases/latest), open the disk image, and drag **`ShengPenDock.app`** into **`Applications`**.
2. Clear the macOS quarantine attribute (releases are ad-hoc signed without an Apple Developer ID):

   ```sh
   xattr -cr /Applications/ShengPenDock.app
   ```

3. Open **`ShengPenDock.app`** and grant **Accessibility** permission in **System Settings -> Privacy & Security -> Accessibility**.
4. **Upgrading from an older build?** Reset the stale Accessibility entry before re-enabling (ad-hoc signatures change the CDHash across builds):

   ```sh
   tccutil reset Accessibility com.unixnu.sheng-pen-dock
   ```

## Features (v2.2.0)

- **Magnetic Dock & Charging Telemetry**: Reads `ShengBattery`'s `ShengPenState` IORegistry dictionary (`Hall3`/`Hall4` active-low polarity, wireless TX state, `Vout`/`Iout`/mW power, dock SoC, misalignment warnings) with debounced auto-pair and exponential backoff.
- **Undocked BLE Accessory Battery**: Resolves dock SoC when attached, live BLE accessory battery via `dlsym(IOPSCopyPowerSourcesByType)` (zero `IOBluetooth` linkage) when undocked, and a 30-minute fallback cache.
- **Tablet & Drawing Presets**:
  - **Tablet Browse**: Smart Global continuous pixel scrolling (`10 pt` tap-vs-drag threshold, AXRole/drawing-app auto-bypass, sliding-window velocity inertia), Lower = Smooth Scroll Down, Upper = Smooth Scroll Up, Focus = Smart Focus.
  - **Drawing / Creative**: Native tip drag (`scrollMode=OFF`), Lower = Undo (`Cmd+Z`), Upper = Redo (`Cmd+Shift+Z`), Focus = Smart Focus.
- **Focus Key Smart Toggle + HUD**: Short press (`< 450 ms`) switches seamlessly between Tablet and Drawing modes with a translucent floating HUD; long press (`>= 450 ms`) triggers macOS screenshot (`Cmd+Shift+4`). Keyboard isolation (`80 ms` HID key correlation) ensures the Xiaomi Magnetic Keyboard's `PageUp`/`PageDown`/`F19` keys are never hijacked.
- **Native Continuous Pixel Scrolling**: Balanced `IsContinuous=1`, `ScrollPhase` (`BEGAN -> CHANGED -> ENDED/CANCELLED`), and `MomentumPhase` (`BEGIN -> CONTINUE -> END`) events, plus 140 ms post-scroll refractory filtering and proximity-leave recovery.
- **Live Kernel Feel Controls**: Preferences toggles for `kern.unixnu_pen_hover_move`, `kern.unixnu_pen_lift_drop`, `kern.unixnu_pen_tap_slop`, and `kern.unixnu_pen_pmax` (strictly allowlisted and range-validated in `ShengPenSettingsCore.h`).
- **Diagnostic CLI & Event Probe**:
  - `sheng-pen-dock --status` / `--pair` / `--daemon`
  - `PenEventProbe.app` (`pen-event-probe --seconds 30`): Live AppKit `NSEvent` HUD and summary for `LDown`/`LDrag`/`LUp`/`TabPt`, pressure (`0.0..1.0`), and independent X/Y tilt.

## Permissions & Optional Passwordless Sysctl

### Accessibility (TCC)

Smart scrolling and button remapping use a passive `CGEventTap`, which requires granting **Accessibility** permission to `ShengPenDock.app` in **System Settings -> Privacy & Security -> Accessibility**.

Because local builds are ad-hoc signed (`codesign --sign -`), rebuilding the app changes its CDHash and macOS will require re-granting Accessibility. Reset the stale entry cleanly with:

```sh
tccutil reset Accessibility com.unixnu.sheng-pen-dock
```

### Optional Least-Privilege Sudoers for Live Kernel Feel Toggles

The kernel `kern.unixnu_pen_*` sysctls require root for writes. Without sudoers, `ShengPenDock` falls back to standard macOS authentication prompts; for instant zero-prompt toggles, install a tightly scoped sudoers rule covering **only** the 4 allowlisted OIDs:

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

### Host Unit Tests (18/18, Portable C++20 / C11)

```sh
# C++20 unit test suite (18/18 tests)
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
bash scripts/build-macos.sh dist 2.2.0
```

This runs the Clang C++20 ASan/UBSan test suite, compiles arm64 bundles with `-Wall -Wextra -Werror -fobjc-arc`, verifies `plutil -lint`, zero `IOBluetooth` linkage, and `codesign --verify --deep --strict`, and packages the drag-to-Applications `.dmg` installer, `.zip`, `.tar.gz` archives, and `SHA256SUMS.txt` in `dist/`.

## License

`BSD-2-Clause-Patent` — see [LICENSE](LICENSE).
