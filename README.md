# Live3D — LiveContainer 全局裸眼 3D 模块

[English](#english)

> 纯AI构建项目（Gemini + Antigravity）  
> 交流 QQ 群：`869206374`

**Live3D** 是一个适用于**立体通（3DFan）裸眼 3D 手机膜**的 iOS [LiveContainer](https://github.com/LiveContainer/LiveContainer) 全局裸眼 3D Tweak 模块（`Live3D.dylib`）。它通过动态隔离加载官方光栅渲染框架 `S3dapi.framework`，结合基于 Apple Neural Engine (CoreML) 的 **Depth Anything V2-Small** 实时 2D→3D 深度估计管线，实现一次校准、容器内所有视频播放、串流及游戏 App 通用的实时裸眼 3D 合成。

> **免责声明**：本仓库仅包含开源 Tweak 代码与 CoreML 模型导出脚本，**不包含**任何第三方闭源专有二进制或资源文件（如 `S3dapi.framework`、`TDBundle.bundle`、`.metallib` 等）。请从您合法持有的正版立体通 / 3D饭（`com.vstar3d.ddd`）安装包中自行提取所需运行资源。

## 核心功能

- **多渲染管线自动捕获**：
  - 原生视频播放器：`AVPlayerLayer` / `AVPlayerItemVideoOutput`、`AVSampleBufferDisplayLayer`
  - OpenGL ES 2/3 视频与游戏画面：`CAEAGLLayer`（支持短视频信息流切换与状态完整保护）
  - Metal 游戏与播放器：`CAMetalLayer` / `MTLCommandBuffer`（适配 Moonlight、Unity、Unreal、PPSSPP、RetroArch、Dolphin、Infuse、mpv 等）
- **ANE 硬件加速 AI 实时 2D → 3D**：
  - 使用 CoreML `DepthAnythingV2Small.mlmodelc`（518×294 FP16，Apple Neural Engine 推理）+ GPU 双边时域平滑 + 对称 DIBR 视差合成，流畅度与景深层次显著优于传统模型。
  - 支持 **0.5x ~ 5.0x** 深度强度实时调节，以及默认开启官方 **3D 效果增强模式（Plus Mode）**。
- **全格式 3D / VR 片源支持**：
  - 支持 **2D 转 3D**、**3D 左右 (SBS)**、**3D 上下 (TB)**、**VR 180° 上下/左右**、**VR 360° 上下/左右**。
  - 支持 **满屏 / 标准 / 3D 全宽** 三种画面比例、GPU 硬件零延迟 **左右眼交换**、**3D 截屏**。
- **前置人眼追踪与常亮保护**：
  - 实时追踪人眼位置与观看距离（mm），支持右上角距离指示与 `< 300mm` 过近提醒。
  - 开启 3D 合成时自动保持屏幕常亮（兼容 LiveContainer 与前置摄像头人眼追踪场景），退出合成后自动恢复宿主息屏策略；可选“无画面自动关闭 3D”。
- **全局共享光栅校准**：
  - 内置 1:1 物理像素 **自动校准** 与 **手动校准**，支持 **3D饭同步**、参数复制/粘贴及光学参数报告。
  - 校准配置保存于 `Live3DConfig/`，LiveContainer 内所有 App 自动共享同一份校准数据。
- **贴边悬浮球交互**：
  - 自动贴边收起为白色细条，记忆上次停靠位置；可隐藏并通过 **三指双击屏幕** 随时呼出。

## 目录结构与安装

1. 从本仓库 [Releases](https://github.com/fkun1754/livecontainer-live3d/releases) 直接下载完整模块包 `Live3D-v1.0.2-LiveContainer-Tweak.zip` 并解压，即可得到开箱即用的 `Live3D/` 文件夹与内置的《[使用说明](USAGE.md)》（包内为 `使用说明.txt`）。  
   （若仅需更新主程序或模型，也可单独下载 `Live3D.dylib` 与 `DepthAnythingV2Small.mlmodelc.zip`，或使用 `scripts/extract_resources.py` 从已解密的官方安装包中提取资源。）
2. 完整 `Live3D/` 目录结构如下：
   ```text
   LiveContainer/Tweaks/Live3D/
   ├── Live3D.dylib
   ├── S3dapi.framework/
   ├── 使用说明.txt                   # 手机端可直接打开查看的安装与操作说明
   ├── Live3DConfig/                  # 全局共享校准与偏好设置（自动生成）
   └── Live3DResources/
       ├── DepthAnythingV2Small.mlmodelc/
       ├── TDBundle.bundle/
       ├── v3dstar.metallib
       ├── default.metallib
       ├── fdsr.tflite
       ├── flwa.tflite
       ├── model.bmd
       ├── newredblue.png
       └── adjust00.jpg ~ adjust06.jpg
   ```
4. 将整个 `Live3D` 文件夹放入 iOS「文件」App → `我的 iPhone` → `LiveContainer` → `Tweaks` 目录，在 LiveContainer 中为目标 App 启用 Tweak 并签名后启动即可。详细操作步骤见 [USAGE.md](USAGE.md)。

## 自行编译

在 macOS（Xcode + iOS 15.6+ SDK）上直接执行：
```bash
make
```
编译产物位于 `build/Live3D.dylib`。GitHub Actions 工作流（[`.github/workflows/build-ios-dylib.yml`](.github/workflows/build-ios-dylib.yml)）也支持自动编译 dylib 并导出/编译 `DepthAnythingV2Small.mlmodelc`。

---

<a id="english"></a>

# Live3D — Global Glasses-Free 3D Tweak for LiveContainer

> Pure AI-built project (Gemini + Antigravity)  
> Community QQ Group: `869206374`

**Live3D** is a global glasses-free 3D tweak module (`Live3D.dylib`) for iOS [LiveContainer](https://github.com/LiveContainer/LiveContainer), designed for **Lititong / 3DFan (立体通) glasses-free 3D screen protectors**. It dynamically loads `S3dapi.framework` in an isolated scope (`RTLD_LOCAL`) and pairs it with a CoreML Apple Neural Engine **Depth Anything V2-Small** real-time 2D-to-3D pipeline, bringing unified glasses-free lenticular 3D synthesis and shared optical calibration to video players, streaming clients, and games running inside LiveContainer.

> **Disclaimer**: This repository contains only open-source tweak source code and CoreML model export scripts. No proprietary third-party binaries or assets (`S3dapi.framework`, `TDBundle.bundle`, `.metallib`, etc.) are distributed here. Users must extract required runtime resources from their own legally obtained `com.vstar3d.ddd` package.

## Features

- **Multi-Pipeline Capture**:
  - Native video: `AVPlayerLayer` / `AVPlayerItemVideoOutput`, `AVSampleBufferDisplayLayer`
  - OpenGL ES 2/3 video & feeds: `CAEAGLLayer` (with full ES state preservation for vertical short-video feeds)
  - Metal games & players: `CAMetalLayer` / `MTLCommandBuffer` (Moonlight, Unity, Unreal, PPSSPP, RetroArch, Dolphin, Infuse, mpv, etc.)
- **ANE-Accelerated AI 2D → 3D**:
  - CoreML `DepthAnythingV2Small.mlmodelc` (518×294 FP16 on ANE) + GPU bilateral temporal smoothing + symmetric DIBR stereo warping.
  - Real-time **0.5x ~ 5.0x** AI depth strength slider, with official **3D Plus Mode** always enabled by default.
- **Full 3D / VR Format Support**:
  - **2D to 3D**, **3D Side-by-Side (SBS)**, **3D Top-Bottom (TB)**, **VR 180° TB/LR**, **VR 360° TB/LR**.
  - **Fill / Standard / 3D Full-Width** aspect modes, zero-latency GPU **Swap Eyes**, and **3D Screenshot**.
- **Eye Tracking & Keep-Awake**:
  - Real-time front-camera eye tracking with on-screen viewing distance HUD (mm) and `< 300mm` close-distance alert.
  - Keeps display awake automatically during active 3D synthesis inside LiveContainer (even while front camera is active) and restores host idle-timer rules upon exit; optional auto-stop when no synthesizable surface is detected.
- **Shared Global Optical Calibration**:
  - Built-in 1:1 physical-pixel **Auto Calibration** and **Manual Calibration**, plus parameter sync, copy/paste, and optical report.
  - Saved in `Live3DConfig/` and shared across all apps in LiveContainer.
- **Edge-Docked Floating Ball**:
  - Automatically docks into an unobtrusive edge bar and remembers its last position; hideable and restorable anytime via a **three-finger double-tap**.

## Installation

1. Download `Live3D.dylib` and `DepthAnythingV2Small.mlmodelc.zip` from [GitHub Releases](https://github.com/fkun1754/livecontainer-live3d/releases), and unzip `DepthAnythingV2Small.mlmodelc.zip`.
2. Extract runtime resources from your decrypted official IPA:
   ```bash
   python3 scripts/extract_resources.py /path/to/decrypted_3dfan.ipa dist/Live3D
   ```
3. Place `Live3D.dylib` in `Live3D/` and `DepthAnythingV2Small.mlmodelc/` in `Live3D/Live3DResources/`:
   ```text
   LiveContainer/Tweaks/Live3D/
   ├── Live3D.dylib
   ├── S3dapi.framework/
   ├── Live3DConfig/
   └── Live3DResources/
       ├── DepthAnythingV2Small.mlmodelc/
       ├── TDBundle.bundle/
       ├── v3dstar.metallib
       ├── default.metallib
       ├── fdsr.tflite
       ├── flwa.tflite
       ├── model.bmd
       ├── newredblue.png
       └── adjust00.jpg ~ adjust06.jpg
   ```
4. Copy the `Live3D` folder to `On My iPhone/LiveContainer/Tweaks/`, sign/enable tweaks in LiveContainer, and launch your app.

## Building from Source

On macOS (Xcode with iOS 15.6+ SDK):
```bash
make
```
Output is written to `build/Live3D.dylib`. See [`.github/workflows/build-ios-dylib.yml`](.github/workflows/build-ios-dylib.yml) for automated CI builds and CoreML model compilation.
