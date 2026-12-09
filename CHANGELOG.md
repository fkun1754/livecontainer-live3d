# 更新日志 / Changelog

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
