# ShengPenDock

**适用于运行 macOS 27.3（`UniXNU-sheng`）的小米平板 6S Pro（`sheng`）与小米焦点触控笔一代（`M80p`，VID `0x0022` / PID `0x4D80`）的净室 macOS 菜单栏伴侣应用与 AppKit 事件探针。**

> **协议与独立性说明**：本项目为 100% 净室实现的 `BSD-2-Clause-Patent` 开源代码，不含任何 GPL 代码。`UniXNU-sheng` 中的纯内核 `IOHIDEventService` 触控笔驱动（`ShengPenHidService`）完全可独立工作；`ShengPenDock.app` 仅作为可选伴侣应用，提供磁吸充电底座状态、电量显示、情景模式工作流、三键独立短按/长按映射、平滑触控笔滚动与内核手感参数热同步。

## 下载与安装

预编译的 macOS arm64 安装包（`.dmg` 拖入应用程序安装包、`.zip`、`.tar.gz`、`PenEventProbe`、命令行工具与 `SHA256SUMS.txt`）均发布在 **[GitHub Releases](https://github.com/AloneAtWar/ShengPenDock/releases/latest)**。

1. 前往 [Releases 页面](https://github.com/AloneAtWar/ShengPenDock/releases/latest) 下载 **`ShengPenDock-v1.0.0-macos-arm64.dmg`**（或最新版本），双击打开镜像并将 **`ShengPenDock.app`** 拖入 **`Applications`**（应用程序）文件夹。
2. 清除 macOS 隔离属性（发布包使用 ad-hoc 签名，未经过 Apple 开发者公证）：

   ```sh
   xattr -cr /Applications/ShengPenDock.app
   ```

3. 启动 **`ShengPenDock.app`**，在 **系统设置 -> 隐私与安全性** 中授予 **辅助功能** 权限（建议同时授予 **输入监控** 以获得零延迟被动 HID 硬件关联）。
4. **从旧版本升级？** 由于 ad-hoc 签名每次构建都会变化 CDHash，升级后请先重置旧的辅助功能授权条目再重新勾选：

   ```sh
   tccutil reset Accessibility com.unixnu.sheng-pen-dock
   ```

## 界面语言（v1.1）

在 **偏好设置… → 语言**（**Settings… → Language**）选择 **简体中文** 或 **English**，立即生效，重启后保留。手动选择前，应用每次启动时按顺序检查 macOS 的首选语言，遇到中文（含繁体）即使用简体中文，遇到英文即使用英文。若均未匹配，则使用英文。例如，日语之后是中文时，界面显示简体中文。升级会保留已有情景、自定义名称和按键映射。

## 核心功能

- **一等「情景模式 (Profiles)」产品架构**：最多支持 12 个持久化情景模式，并支持从 `v2.2.0` 旧配置自动一次性无损迁移：
  - **内置「平板模式」（`tablet`）**：智能笔触拖拽滚动（`10 pt` 轻点阈值、`1.2×` 速度、自然滚动 + 惯性、创作软件自动放行），下侧键 = 0 ms 按住连续平滑下滚（松手原生惯性滑行），上侧键 = 0 ms 按住连续平滑上滚（松手原生惯性滑行），焦点键 = 短按循环切换情景 / 长按区域截屏（`⌘⇧4`），切入自动同步内核参数（`hover_move=0, lift_drop=55, tap_slop=90, pmax=4095`）。
  - **内置「绘图模式」（`drawing`）**：关闭拖拽拦截（原生压感与倾角透传，零鼠标/指针事件拦截，彻底零掉帧），下侧键 = 撤销（`⌘Z`），上侧键 = 重做（`⌘⇧Z`），焦点键 = 短按循环切换情景 / 长按区域截屏（`⌘⇧4`），切入自动同步内核参数（`hover_move=1, lift_drop=55, tap_slop=40, pmax=4095`）。
  - **自定义情景 CRUD**：支持克隆新增、重命名、删除（删除当前模式自动回退到平板模式）与内置模式一键恢复默认。
- **三键独立短按 + 长按引擎（6 动作槽位）**：下侧键（`0x4E`）、上侧键（`0x4B`）、顶部焦点键（`0x6E`）均支持 17 种动作的独立短按与长按组合，每个情景可自定义长按判定时长（`300–800 ms`，默认 `420 ms`）。连续动作（平滑上下滚 / 按住触发笔触滚动）在长按设为「无」时按下 **0 ms 零延迟** 响应；离散动作（切换情景 / 截屏 / 撤销等）按判定时长区分短按与长按，长按设为「无」时长按不触发任何动作；严格 `80 ms` 仅键盘 HID 硬件关联隔离（`UsagePage = 0x07` / Report 2）确保小米磁吸键盘的 `PageUp`/`PageDown` 永不被劫持。
- **零掉帧动态 `CGEventTap` 掩码优化**：按当前情景自动裁剪 `CGEventTap` 监听掩码——在「绘图模式」（或任何关闭笔触滚动且未绑定 `HOLD_SCROLL` 的情景）仅监听键盘按键（`KeyDown`/`KeyUp`），对鼠标移动/拖拽/悬停实现 0 拦截、0 掉帧；所有动作均设为「无」时自动停用 Tap。
- **Scheme D 极简定宽 `22 pt` Retina 菜单栏图标**：无论是否开启「菜单栏显示电量数字」，均严格占用相同的 `26 pt` 宽度（零横向跳动、零额外占地）；开启数字时上下双层排布（上方水平笔杆 + 下方粗体等宽数字），关闭时展示 45° 笔杆与底部微电量槽，自适应浅色/深色菜单栏并支持充电绿/低电红语义着色。
- **按情景自动同步内核手感参数（~15 ms 热切）**：仅对发生变化的 4 个白名单 OID（`hover_move 0..1`、`lift_drop 0..90`、`tap_slop 0..200`、`pmax 1024..16383`）做差量同步。后台按笔切换仅静默尝试 `sudo -n`，未配置免密规则时绝不弹出打断工作流的密码框。
- **磁吸底座遥测与诊断工具**：读取 `ShengBattery` 的 `ShengPenState`（低有效霍尔、无线功率、底座电量、未对齐告警），离槽通过 `dlsym(IOPSCopyPowerSourcesByType)` 读取 BLE 电量（仅使用 CoreBluetooth 与 IOKit），附带命令行模式与 `PenEventProbe.app`。

## 权限配置与可选免密 Sysctl

### 辅助功能与输入监控权限（TCC）

按键映射与智能滚动依赖动态 `CGEventTap`（辅助功能）与仅键盘被动 `IOHIDManager`（可选输入监控）。重装 ad-hoc 签名版本后如需重置旧授权条目，请运行：

```sh
tccutil reset Accessibility com.unixnu.sheng-pen-dock
```

### 可选最小权限 Sudoers（支持 ~15 ms 无弹窗按情景热切）

未配置免密规则时，后台模式切换不会弹窗打断工作（仅显示非阻塞 HUD 提示），在偏好设置中手动调整参数仍支持系统管理员授权弹窗。如需 ~15 ms 无感免密同步，可配置仅放行以下 4 个白名单 OID 的规则：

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

### 宿主机单元测试（跨平台 C++20 / C11）

```sh
# C++20 单元测试套件
c++ -std=c++20 -O2 -Wall -Wextra -Werror tests/test_sheng_pen_dock.cpp -o /tmp/test_sheng_pen_dock
/tmp/test_sheng_pen_dock

# 纯 C11 头文件严格校验（-Wpedantic）
printf '#include "ShengPenDockCore.h"\n#include "ShengPenSettingsCore.h"\n#include "ShengPenLocalization.h"\nint main(void){return 0;}\n' \
  | cc -std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -I src -x c - -lm -o /tmp/c11_check
/tmp/c11_check
```

### 构建 macOS arm64 应用包（`ShengPenDock.app` + `PenEventProbe.app`）

在已安装 Xcode Command Line Tools 的 macOS（arm64）上执行：

```sh
bash scripts/build-macos.sh dist
# 或显式指定发布版本号：
bash scripts/build-macos.sh dist 1.1.0
```

## 开源协议

`BSD-2-Clause-Patent` — 详见 [LICENSE](LICENSE)。
