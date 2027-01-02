# Live3D — 通用 iOS 裸眼立体 3D 合成插件

[English](#english)

> 纯AI构建项目（Gemini + Antigravity）  
> 交流 QQ 群：`869206374`

**Live3D** 是一个**通用 iOS 裸眼立体 3D 合成插件**（`Live3D.dylib`），支持多膜厂独立冷切换，适用于 **LiveContainer / 巨魔 TrollFools / 越狱设备**。它通过动态隔离加载对应膜厂的官方光栅渲染框架（`S3dapi.framework` 或 `ptcore.framework`），结合多渲染管线自动捕获（`AVPlayerLayer` / `AVSampleBufferDisplayLayer` / OpenGL ES / Metal）、跨 App 全局共享光栅校准与前置人眼追踪（含 180° 反向横屏对称校正），提供三大并列核心立体合成能力：

1. **原生 3D 片源与游戏串流立体合成**：支持左右（SBS）/ 上下（TB）格式，适配 3D 电影、PC 游戏 3D 补丁 / SuperDepth3D + Moonlight 串流、原生分屏 3D 模拟器等。
2. **VR 180° / 360° 全景视频裸眼 3D 合成**：支持全景视频裸眼立体呈现，以及视角旋转与 FOV 调节。
3. **实时 AI 2D → 3D 深度合成**：基于 CoreML Apple Neural Engine 硬件加速的 Depth Anything V2-Small + 32 步 DIBR 视差重建，将普通 2D 视频、直播与游戏画面实时立体化。

> **免责声明**：本仓库仅包含开源 Tweak 代码与 CoreML 模型导出脚本，**不包含**任何第三方闭源专有二进制或资源文件（如来自 `com.vstar3d.ddd` 的 `S3dapi.framework`、`TDBundle.bundle`、`.metallib`，或来自 `com.zj.live3d` 的 `ptcore.framework`、`FaceMeshIOSLib.framework` 等）。请从您合法持有的正版官方安装包中自行提取所需运行资源。

## 市面上常见裸眼 3D 膜适配一览

| 品牌 / 方案 | 适配状态 | 说明 |
| :--- | :--- | :--- |
| **立体通 / 3D饭（VStar3D / `S3dapi.framework`）** | ✅ **已完整适配（实机验证通过）** | 光栅交织、前置人眼追踪含 180° 反向横屏对称校正、内置 3 步手动校准与自动校准、官方同步、原生 3D / VR / CoreML ANE 实时 2D→3D |
| **深AI幻境 / 深艾视界（`com.zj.live3d` / `ptcore.framework`）** | 🧪 **已适配（未实机测试验证）** | 已完成 `ptcore.framework` 隔离冷切换、内置自动/手动校准与官方参数同步代码适配，尚未经过实机完整验证，欢迎有该款 3D 膜的用户测试反馈 |
| **立方盾（qbarmour 纳米陶瓷光学 3D 膜）** | ⬜ **暂未适配** | 欢迎提供适配样本或 PR |
| **超多维（SuperD / 3D Box / 3D东东）** | ⬜ **暂未适配** | 独立/历史生态 |
| **易维视（E-Vison / 3D视界）** | ⬜ **暂未适配** | 欢迎社区反馈与 PR |
| **康得新 / 东方视界（3D东东）** | ⬜ **暂未适配** | 历史方案 |
| **其他通用斜光栅 / 柱状透镜裸眼 3D 膜** | 🟡 **实验性兼容** | 可尝试选择 3D饭 或 深AI幻境 引擎并通过手动校准微调光栅节距与倾角，实际效果取决于物理光栅参数是否在 SDK 可调范围内 |

## 兼容环境与 iOS 版本要求

- **iOS 版本要求**：当前预编译 `Live3D.dylib` 的最低部署目标为 **`iOS 15.6+`（arm64）**（CoreML `DepthAnythingV2Small.mlmodelc` 同样需 iOS 15+，A14 及以上芯片 ANE 推理最流畅；实测支持至最新 iOS 26 / 27.x）。如需在 iOS 15.0–15.5 使用，可在 `Makefile` 中修改 `-miphoneos-version-min=15.0` 后自行编译。
- **LiveContainer（免越狱，推荐）**：✅ **原生支持**，支持跨 App 全局共享 `Live3DConfig/` 校准参数与 `Live3DShared/ptcore.framework` 隔离目录。
- **巨魔设备（TrollStore，iOS 15.6 – 16.6.1 / 16.7 RC / 17.0）**：✅ **支持** — 推荐通过 **TrollFools** 将 `Live3D.dylib` 直接注入已安装的原生 App（或用 `insert_dylib` 注入 IPA 后由巨魔安装），并将对应膜厂的 `.framework` 与 `Live3DResources/` 放入目标 App 包内或沙盒目录；亦可在巨魔上直接安装 LiveContainer 以获得跨 App 共享配置。
- **越狱设备（Rootless / Rootful，如 Dopamine / palera1n，iOS 15.6+）**：✅ **支持** — `Live3D.dylib` 不硬链接 CydiaSubstrate，纯 ObjC Runtime + `dlopen` 实现，可通过 ElleKit / Substitute 配合 `.plist` Bundle ID 过滤器注入目标视频/游戏 App（建议不要全局注入 SpringBoard 等系统进程）。资源与框架可放在 dylib 同级目录，跨 App 共享配置需确保目录可写（否则自动回退至各 App 独立沙盒 `Documents/Live3DConfig/`）。

## 核心功能

- **三大核心裸眼立体 3D 合成能力**：
  - **原生 3D 片源与游戏串流立体合成**：支持 **3D 左右 (SBS)**、**3D 上下 (TB)**，适配 3D 电影、PC 游戏 3D 补丁 / SuperDepth3D + Moonlight 串流、原生分屏 3D 模拟器等；提供 **满屏 / 标准 / 3D 全宽**（含 **画面放大两倍** 居中无拉伸放大）、GPU 硬件零延迟 **左右眼交换** 与 **3D 截屏**。
  - **VR 180° / 360° 全景视频裸眼 3D 合成**：支持 **VR 180° 上下/左右** 与 **VR 360° 上下/左右** 裸眼立体观看，支持视角旋转与 FOV 调节。
  - **实时 AI 2D → 3D 深度合成**：使用 CoreML `DepthAnythingV2Small.mlmodelc`（518×294 FP16，锁定 CPU + Apple Neural Engine 推理）+ GPU 双边时域平滑 + 32 步精细光线步进对称 DIBR 视差重建，将普通 2D 视频、直播与游戏实时立体化；支持 **0.5x ~ 10.0x** 深度强度实时调节、**亮度补偿（1.00 ~ 1.25，默认 1.15）**、**自动提亮背光** 及 **抑制串扰**（默认关闭）。
- **多膜厂独立冷切换架构**：
  - 首次打开 Live3D 控制面板时自动弹出二级菜单，选择当前贴合的 3D 膜品牌（**3D饭 / 立体通**（实机验证通过）或 **深AI幻境**（已适配，待实机测试验证））并全局保存。
  - 后续可随时在校准区二级菜单（`3D 膜厂家：xxx ›`）切换品牌，重启宿主 App 后生效（冷切换），彻底避免不同 SDK 之间 TFLite / Eigen / OpenCV 符号冲突。
- **多渲染管线自动捕获**：
  - 原生视频播放器：`AVPlayerLayer` / `AVPlayerItemVideoOutput`、`AVSampleBufferDisplayLayer`
  - OpenGL ES 2/3 视频与游戏画面：`CAEAGLLayer`（支持 ES3 → Metal 零拷贝直通、短视频信息流切换与状态完整保护）
  - Metal 游戏与播放器：`CAMetalLayer` / `MTLCommandBuffer`（适配 Moonlight、Unity、Unreal、PPSSPP、RetroArch、Dolphin、Infuse、mpv 等，支持跨 CommandBuffer 原生分辨率捕获）
- **全向前置人眼追踪与常亮保护**：
  - 实时追踪人眼位置与观看距离（mm），支持右上角距离指示与 `< 300mm` 过近提醒。
  - 完整支持 **180° 反向横屏对称眼追与相位校正**，正横屏与反横屏均可无缝使用，不再受限于前置摄像头方向。
  - 开启 3D 合成时自动保持屏幕常亮，退出合成后自动恢复宿主息屏策略；可选“无画面自动关闭 3D”。
- **全局共享光栅校准**：
  - 两个膜厂均支持内置 1:1 物理像素 **自动校准** 与 **手动校准**、官方参数一键同步、参数复制/粘贴及光学参数报告。
  - 校准配置保存于 `Live3DConfig/`，LiveContainer 内所有 App 自动共享同一份校准数据。
- **贴边悬浮球交互**：
  - 自动贴边收起为白色细条，记忆上次停靠位置；可隐藏并通过 **三指双击屏幕** 随时呼出。

## 目录结构与安装

1. 从本仓库 [Releases](https://github.com/fkun1754/livecontainer-live3d/releases) 直接下载完整模块包 `Live3D-v1.0.8-LiveContainer-Tweak.zip` 并解压，即可得到开箱即用的目录与内置的《[使用说明](USAGE.md)》（包内为 `使用说明.txt`）。  
   （若仅需更新主程序或模型，也可单独下载 `Live3D.dylib` 与 `DepthAnythingV2Small.mlmodelc.zip`，或使用 `scripts/extract_resources.py` 从已解密的官方安装包中提取资源。）
2. **LiveContainer 推荐目录结构**（注意：`ptcore.framework` 必须物理隔离在 `LiveContainer/Live3DShared/` 下，不要放入 `Tweaks/`，以免 LiveContainer 递归自动加载两套 SDK 引发符号冲突）：
   ```text
   LiveContainer/
   ├── Tweaks/
   │   └── Live3D/
   │       ├── Live3D.dylib
   │       ├── S3dapi.framework/
   │       ├── 使用说明.txt                   # 手机端可直接打开查看的安装与操作说明
   │       ├── Live3DConfig/                  # 全局共享校准与偏好设置（自动生成）
   │       └── Live3DResources/
   │           ├── DepthAnythingV2Small.mlmodelc/
   │           ├── TDBundle.bundle/
   │           ├── v3dstar.metallib
   │           ├── default.metallib
   │           ├── fdsr.tflite
   │           ├── flwa.tflite
   │           ├── model.bmd
   │           ├── newredblue.png
   │           └── adjust00.jpg ~ adjust06.jpg
   └── Live3DShared/
       └── ptcore.framework/                  # 深AI幻境 SDK（物理隔离，避免同时加载）
           └── Frameworks/
               └── FaceMeshIOSLib.framework/
   ```
3. 将 `Live3D/` 放入 iOS「文件」App → `我的 iPhone` → `LiveContainer` → `Tweaks/`；若使用 **深AI幻境** 膜，同时将 `Live3DShared/` 放入 `我的 iPhone` → `LiveContainer/`。随后在 LiveContainer 中为目标 App 启用 `Live3D` Tweak 并签名启动即可。详细操作（含巨魔与越狱安装方式）见 [USAGE.md](USAGE.md)。

## 自行编译

在 macOS（Xcode + iOS 15.6+ SDK）上直接执行：
```bash
make
```
编译产物位于 `build/Live3D.dylib`。GitHub Actions 工作流（[`.github/workflows/build-ios-dylib.yml`](.github/workflows/build-ios-dylib.yml)）也支持自动编译 dylib 并导出/编译 `DepthAnythingV2Small.mlmodelc`。

---

<a id="english"></a>

# Live3D — Universal iOS Glasses-Free Stereoscopic 3D Synthesis Tweak

> Pure AI-built project (Gemini + Antigravity)  
> Community QQ Group: `869206374`

**Live3D** is a **universal iOS glasses-free stereoscopic 3D synthesis tweak** (`Live3D.dylib`) supporting independent cold-switching across multiple film brands on **LiveContainer / TrollStore (TrollFools) / Jailbroken devices**. It dynamically loads the selected vendor's official lenticular rendering framework (`S3dapi.framework` or `ptcore.framework`) in isolation, combining multi-pipeline capture (`AVPlayerLayer` / `AVSampleBufferDisplayLayer` / OpenGL ES / Metal), cross-app shared optical calibration, and front-camera eye tracking (including 180° reverse-landscape symmetric correction) around three equal core capabilities:

1. **Native 3D Media & Game Streaming Stereoscopic Synthesis**: Side-by-Side (SBS) / Top-Bottom (TB) support for 3D movies, PC game 3D patches / SuperDepth3D + Moonlight streaming, native split-screen 3D emulators, and more.
2. **VR 180° / 360° Panoramic Video Glasses-Free 3D Synthesis**: Real-time glasses-free stereoscopic rendering for VR 180° / 360° videos with view rotation and FOV adjustment.
3. **Real-Time AI 2D → 3D Depth Synthesis**: CoreML Apple Neural Engine–accelerated Depth Anything V2-Small + 32-step DIBR disparity reconstruction to turn everyday 2D videos, livestreams, and games into real-time stereoscopic 3D.

> **Disclaimer**: This repository contains only open-source tweak source code and CoreML model export scripts. No proprietary third-party binaries or assets (`S3dapi.framework`, `TDBundle.bundle`, `.metallib` from `com.vstar3d.ddd`, or `ptcore.framework`, `FaceMeshIOSLib.framework` from `com.zj.live3d`) are distributed here. Users must extract required runtime resources from their own legally obtained official packages.

## Supported Glasses-Free 3D Screen Protectors

| Brand / Solution | Status | Notes |
| :--- | :--- | :--- |
| **Lititong / 3DFan (立体通 / 3D饭, VStar3D / `S3dapi.framework`)** | ✅ **Fully Supported (Verified on Device)** | Lenticular weaving, front-camera eye tracking with 180° reverse-landscape symmetric correction, built-in 3-step manual & auto calibration, official sync, native 3D / VR / CoreML ANE real-time 2D→3D |
| **ShenAI Huanjing / ShenAI Vision (深AI幻境 / 深艾视界, `com.zj.live3d` / `ptcore.framework`)** | 🧪 **Adapted (Untested on Device)** | Code adaptation complete for isolated `ptcore.framework` cold-switching, built-in auto/manual calibration, and official sync; pending real-device verification — feedback from ShenAI film owners welcome |
| **QBArmour / Lifangdun (立方盾 nano-ceramic optical 3D film)** | ⬜ **Not Yet Supported** | Adaptation samples or PRs welcome |
| **SuperD (超多维 / 3D Box / 3D东东)** | ⬜ **Not Yet Supported** | Standalone / legacy ecosystem |
| **E-Vison (易维视 / 3D视界)** | ⬜ **Not Yet Supported** | Community feedback & PRs welcome |
| **Kangde Xin / Oriental Vision (康得新 / 东方视界 3D东东)** | ⬜ **Not Yet Supported** | Legacy solution |
| **Other generic slanted-lenticular / cylindrical-lens 3D films** | 🟡 **Experimental** | Try either the 3DFan or ShenAI engine and fine-tune pitch/slant via manual calibration; results depend on whether the film's physical pitch falls within SDK limits |

## Compatibility & iOS Version Requirements

- **iOS Version**: Prebuilt `Live3D.dylib` targets **`iOS 15.6+` (arm64)** (CoreML `DepthAnythingV2Small.mlmodelc` also requires iOS 15+; A14+ ANE delivers the smoothest inference; verified up to iOS 26 / 27.x). For iOS 15.0–15.5, change `-miphoneos-version-min=15.0` in `Makefile` and build from source.
- **LiveContainer (Non-Jailbroken, Recommended)**: ✅ **Natively Supported** — supports cross-app shared calibration in `Live3DConfig/` and isolated `Live3DShared/ptcore.framework`.
- **TrollStore (iOS 15.6 – 16.6.1 / 16.7 RC / 17.0)**: ✅ **Supported** — inject `Live3D.dylib` into installed native apps via **TrollFools** (or patch the IPA with `insert_dylib` and install via TrollStore), placing the required vendor `.framework` and `Live3DResources/` inside the app bundle or sandbox. You can also install LiveContainer via TrollStore to keep cross-app shared configuration.
- **Jailbroken Devices (Rootless / Rootful, e.g., Dopamine / palera1n, iOS 15.6+)**: ✅ **Supported** — `Live3D.dylib` does not link CydiaSubstrate (pure ObjC Runtime + `dlopen`) and can be injected into target video/game apps via ElleKit / Substitute with a Bundle ID `.plist` filter (avoid injecting into SpringBoard or system daemons). Place resources and frameworks alongside the dylib; shared config requires a writable directory (otherwise it falls back automatically to per-app `Documents/Live3DConfig/`).

## Features

- **Three Core Glasses-Free Stereoscopic 3D Synthesis Capabilities**:
  - **Native 3D Media & Game Streaming Synthesis**: **3D Side-by-Side (SBS)** and **3D Top-Bottom (TB)** for 3D movies, PC game 3D patches / SuperDepth3D + Moonlight streaming, and native split-screen 3D emulators; includes **Fill / Standard / 3D Full-Width** (with **2x Center Zoom**), zero-latency GPU **Swap Eyes**, and **3D Screenshot**.
  - **VR 180° / 360° Panoramic Video Synthesis**: **VR 180° TB/LR** and **VR 360° TB/LR** glasses-free stereoscopic viewing with view rotation and FOV adjustment.
  - **Real-Time AI 2D → 3D Depth Synthesis**: CoreML `DepthAnythingV2Small.mlmodelc` (518×294 FP16 pinned to CPU + ANE) + GPU bilateral temporal smoothing + 32-step fine ray-marching symmetric DIBR stereo warping for 2D videos, livestreams, and games; real-time **0.5x ~ 10.0x** depth strength, **Brightness Compensation** (`1.00 ~ 1.25`, default `1.15`), **Auto Backlight Boost**, and **Crosstalk Suppression** (`抑制串扰`, default OFF).
- **Multi-Brand Isolated Cold-Switch**:
  - Prompts a secondary menu on first launch to choose your 3D film brand (**3DFan / Lititong** — verified on device, or **ShenAI Huanjing** — adapted, pending real-device verification) and saves it globally.
  - Switch brands anytime via the calibration section menu (`3D 膜厂家：xxx ›`) and restart the host app (cold-switch) to avoid colliding TFLite / Eigen / OpenCV symbols between vendor SDKs.
- **Multi-Pipeline Capture**:
  - Native video: `AVPlayerLayer` / `AVPlayerItemVideoOutput`, `AVSampleBufferDisplayLayer`
  - OpenGL ES 2/3 video & feeds: `CAEAGLLayer` (with zero-copy ES3 → Metal interop and full ES state preservation)
  - Metal games & players: `CAMetalLayer` / `MTLCommandBuffer` (Moonlight, Unity, Unreal, PPSSPP, RetroArch, Dolphin, Infuse, mpv, etc., with cross-CommandBuffer native resolution capture)
- **Omnidirectional Eye Tracking & Keep-Awake**:
  - Real-time front-camera eye tracking with on-screen viewing distance HUD (mm) and `< 300mm` close-distance alert.
  - Exact **180° reverse-landscape symmetric eye tracking and phase calibration** — both normal and reverse landscape orientations work seamlessly.
  - Keeps display awake automatically during active 3D synthesis and restores host idle-timer rules upon exit; optional auto-stop when no synthesizable surface is detected.
- **Shared Global Optical Calibration**:
  - Built-in 1:1 physical-pixel **Auto Calibration** and **Manual Calibration** for both supported film brands, plus official parameter sync, copy/paste, and optical report.
  - Saved in `Live3DConfig/` and shared across all apps in LiveContainer.
- **Edge-Docked Floating Ball**:
  - Automatically docks into an unobtrusive edge bar and remembers its last position; hideable and restorable anytime via a **three-finger double-tap**.

## Installation

1. Download `Live3D-v1.0.8-LiveContainer-Tweak.zip` from [GitHub Releases](https://github.com/fkun1754/livecontainer-live3d/releases) and extract it (or download `Live3D.dylib` + `DepthAnythingV2Small.mlmodelc.zip` individually and extract vendor assets using `scripts/extract_resources.py`).
2. **Recommended LiveContainer Directory Layout** (`ptcore.framework` MUST reside outside `Tweaks/` under `LiveContainer/Live3DShared/` so LiveContainer does not auto-load both SDKs simultaneously):
   ```text
   LiveContainer/
   ├── Tweaks/
   │   └── Live3D/
   │       ├── Live3D.dylib
   │       ├── S3dapi.framework/
   │       ├── 使用说明.txt
   │       ├── Live3DConfig/
   │       └── Live3DResources/
   │           ├── DepthAnythingV2Small.mlmodelc/
   │           ├── TDBundle.bundle/
   │           ├── v3dstar.metallib
   │           ├── default.metallib
   │           ├── fdsr.tflite
   │           ├── flwa.tflite
   │           ├── model.bmd
   │           ├── newredblue.png
   │           └── adjust00.jpg ~ adjust06.jpg
   └── Live3DShared/
       └── ptcore.framework/
           └── Frameworks/
               └── FaceMeshIOSLib.framework/
   ```
3. Copy `Live3D/` to `On My iPhone/LiveContainer/Tweaks/` (and `Live3DShared/` to `On My iPhone/LiveContainer/` if using ShenAI Huanjing), enable the `Live3D` tweak for your target app in LiveContainer, re-sign, and launch. See [USAGE.md](USAGE.md) for TrollStore and Jailbreak setup details.

## Building from Source

On macOS (Xcode with iOS 15.6+ SDK):
```bash
make
```
Output is written to `build/Live3D.dylib`. See [`.github/workflows/build-ios-dylib.yml`](.github/workflows/build-ios-dylib.yml) for automated CI builds and CoreML model compilation.
