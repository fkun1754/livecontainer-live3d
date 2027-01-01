# 更新日志 / Changelog

## v1.0.3 (2027-01-02)

### 中文
- **原生视频分辨率捕获与 UI 自适应对齐**：
  - 优化 Metal 渲染管线的跨 CommandBuffer 原生 YUV/RGB 视频源捕获，绕过黑边与屏幕分辨率缩放，保留原始视频分辨率并避免弹幕被遮挡。
  - 修复 UI 变化触发的 60Hz 对齐抖动与彩虹阴影问题。
  - 修复视频暂停时（Metal / AVPlayer 管线）原生帧缓存过期或控件弹出导致 3D 合成异常的问题。
- **AI 2D→3D 边缘与画质优化**：
  - 优化深度图高强度下的前景边缘过渡，减少边缘割裂与锯齿。
  - 新增「亮度补偿」滑块（`1.00 ~ 1.25`，默认 `1.15`）与「自动提亮背光」开关。
  - 原「3D 效果增强 (Plus)」更名为 **「抑制串扰」**，并默认关闭以保持更高基础亮度。
- **3D 全宽模式与面板体验**：
  - 3D 全宽模式下新增 **「画面放大两倍」** 开关（默认关闭），按原单眼比例居中 2 倍无拉伸放大且无黑边遮挡。
  - 控制面板标题栏新增模块版本号显示（`Live3D 控制台 v1.0.3`）。

### English
- **Native Video Resolution Capture & UI-Adaptive Alignment**:
  - Upgraded Metal cross-CommandBuffer native YUV/RGB video source capture to synthesize at original video resolution without black-bar cropping or danmaku clipping.
  - Fixed 60Hz UI-adaptive alignment drift and rainbow ghosting during UI transitions.
  - Fixed abnormal 3D synthesis when playback is paused (preserving last native Metal frame and redrawing paused AVPlayer frames on layout/setting changes).
- **AI 2D-to-3D Edge & Brightness Refinements**:
  - Improved foreground depth-edge conditioning to reduce edge tearing at high depth strength.
  - Added **Brightness Compensation** slider (`1.00 ~ 1.25`, default `1.15`) and **Auto Backlight Boost** toggle.
  - Renamed 3D Plus Mode to **Crosstalk Suppression (`抑制串扰`)** and defaulted it to OFF for brighter baseline output.
- **Full-Width 3D & Control Panel**:
  - Added **2x Center Zoom (`画面放大两倍`)** toggle under Full-Width 3D (default OFF), scaling 2x uniformly without stretch or black-bar clipping.
  - Added module version display (`v1.0.3`) in the control panel header.

---

## v1.0.2 (2026-12-09)

### 中文
- **AI 2D→3D 渲染管线与能效深度优化**：
  - CoreML 深度推理锁定 **CPU + 神经引擎（`MLComputeUnitsCPUAndNeuralEngine`）**，避免与视频解码、DIBR 合成及光栅交织争抢 GPU 资源。
  - 新增 **OpenGL ES 3 → Metal 零拷贝直通管线**（三缓冲 `IOSurface` + 硬件 `glBlitFramebuffer` + `glFenceSync`），针对支持 ES3 的播放器消除每帧 `glReadPixels` 阻塞、多次 CPU 内存拷贝及颜色翻转耗时（不支持时自动回退兼容路径）。
  - 合并 Metal 预处理与 DIBR 立体合成为单一 `MTLCommandBuffer`，并将后台深度时域滤波改为异步回调，减少一半每帧 GPU 同步等待。
  - AI 2D→3D 单眼合成输出上限调整为 `960px`（保持宽高比并超过 6.1 寸光栅单眼物理分辨率），大幅降低 GPU 负载与机身发热。
  - 支持通用 `.mlmodelc` 深度模型自动发现加载，并在控制面板实时显示单帧推理耗时与帧率（如 `DA-V2 (518x294 12ms 30Hz)`）。
- **模块内附使用说明**：完整包内置 `使用说明.txt`，并在仓库新增 `USAGE.md`。

