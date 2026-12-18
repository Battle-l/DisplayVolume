<p align="center">
  <img src="App/Resources/AppIconPreview.png" width="128" height="128" alt="DisplayVolume Icon" />
</p>

<h1 align="center">DisplayVolume</h1>

<p align="center">
  macOS 轻量级开源工具：在外接显示器（HDMI / DisplayPort / USB-C）时，<strong>解锁 macOS 原生系统音量滑块与键盘音量键</strong>。
</p>

<p align="center">
  <a href="README.md">English</a> | <strong>简体中文</strong>
</p>

---

## 为什么需要 DisplayVolume？

在 macOS 上通过 HDMI / DisplayPort / USB-C 输出音频到外接显示器时，系统默认驱动不暴露 CoreAudio 音量控制，导致控制中心音量滑块、菜单栏音量条、系统设置滑块及键盘 `F10` / `F11` / `F12` 音量键全部变灰。

**DisplayVolume** 直接在 CoreAudio HAL 层原生解决该问题，不依赖兼容性参差不齐的显示器 DDC/CI 协议，也不需要第三方悬浮音量条。

## 原理与特点

- **原生系统滑块可用**：内置极简 CoreAudio HAL 虚拟输出驱动（`DisplayVolume.driver`），向系统暴露原生主音量（`-60 dB ~ 0 dB` 对数听感曲线）与静音控制，控制中心、系统设置、键盘音量键与系统 HUD 全部原生生效。
- **不污染麦克风列表、零权限弹窗**：纯输出型虚拟设备（0 路输入），通过只读无锁 POSIX 共享内存环形缓冲与伴随进程通信，不出现在麦克风列表中，不触发橙色麦克风指示灯，**不需要**麦克风、辅助功能或录屏权限。
- **高音质低延迟**：纯 C 实时 `AUHAL` 转发引擎（4 点 Hermite 三次插值 + PI 时钟漂移自适应补偿，长时间播放不爆音不飘移 + 12ms 平滑增益防拉链噪声），支持 44.1 / 48 / 88.2 / 96 kHz 自动匹配。
- **空闲 0% CPU**：仅在有音频播放时唤醒转发，停止播放 2 秒后自动休眠。
- **无感自动接管**：插上或选中外接显示器时自动接管并按显示器记忆上次音量；切换到 AirPods / 内置扬声器、拔掉显示器或退出应用时自动还原真实输出设备。

## 目录结构

- `Shared/` — HAL 驱动与伴随应用共享的无锁 POSIX 共享内存结构定义
- `Driver/` — CoreAudio `AudioServerPlugIn` 虚拟音频驱动（纯 C，零外部依赖）
- `App/` — 菜单栏伴随应用（Swift + 纯 C 实时 `AUHAL` 转发核心 + macOS 应用图标）
- `scripts/` — 编译、安装、仅更新应用、Universal 发布打包、图标生成与卸载脚本

## 直接安装（推荐）

前往 [Releases](https://github.com/Battle-l/DisplayVolume/releases/latest) 下载 `DisplayVolume-v1.0.0-macos-universal.zip`（同时原生支持 Apple Silicon 与 Intel Mac，macOS 13+），解压后在终端运行：

```bash
cd DisplayVolume-v1.0.0
./install.sh
```

> 注：由于未做 Apple 开发者公证，脚本会自动清理隔离属性；首次安装需输入一次管理员密码，用于将 `DisplayVolume.driver` 安装到 `/Library/Audio/Plug-Ins/HAL/` 并重启 `coreaudiod`。

## 从源码编译与安装

需要 macOS 13+ 与 Xcode / Command Line Tools：

```bash
git clone https://github.com/Battle-l/DisplayVolume.git
cd DisplayVolume
./scripts/build.sh
./scripts/install.sh
```

如果仅修改了伴随应用或图标（未改动驱动），可运行以下脚本快速更新（无需重启 `coreaudiod`）：

```bash
./scripts/update-app.sh
```

## 卸载

```bash
./scripts/uninstall.sh
```

脚本会先优雅退出应用并还原系统默认输出设备，再移除开机自启配置、`/Applications/DisplayVolume.app` 与 `/Library/Audio/Plug-Ins/HAL/DisplayVolume.driver` 并重启 `coreaudiod`。
