# DisplayVolume

macOS 轻量级开源工具：在外接显示器（HDMI / DisplayPort / USB-C）时，**解锁 macOS 原生系统音量滑块**（控制中心、菜单栏、系统设置、键盘 F10/F11/F12 音量键及系统音量提示）。

## 原理与特点

- **原生系统滑块可用**：内置极简 CoreAudio HAL 虚拟输出驱动 (`DisplayVolume.driver`)，向系统暴露原生音量与静音控制，彻底解决外接显示器音量滑块变灰的问题。
- **不污染麦克风列表、零权限弹窗**：纯输出型虚拟设备（0 路输入），通过只读 POSIX 共享内存无锁环形缓冲与伴随进程通信，不触发橙色麦克风指示灯，不需要麦克风 / 辅助功能 / 录屏权限。
- **高音质零爆音**：纯 C 实时 `AUHAL` 转发引擎（4 点 Hermite 三次插值 + PI 时钟漂移自适应补偿 + 12ms 平滑增益防拉链噪声），支持 44.1 / 48 / 88.2 / 96 kHz 自动同步。
- **空闲 0% CPU**：仅在有音频播放时唤醒转发，停止播放 2 秒后自动休眠。
- **无感自动接管**：插上或选中外接显示器时自动接管并按显示器记忆上次音量；切换到 AirPods / 内置扬声器、拔掉显示器或退出应用时自动还原真实输出设备。

## 目录结构

- `Shared/` — HAL 驱动与伴随应用共享的无锁 POSIX 共享内存结构定义
- `Driver/` — CoreAudio `AudioServerPlugIn` 虚拟音频驱动（纯 C，零外部依赖）
- `App/` — 菜单栏伴随应用（Swift + 纯 C 实时转发核心 + macOS 应用图标）
- `scripts/` — 编译、安装、仅更新应用、图标生成与卸载脚本

## 直接安装（推荐）

前往 [Releases](https://github.com/Battle-l/DisplayVolume/releases/latest) 下载 `DisplayVolume-v1.0.0-macos-universal.zip`（支持 Apple Silicon & Intel Mac，macOS 13+），解压后在终端运行：

```bash
cd DisplayVolume-v1.0.0
./install.sh
```

> 注：由于未签名公证，如果 macOS 提示拦截，脚本会自动清理隔离属性；首次安装需输入一次管理员密码以安装 CoreAudio HAL 驱动并重启 `coreaudiod`。

## 从源码编译与安装

需要 macOS 13+ 与 Xcode / Command Line Tools：

```bash
git clone https://github.com/Battle-l/DisplayVolume.git
cd DisplayVolume
./scripts/build.sh
./scripts/install.sh
```

> 安装过程仅需输入一次管理员密码，用于将 `DisplayVolume.driver` 安装到 `/Library/Audio/Plug-Ins/HAL/` 并重启 `coreaudiod`。

如果仅修改了伴随应用或图标（未改动驱动），可运行以下脚本快速更新（无需重启 `coreaudiod`）：

```bash
./scripts/update-app.sh
```

## 卸载

```bash
./scripts/uninstall.sh
```