### English
- **AI 2D-to-3D Pipeline & Efficiency Optimization**:
  - Pin CoreML inference strictly to **CPU + Neural Engine (`MLComputeUnitsCPUAndNeuralEngine`)** with automatic fallback so it does not contend for GPU cycles with video decode, DIBR synthesis, or lenticular weaving.
  - Added **Zero-Copy OpenGL ES 3 → Metal Interop** (triple-buffered `IOSurface` + hardware `glBlitFramebuffer` + `glFenceSync`), eliminating `glReadPixels` CPU stalls and multi-pass CPU copies/swaps on ES3 players with seamless fallback.
  - Merged Metal preprocessing and DIBR stereo warping into a single `MTLCommandBuffer`, switched temporal smoothing completion to async callbacks, and capped AI 2D-to-3D per-eye output to `960px` (aspect-preserving) to reduce GPU load and heat.
  - Added generic `.mlmodelc` auto-discovery and live per-frame ANE inference latency/FPS telemetry in the control panel status line.
- **Included Usage Guide**: Bundled `使用说明.txt` inside the full tweak archive and added `USAGE.md`.

---

## v1.0.1 (2026-12-09)

### 中文
- **修复手动校准相位偏移与保存失效**：
  - 保存校准后自动重建 `MS3DApi` 实例，退出校准页面即可实时应用最新相位与光学参数，无需重启宿主 App。
  - 修复第 3 步保存时重复调用 `handADSave` 导致的 `+0.10`（约 36°）相位偏移问题，仅在第 2 步调整过节距时于进入第 3 步前折算保存，第 3 步仅调用异步 `setSave` 并等待同步完成后退出。
  - 修正第 1、3 步进入时滑杆零点基准读取时机，防止步进起点偏移。
- **优化手动校准界面布局**：
  - 将垂直调节滑杆与 `+/-` 微调按钮移至远离前置摄像头的一侧（正常横屏在右侧，反向横屏自动镜像切至左侧），避免调节时手指遮挡人眼追踪镜头。
- **发布完整模块包**：Release 同步提供开箱即用的 `Live3D-v1.0.1-LiveContainer-Tweak.zip`。

### English
- **Fix Manual Calibration Phase Shift & Hot-Reload**:
  - Rebuild `MS3DApi` after saving calibration so updated optical/phase parameters take effect immediately without restarting the host app.
  - Fix the `+0.10` (~36°) phase shift caused by calling `handADSave` after Step 3; fold Step 2 pitch adjustments before entering Step 3 and call only asynchronous `setSave` on final save with completion wait.
  - Sync slider zero-baselines after `handAdjust:` resets state.
- **Calibration Slider Placement**:
  - Move the vertical adjustment slider and `+/-` buttons away from the front camera (right side in normal landscape, automatically mirrored to the left side in reverse landscape) to prevent obstructing eye tracking.
- **Full Tweak Bundle**: Added ready-to-use `Live3D-v1.0.1-LiveContainer-Tweak.zip` to GitHub Release.

---

## v1.0.0 (2026-12-08)

### 中文
- 首次公开发布，支持 `AVPlayerLayer`、`AVSampleBufferDisplayLayer`、`CAEAGLLayer`（OpenGL ES 2/3）与 `CAMetalLayer` / `MTLCommandBuffer`（Metal）多渲染管线裸眼 3D 合成。
- 集成基于 CoreML ANE 的 `DepthAnythingV2Small.mlmodelc` 实时 2D→3D 管线（`0.5x ~ 5.0x` 深度强度调节），默认开启官方 3D 效果增强模式（Plus Mode）。
- 支持 2D 转 3D、3D 左右/上下、VR 180°/360°、画面比例切换、左右眼交换、3D 截屏、前置人眼追踪、3D 合成常亮保护与 1:1 物理像素全局共享校准。

### English
- Initial release supporting `AVPlayerLayer`, `AVSampleBufferDisplayLayer`, `CAEAGLLayer` (OpenGL ES 2/3), and `CAMetalLayer` / `MTLCommandBuffer` (Metal) glasses-free 3D synthesis.
- Integrated CoreML ANE `DepthAnythingV2Small.mlmodelc` real-time 2D-to-3D pipeline (`0.5x ~ 5.0x` depth strength) with official 3D Plus Mode enabled by default.
- Added 2D-to-3D, SBS/TB, VR 180°/360°, aspect modes, eye swap, 3D screenshot, front-camera eye tracking, keep-awake assertion, and shared 1:1 physical-pixel calibration.
