# Live3D — LiveContainer 全局裸眼 3D 模块 (路线 B)

将 `com.vstar3d.ddd` (Fan Threed / 立体通) 官方的 `S3dapi.framework` 裸眼 3D 渲染、光栅校准、AI 2D→3D、前置人眼追踪能力移植为 **LiveContainer 全局 Tweak 模块**，一次安装与校准，容器内所有视频类与游戏类 App 通用。

## 功能特性
- **游戏 & Metal 播放器 Hook** (`CAMetalLayer` / `MTLCommandBuffer`)：无损拦截 Metal 渲染帧，实时合成为裸眼 3D 光栅交织画面（适配 Unity / Unreal / PPSSPP / RetroArch / Dolphin / Infuse / mpv / VLC Metal 等）。
- **视频类 App Hook** (`AVPlayerLayer` / `AVPlayerItemVideoOutput`)：零拷贝提取视频帧到 Metal 纹理并叠加裸眼 3D 图层（适配原生 AVPlayer 视频播放器）。
- **官方完整 3D 引擎**（通过 `dlopen(..., RTLD_LOCAL)` 动态隔离加载 `S3dapi.framework`，避免与宿主 App 的 OpenCV/TFLite 产生符号冲突）：
  - AI 实时 2D → 3D (`model.bmd`)
  - 左右 SBS / 上下 TB → 裸眼 3D 交织 (`v3dstar.metallib`)
  - 前置摄像头人眼追踪 (`fdsr.tflite` + `flwa.tflite`)
  - 3D 效果增强模式 (Plus Mode)、景深强度、左右眼互换、横竖屏自适应
- **全局共享校准**：内置 1:1 物理像素全屏校准界面（加载官方校准图，可调相位/倾角/节距/视距/斜率），保存至 `SharedConfig/` 后**所有 LiveContainer 内的 App 自动共享同一份校准数据**。

## 安装到 LiveContainer 的步骤

1. 将打包好的整个 `Live3D` 文件夹（结构如下）放入 LiveContainer 的全局 `Tweaks` 目录（通过 iOS「文件」App → `我的 iPhone` → `LiveContainer` → `Tweaks`）：
   ```
   LiveContainer/Tweaks/Live3D/
   ├── Live3D.dylib
   ├── SharedConfig/
   └── Live3DResources/
       ├── S3dapi.framework/
       ├── TDBundle.bundle/
       ├── v3dstar.metallib
       ├── default.metallib
       ├── fdsr.tflite
       ├── flwa.tflite
       ├── model.bmd
       ├── newredblue.png
       └── adjust00.jpg ~ adjust06.jpg
   ```
2. 在 LiveContainer 中对目标 App（或全局设置）确认未开启「禁用 TweakLoader」，正常启动 App。
3. 进入 App 后，屏幕右侧会出现半透明的 **「3D」悬浮球**（隐藏后可随时用 **三指双击屏幕** 呼出）：
   - 首次使用建议点 **「打开 3D 光学膜校准界面」**，贴好 3D 膜微调相位/倾角/节距并点 **「保存全局配置」**。
   - 看 2D 视频/玩 2D 游戏选 **AI 2D→3D**；看左右/上下 3D 片源选 **左右 3D / 上下 3D**。
   - 如需开启人眼追踪，首次打开时允许前置摄像头权限即可。
