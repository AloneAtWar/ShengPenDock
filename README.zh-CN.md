# ShengPenDock

**适用于运行 macOS 27.3（`UniXNU-sheng`）的小米平板 6S Pro（`sheng`）与小米焦点触控笔一代（`M80p`，VID `0x0022` / PID `0x4D80`）的净室 macOS 菜单栏伴侣应用（`v2.2.0`）与 AppKit 事件探针。**

> **协议与独立性说明**：本项目为 100% 净室实现的 `BSD-2-Clause-Patent` 开源代码，不含任何 GPL 代码。`UniXNU-sheng` 中的纯内核 `IOHIDEventService` 触控笔驱动（`ShengPenHidService`）完全可独立工作；`ShengPenDock.app` 仅作为可选伴侣应用，提供磁吸充电底座状态、电量显示、触控滚动体验、侧键/焦点键映射以及内核手感参数热切换。

## 下载与安装

预编译的 macOS arm64 安装包（`.dmg` 拖入应用程序安装包、`.zip`、`.tar.gz`、`PenEventProbe`、命令行工具与 `SHA256SUMS.txt`）均发布在 **[GitHub Releases](https://github.com/AloneAtWar/ShengPenDock/releases/latest)**。

1. 前往 [Releases 页面](https://github.com/AloneAtWar/ShengPenDock/releases/latest) 下载 **`ShengPenDock-v2.2.0-macos-arm64.dmg`**（或最新版本），双击打开镜像并将 **`ShengPenDock.app`** 拖入 **`Applications`**（应用程序）文件夹。
2. 清除 macOS 隔离属性（发布包使用 ad-hoc 签名，未经过 Apple 开发者公证）：

   ```sh
   xattr -cr /Applications/ShengPenDock.app
   ```

3. 启动 **`ShengPenDock.app`**，在 **系统设置 -> 隐私与安全性 -> 辅助功能** 中勾选授权。
4. **从旧版本升级？** 由于 ad-hoc 签名每次构建都会变化 CDHash，升级后请先重置旧的辅助功能授权条目再重新勾选：

   ```sh
   tccutil reset Accessibility com.unixnu.sheng-pen-dock
   ```

## 核心功能（v2.2.0）

- **磁吸底座霍尔与无线充电遥测**：读取 `ShengBattery` 发布的 `ShengPenState` IORegistry 字典（`Hall3`/`Hall4` 低有效极性、无线 TX 状态、`Vout`/`Iout`/mW 功率、底座电量、未对齐告警），支持防抖自动配对与指数退避。
- **离座蓝牙配件电量显示**：在座时优先显示磁吸底座电量，离座时通过 `dlsym(IOPSCopyPowerSourcesByType)` 读取系统 BLE 配件电量（零 `IOBluetooth` 链接依赖），并提供 30 分钟缓存回退。
- **平板浏览 & 绘图双预设**：
  - **平板浏览模式（Tablet）**：全局智能连续像素滚动（`10 pt` 轻点/拖动阈值、自动绕过绘图软件与系统交互控件、滑动窗口惯性速度估算），下键 = 顺滑下滚，上键 = 顺滑上滚，焦点键 = 智能焦点。
  - **绘图创作模式（Drawing）**：原生笔尖拖拽压感（`scrollMode=OFF`），下键 = 撤销（`Cmd+Z`），上键 = 重做（`Cmd+Shift+Z`），焦点键 = 智能焦点。
- **焦点键短按切换 + HUD / 长按截屏**：短按（`< 450 ms`）在平板模式与绘图模式间一键切换并弹出半透明 HUD 提示；长按（`>= 450 ms`）触发系统截屏（`Cmd+Shift+4`）。借助 `80 ms` HID 按键关联机制，确保不会劫持小米磁吸键盘自身的 `PageUp`/`PageDown`/`F19` 按键。
- **原生连续像素滚动**：完整平衡 `IsContinuous=1`、`ScrollPhase`（`BEGAN -> CHANGED -> ENDED/CANCELLED`）与 `MomentumPhase`（`BEGIN -> CONTINUE -> END`），内置 `140 ms` 滚动后不应期与离屏（proximity leave）自动恢复。
- **内核手感参数实时热切换**：偏好设置中支持实时调整 `kern.unixnu_pen_hover_move`、`kern.unixnu_pen_lift_drop`、`kern.unixnu_pen_tap_slop`、`kern.unixnu_pen_pmax`（在 `ShengPenSettingsCore.h` 中严格白名单与范围校验）。
- **命令行诊断与事件探针**：
  - `sheng-pen-dock --status` / `--pair` / `--daemon`
  - `PenEventProbe.app`（`pen-event-probe --seconds 30`）：实时展示 AppKit `NSEvent`（`LDown`/`LDrag`/`LUp`/`TabPt`、压感 `0.0..1.0`、独立 X/Y 倾角）及汇总统计。

## 权限配置与可选免密 Sysctl

### 辅助功能权限（Accessibility / TCC）

智能滚动与按键映射依赖 `CGEventTap`，需在 **系统设置 -> 隐私与安全性 -> 辅助功能** 中授权 `ShengPenDock.app`。

本地构建使用 ad-hoc 签名（`codesign --sign -`），重新编译后 CDHash 会变化；若重装后事件钩子失效，可执行以下命令重置旧条目后重新勾选：

```sh
tccutil reset Accessibility com.unixnu.sheng-pen-dock
```

### 可选最小权限 Sudoers（仅放行 4 个白名单 OID）

写入 `kern.unixnu_pen_*` 需要 root 权限。未配置 sudoers 时应用会弹出系统授权提示；如需无弹窗热切换，可配置仅限以下 4 个白名单 OID 的最小权限规则：

```sh
sudo visudo -f /etc/sudoers.d/sheng-pen-sysctl
```

```sudoers
# 仅允许管理员免密调整 4 个白名单 UniXNU 触控笔手感 OID
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_hover_move=[01]
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_lift_drop=[0-9]*
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_tap_slop=[0-9]*
%admin ALL=(root) NOPASSWD: /usr/sbin/sysctl -w kern.unixnu_pen_pmax=[0-9]*
```

## 构建与测试

### 宿主机单元测试（18/18，跨平台 C++20 / C11）

```sh
# C++20 单元测试套件（18/18 项）
c++ -std=c++20 -O2 -Wall -Wextra -Werror tests/test_sheng_pen_dock.cpp -o /tmp/test_sheng_pen_dock
/tmp/test_sheng_pen_dock

# 纯 C11 头文件严格校验（-Wpedantic）
printf '#include "ShengPenDockCore.h"\n#include "ShengPenSettingsCore.h"\nint main(void){return 0;}\n' \
  | cc -std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -I src -x c - -lm -o /tmp/c11_check
/tmp/c11_check
```

### 构建 macOS arm64 应用包（`ShengPenDock.app` + `PenEventProbe.app`）

在已安装 Xcode Command Line Tools 的 macOS（arm64）上执行：

```sh
bash scripts/build-macos.sh dist
# 或显式指定发布版本号：
bash scripts/build-macos.sh dist 2.2.0
```

脚本将依次运行 Clang C++20 ASan/UBSan 测试、以 `-Wall -Wextra -Werror -fobjc-arc` 编译 arm64 应用包、校验 `plutil -lint` / 零 `IOBluetooth` 链接 / `codesign --verify --deep --strict`，并在 `dist/` 目录生成拖入安装 `.dmg`、`.zip`、`.tar.gz` 归档与 `SHA256SUMS.txt`。

## 开源协议

`BSD-2-Clause-Patent` — 详见 [LICENSE](LICENSE)。
