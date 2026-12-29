#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Run ASan/UBSan host unit tests, then build, ad-hoc sign, verify, smoke-test,
# and package ShengPenDock.app (arm64 macOS 15+) as a drag-to-Applications .dmg
# installer, .zip, and .tar.gz archives, alongside PenEventProbe.app, standalone
# CLI binaries, and SHA256SUMS.txt.
set -euo pipefail

DEFAULT_VERSION="1.1.0"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR_ARG="${1:-$REPO_ROOT/dist}"
RAW_VERSION="${2:-$DEFAULT_VERSION}"
VER="${RAW_VERSION#v}"
SRC_DIR="$REPO_ROOT/src"
TESTS_DIR="$REPO_ROOT/tests"

if [[ ! "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
    echo "ERROR: Invalid version string '$RAW_VERSION' (expected X.Y.Z or vX.Y.Z)" >&2
    exit 1
fi

if [[ -z "$OUT_DIR_ARG" || "$OUT_DIR_ARG" == "/" || "$OUT_DIR_ARG" == "." || "$OUT_DIR_ARG" == ".." || "$OUT_DIR_ARG" == "$REPO_ROOT" ]]; then
    echo "ERROR: Refusing unsafe output directory '$OUT_DIR_ARG'" >&2
    exit 1
fi

DMG_STAGE=""
cleanup() {
    if [[ -n "$DMG_STAGE" && -d "$DMG_STAGE" ]]; then
        rm -rf "$DMG_STAGE"
    fi
}
trap cleanup EXIT

rm -rf "$OUT_DIR_ARG"
mkdir -p "$OUT_DIR_ARG"
OUT_DIR="$(cd "$OUT_DIR_ARG" && pwd)"

mkdir -p "$OUT_DIR/ShengPenDock.app/Contents/MacOS" \
         "$OUT_DIR/PenEventProbe.app/Contents/MacOS" \
         "$OUT_DIR/cli"

echo "=== 0. Running C++20 ASan/UBSan host unit tests (-Wall -Wextra -Werror) ==="
TEST_BIN="$OUT_DIR/test_sheng_pen_dock"
xcrun --sdk macosx clang++ -std=c++20 -O2 -Wall -Wextra -Werror \
    -fsanitize=address,undefined \
    "$TESTS_DIR/test_sheng_pen_dock.cpp" -o "$TEST_BIN"
"$TEST_BIN"
rm -f "$TEST_BIN"

echo "=== Checking language persistence in an isolated macOS defaults suite ==="
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=15.0 -O2 \
    -Wall -Wextra -Werror -fobjc-arc -framework Foundation \
    "$TESTS_DIR/test_language_defaults.m" -o "$OUT_DIR/test_language_defaults"
"$OUT_DIR/test_language_defaults"
rm -f "$OUT_DIR/test_language_defaults"

echo "=== 1. Compiling ShengPenDock v${VER} (arm64, -Wall -Wextra -Werror -fobjc-arc) ==="
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=15.0 -O2 \
    -Wall -Wextra -Werror -fobjc-arc \
    -framework Foundation -framework AppKit -framework ApplicationServices \
    -framework CoreGraphics -framework IOKit \
    -framework CoreBluetooth -framework UserNotifications \
    "$SRC_DIR/sheng-pen-dock.m" \
    -o "$OUT_DIR/ShengPenDock.app/Contents/MacOS/ShengPenDock"

echo "=== 2. Compiling PenEventProbe (arm64, -Wall -Wextra -Werror -fobjc-arc) ==="
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=15.0 -O2 \
    -Wall -Wextra -Werror -fobjc-arc \
    -framework Foundation -framework AppKit \
    "$SRC_DIR/pen-event-probe.m" \
    -o "$OUT_DIR/PenEventProbe.app/Contents/MacOS/PenEventProbe"

echo "=== 3. Writing Info.plist manifests ==="
cat > "$OUT_DIR/ShengPenDock.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleDisplayName</key>
    <string>ShengPenDock</string>
    <key>CFBundleExecutable</key>
    <string>ShengPenDock</string>
    <key>CFBundleIdentifier</key>
    <string>com.unixnu.sheng-pen-dock</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>ShengPenDock</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VER}</string>
    <key>CFBundleVersion</key>
    <string>${VER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>ShengPenDock uses Bluetooth Low Energy to pair and monitor the Xiaomi Focus Pen (M80p).</string>
</dict>
</plist>
PLIST

cat > "$OUT_DIR/PenEventProbe.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleDisplayName</key>
    <string>PenEventProbe</string>
    <key>CFBundleExecutable</key>
    <string>PenEventProbe</string>
    <key>CFBundleIdentifier</key>
    <string>com.unixnu.pen-event-probe</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>PenEventProbe</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.6.0</string>
    <key>CFBundleVersion</key>
    <string>1.6.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

# macOS owns the Bluetooth privacy prompt and selects its bundle language.
RESOURCES="$OUT_DIR/ShengPenDock.app/Contents/Resources"
mkdir -p "$RESOURCES/en.lproj" "$RESOURCES/zh-Hans.lproj"
printf '%s\n' '"NSBluetoothAlwaysUsageDescription" = "ShengPenDock uses Bluetooth Low Energy to pair and monitor the Xiaomi Focus Pen (M80p).";' > "$RESOURCES/en.lproj/InfoPlist.strings"
printf '%s\n' '"NSBluetoothAlwaysUsageDescription" = "ShengPenDock 通过低功耗蓝牙配对并监测小米焦点触控笔（M80p）。";' > "$RESOURCES/zh-Hans.lproj/InfoPlist.strings"
plutil -lint "$RESOURCES/en.lproj/InfoPlist.strings" "$RESOURCES/zh-Hans.lproj/InfoPlist.strings"

echo "=== 4. Validating plists, checking zero IOBluetooth linkage & ad-hoc signing ==="
plutil -lint "$OUT_DIR/ShengPenDock.app/Contents/Info.plist"
plutil -lint "$OUT_DIR/PenEventProbe.app/Contents/Info.plist"

if otool -L "$OUT_DIR/ShengPenDock.app/Contents/MacOS/ShengPenDock" | grep -q IOBluetooth; then
    echo "ERROR: ShengPenDock must not link against IOBluetooth" >&2
    exit 1
fi

cp "$OUT_DIR/ShengPenDock.app/Contents/MacOS/ShengPenDock" "$OUT_DIR/cli/sheng-pen-dock"
cp "$OUT_DIR/PenEventProbe.app/Contents/MacOS/PenEventProbe" "$OUT_DIR/cli/pen-event-probe"

codesign --force --deep --sign - "$OUT_DIR/ShengPenDock.app"
codesign --force --deep --sign - "$OUT_DIR/PenEventProbe.app"
codesign --force --sign - "$OUT_DIR/cli/sheng-pen-dock"
codesign --force --sign - "$OUT_DIR/cli/pen-event-probe"

codesign --verify --deep --strict "$OUT_DIR/ShengPenDock.app"
codesign --verify --deep --strict "$OUT_DIR/PenEventProbe.app"
codesign --verify --strict "$OUT_DIR/cli/sheng-pen-dock"
codesign --verify --strict "$OUT_DIR/cli/pen-event-probe"

echo "=== 5. Checking Mach-O architecture (arm64) & CLI smoke tests ==="
lipo -info "$OUT_DIR/ShengPenDock.app/Contents/MacOS/ShengPenDock"
lipo -info "$OUT_DIR/PenEventProbe.app/Contents/MacOS/PenEventProbe"
file "$OUT_DIR/ShengPenDock.app/Contents/MacOS/ShengPenDock" \
     "$OUT_DIR/PenEventProbe.app/Contents/MacOS/PenEventProbe"

"$OUT_DIR/ShengPenDock.app/Contents/MacOS/ShengPenDock" --help
"$OUT_DIR/ShengPenDock.app/Contents/MacOS/ShengPenDock" --status
"$OUT_DIR/PenEventProbe.app/Contents/MacOS/PenEventProbe" --help

echo "=== 6. Packaging drag-to-Applications DMG installer & release archives (v${VER}) ==="
DMG_NAME="ShengPenDock-v${VER}-macos-arm64.dmg"
ZIP_NAME="ShengPenDock-v${VER}-macos-arm64.zip"
APP_TAR_NAME="ShengPenDock-v${VER}-macos-arm64.tar.gz"
PROBE_TAR_NAME="PenEventProbe-v${VER}-macos-arm64.tar.gz"
CLI_TAR_NAME="sheng-pen-cli-v${VER}-macos-arm64.tar.gz"

DMG_PATH="$OUT_DIR/$DMG_NAME"
DMG_VOLNAME="ShengPenDock ${VER}"
DMG_STAGE="$OUT_DIR/dmg-stage"
rm -rf "$DMG_STAGE"
mkdir -p "$DMG_STAGE"

ditto "$OUT_DIR/ShengPenDock.app" "$DMG_STAGE/ShengPenDock.app"
ln -s /Applications "$DMG_STAGE/Applications"
codesign --verify --deep --strict "$DMG_STAGE/ShengPenDock.app"

DMG_CREATED=0
for attempt in 1 2 3; do
    rm -f "$DMG_PATH"
    if [[ -d "/Volumes/$DMG_VOLNAME" ]]; then
        hdiutil detach "/Volumes/$DMG_VOLNAME" -force >/dev/null 2>&1 || true
    fi
    if hdiutil create -volname "$DMG_VOLNAME" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH"; then
        DMG_CREATED=1
        break
    fi
    echo "WARN: hdiutil create attempt ${attempt}/3 failed; retrying..." >&2
    if [[ -d "/Volumes/$DMG_VOLNAME" ]]; then
        hdiutil detach "/Volumes/$DMG_VOLNAME" -force >/dev/null 2>&1 || true
    fi
    sleep 3
done

if [[ "$DMG_CREATED" -ne 1 ]]; then
    echo "ERROR: Failed to create $DMG_PATH after 3 attempts" >&2
    exit 1
fi

hdiutil verify "$DMG_PATH"

rm -rf "$DMG_STAGE"
DMG_STAGE=""

ditto -c -k --sequesterRsrc --keepParent "$OUT_DIR/ShengPenDock.app" "$OUT_DIR/$ZIP_NAME"
COPYFILE_DISABLE=1 tar -czf "$OUT_DIR/$APP_TAR_NAME" -C "$OUT_DIR" ShengPenDock.app
COPYFILE_DISABLE=1 tar -czf "$OUT_DIR/$PROBE_TAR_NAME" -C "$OUT_DIR" PenEventProbe.app
COPYFILE_DISABLE=1 tar -czf "$OUT_DIR/$CLI_TAR_NAME" -C "$OUT_DIR/cli" sheng-pen-dock pen-event-probe

echo "=== 7. Generating & verifying SHA256SUMS.txt ==="
(
    cd "$OUT_DIR"
    ASSETS=(
        "$PROBE_TAR_NAME"
        "$DMG_NAME"
        "$APP_TAR_NAME"
        "$ZIP_NAME"
        "$CLI_TAR_NAME"
    )
    shasum -a 256 "${ASSETS[@]}" | LC_ALL=C sort -k2,2 > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
    cat SHA256SUMS.txt
)

ls -lh \
    "$OUT_DIR/$DMG_NAME" \
    "$OUT_DIR/$ZIP_NAME" \
    "$OUT_DIR/$APP_TAR_NAME" \
    "$OUT_DIR/$PROBE_TAR_NAME" \
    "$OUT_DIR/$CLI_TAR_NAME" \
    "$OUT_DIR/SHA256SUMS.txt"
