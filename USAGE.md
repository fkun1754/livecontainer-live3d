# Live3D 模块安装与使用说明

定位：**通用 iOS 裸眼立体 3D 合成插件**（涵盖 **原生 3D 片源与游戏串流立体合成**、**VR 180°/360° 全景视频裸眼 3D 合成** 与 **实时 AI 2D→3D 深度合成** 三大核心能力）  
膜厂适配：**3D饭 / 立体通**（✅ 已完整适配，实机验证通过）、**深AI幻境 / 深艾视界**（🧪 已适配，待实机测试验证，支持多膜厂独立冷切换）  
适用环境：**LiveContainer（推荐） / 巨魔 TrollFools / 越狱设备**  
作者说明：纯 AI 构建项目（Gemini + Antigravity）  
交流 QQ 群：`869206374`

---

## 一、兼容环境与 iOS 版本要求

- **iOS 版本要求**：当前预编译 `Live3D.dylib` 最低部署目标为 **`iOS 15.6+`（arm64）**（CoreML `DepthAnythingV2Small.mlmodelc` 同样需 iOS 15+，A14 及以上芯片 ANE 推理最流畅；实测支持至最新 iOS 26 / 27.x）。如需在 iOS 15.0–15.5 使用，可在 `Makefile` 中修改 `-miphoneos-version-min=15.0` 后自行编译。
- **LiveContainer（免越狱，推荐）**：✅ **原生支持**，支持跨 App 全局共享 `Live3DConfig/` 校准参数与 `Live3DShared/ptcore.framework` 隔离目录。
- **巨魔设备（TrollStore，iOS 15.6 – 16.6.1 / 16.7 RC / 17.0）**：✅ **支持** — 推荐通过 **TrollFools** 将 `Live3D.dylib` 直接注入已安装的原生 App（或用 `insert_dylib` 注入 IPA 后由巨魔安装），并将对应膜厂的 `.framework` 与 `Live3DResources/` 放入目标 App 包内或沙盒目录；亦可在巨魔上直接安装 LiveContainer 以获得跨 App 共享配置。
- **越狱设备（Rootless / Rootful，如 Dopamine / palera1n，iOS 15.6+）**：✅ **支持** — `Live3D.dylib` 不硬链接 CydiaSubstrate，纯 ObjC Runtime + `dlopen` 实现，可通过 ElleKit / Substitute 配合 `.plist` Bundle ID 过滤器注入目标视频/游戏 App（建议不要全局注入 SpringBoard 等系统进程）。资源与框架可放在 dylib 同级目录，跨 App 共享配置需确保目录可写（否则自动回退至各 App 独立沙盒 `Documents/Live3DConfig/`）。

---

## 二、安装步骤

### 方式 A：LiveContainer 安装（推荐）

1. 下载并解压完整压缩包 `Live3D-v1.0.8-LiveContainer-Tweak.zip`。
2. 打开 iPhone 的 **「文件」App**，按以下目录结构放置文件：
   - 将 **`Live3D/`** 放入 `我的 iPhone` → `LiveContainer` → `Tweaks/`：
     - `LiveContainer/Tweaks/Live3D/Live3D.dylib`
     - `LiveContainer/Tweaks/Live3D/S3dapi.framework/`
     - `LiveContainer/Tweaks/Live3D/Live3DResources/`
     - `LiveContainer/Tweaks/Live3D/Live3DConfig/`
     - `LiveContainer/Tweaks/Live3D/使用说明.txt`
   - 若使用 **深AI幻境** 膜，将 **`Live3DShared/`** 放入 `我的 iPhone` → `LiveContainer/`：
     - `LiveContainer/Live3DShared/ptcore.framework/`（内含 `Frameworks/FaceMeshIOSLib.framework/`）

   > **重要提示**：`ptcore.framework` 必须放在 `Tweaks/` 之外的 `LiveContainer/Live3DShared/` 目录中，切勿放进 `Tweaks/Live3D/`，否则 LiveContainer 会递归同时加载两套 SDK 引发符号冲突。
   > *(更新模块时直接用新版 `Live3D.dylib` 覆盖原文件即可，已保存的校准配置 `Live3DConfig/` 不会丢失。)*

3. 打开 **LiveContainer**，长按目标 App（视频播放器、浏览器、串流客户端或游戏）→ 打开 **设置 / Tweak** → 勾选启用 **`Live3D`**，保存并重新签名运行 App。
4. 启动 App 后，屏幕边缘会出现一个**白色悬浮球（会自动贴边收起为细条）**，点击即可打开 Live3D 控制面板。

### 方式 B：巨魔（TrollStore / TrollFools）与越狱设备安装

- **巨魔 TrollFools**：使用 TrollFools 向已安装的目标 App 注入 `Live3D.dylib`，并将所用膜厂对应的 `.framework` 与 `Live3DResources/` 放入目标 App 包内或沙盒目录（若希望多 App 共享校准，也可以直接在巨魔上安装 LiveContainer 并按方式 A 部署）。
- **越狱（ElleKit / Substitute）**：将 `Live3D.dylib` 与自定义 `.plist`（仅过滤目标视频/游戏 Bundle ID，勿注入 SpringBoard）放入插件目录，并将框架与 `Live3DResources/` 放在 dylib 同级目录即可。

---

## 三、首次使用：选择 3D 膜厂家与光栅校准（一次校准，全局通用）

### 1. 选择 3D 膜厂家（独立冷切换）
- **初次打开**：首次点击悬浮球打开 Live3D 控制面板时，会自动弹出二级菜单，选择您当前贴合的 3D 膜品牌（**3D饭 / 立体通**（实机验证通过）或 **深AI幻境**（已适配，待实机测试验证）），选择结果会全局保存。
- **后续切换**：如需更换膜厂，点击控制面板校准区的二级菜单 **`3D 膜厂家：xxx ›`** 重新选择，然后**重启宿主 App** 生效（由于不同膜厂 SDK 内部链接了同名 TFLite / Eigen / OpenCV 符号，同进程内不能热切换，必须冷重启生效）。

### 2. 完成光栅校准
在贴好裸眼 3D 膜后，**必须先做一次光栅校准**，否则会出现重影或串扰。校准参数保存在 `Live3DConfig/` 中，LiveContainer 内所有开启 Live3D 的 App 自动共享同一套配置。

> **全向横屏支持**：v1.0.8 已完整支持 **180° 反向横屏对称眼追与相位校正**，竖屏、正横屏、反横屏均可无缝观看与校准，无需刻意限制前置摄像头所在方向。手动校准的滑杆也会自动避开前置摄像头一侧。

你可以从下面三种方式任选一种完成校准（3D饭 / 立体通 与 深AI幻境 均已完成代码适配，其中深AI幻境待实机测试验证）：

#### 方式 1：从官方 App 一键同步（最推荐）
如果你已经用正版官方 App（《3D饭 / 立体通》或《深AI幻境》）校准好了手机膜：
1. 在控制面板点击对应的 **官方同步** 按钮直接同步本机参数；
2. 也可以通过 **「复制参数」** / **「粘贴参数」** 跨设备或跨容器迁移。

#### 方式 2：手动校准（无镜子校准盒也能完成）
点击控制面板中的 **「手动校准」**（3D饭 / 立体通为 3 步法，深AI幻境为对应光栅参数微调）：
- **第 1 步（水平位置对齐）**：闭上一只眼，仅用单眼看屏幕，用滑杆或 `+/-` 微调，直到看清一条连续不间断、没有错位的竖线（或两个视角图形完全对齐），点击下一步。
- **第 2 步（光栅节距对齐）**：保持单眼观看，微调滑杆让整个画面上下颜色均一、没有斜纹或条纹干扰，点击下一步。
- **第 3 步（精细相位锁定）**：微调至画面最清晰、最纯净且无重影，点击保存。保存后立即全局生效，无需重启 App。

#### 方式 3：自动校准（需要镜子校准盒）
点击 **「自动校准」**，按界面提示授权前置摄像头权限并将屏幕对准镜子完成自动识别。*(三指轻点屏幕可随时取消自动校准。)*

---

## 四、看片与玩游戏操作指南

### 1. 悬浮球与手势
- **拖动**：按住悬浮球可任意拖动到屏幕四周合适位置，会自动记忆上次位置。
- **贴边收起**：无操作几秒后会自动收缩为半透明贴边细条，减少遮挡。
- **隐藏与呼出**：面板底部可点击 **「隐藏悬浮球（三指双击呼出）」**；隐藏后随时用 **三根手指同时双击屏幕** 即可重新呼出。

### 2. 显示模式与片源格式
打开视频或进入游戏界面后，点击悬浮球：
- **显示模式**：切换 **「2D 原画」** / **「3D 合成」**（开启“2D 原画”即暂停裸眼 3D 交织渲染）。
- **片源格式（三大立体合成能力）**：
  - **3D 左右 (SBS)** / **3D 上下 (TB)**：原生 3D 电影、PC 游戏 3D 补丁 / SuperDepth3D + Moonlight 串流、原生分屏 3D 模拟器等。
  - **VR 180 上下 / 左右**、**VR 360 上下 / 左右**：全景 VR 视频裸眼 3D 观看，支持视角旋转与 FOV 调节。
  - **2D 转 3D**：普通 2D 视频、直播、B站、短视频、网页视频与 2D 游戏，通过 CoreML 神经引擎（ANE）运行 Depth Anything V2-Small + 32 步 DIBR 视差重建实时立体化。
- **画面比例**：可在 **「满屏」 / 「标准」 / 「3D 全宽」** 之间切换，适配全幅（Full-SBS）和半幅（Half-SBS）片源。
  - **画面放大两倍**：在 **3D 全宽** 模式下可开启（默认关闭），按原单眼比例居中 2 倍无拉伸放大且无黑边遮挡。
- **AI 深度强度（0.5x ~ 10.0x）**：仅在 **「2D 转 3D」** 时生效，配合 32 步精细光线步进实时调节立体出屏/景深强度（日常建议 `1.5x ~ 3.5x`，喜欢强出屏可继续拉高）。
- **亮度补偿（1.00 ~ 1.25，默认 1.15）与自动提亮背光**：补偿裸眼 3D 光栅带来的亮度损耗，可选自动提亮屏幕背光。
- **抑制串扰**：默认关闭以保持更高基础亮度；在暗场高对比度片源出现轻微鬼影时可按需开启。
- **左右眼交换**：如果发现前后景深反了（近的凹进去、远的凸出来），或观看交叉眼片源时开启即可瞬间对调。
- **无画面自动关闭 3D**：默认关闭（保持当前 3D 合成状态）；如需退出播放器页自动停用合成可自行打开。

### 3. 人眼追踪与常亮说明
- **人眼跟踪**：默认开启，利用前置摄像头实时追踪双眼位置并动态补偿光栅视角，正横屏与 180° 反向横屏均支持精准对称校正。
- **显示人眼距离 / 距离过近提醒**：在右上角实时显示当前眼睛到屏幕的距离（mm），小于 `300mm` 时提醒适当拿远。
- **屏幕常亮保护**：在开启 **3D 合成** 且检测到正在播放/渲染画面时，模块会自动保持屏幕常亮（防止因前置摄像头被眼追占用导致系统注视感知失效而自动息屏）；切回 **2D 原画** 或退出合成后自动恢复宿主 App 原有的息屏规则。
- **3D 截屏**：点击 **「3D 截屏」** 可保存当前合成/原始画面到系统相册（需授予相册写入权限）。

---

## 五、常见问题排查

1. **画面有重影、发虚或立体感反了？**
   - 检查是否选对了 **3D 膜厂家**（`3D 膜厂家：xxx ›`），切换后务必重启宿主 App。
   - 检查是否做过**光栅校准**，重影明显优先重新执行一次 **手动校准**。
   - 试着关闭后重新打开一次 **「人眼跟踪」**；若远近凹凸是反的，打开 **「左右眼交换」**。
   - 暗场高对比画面有轻微重影时，可尝试打开 **「抑制串扰」**。
2. **「2D 转 3D」没有立体效果或显示还是平的？**
   - 确认顶部状态栏里深度引擎显示已就绪（如 `DA-V2 (518x294 XXms XXHz)`），而不是 `未加载`。
   - 检查 `Live3DResources/DepthAnythingV2Small.mlmodelc/` 文件夹是否完整放入手机目录。
3. **切换到深AI幻境后无法加载或闪退？**
   - 检查 `ptcore.framework`（内含 `Frameworks/FaceMeshIOSLib.framework/`）是否放在 `LiveContainer/Live3DShared/ptcore.framework/`，**不要**放进 `Tweaks/Live3D/` 目录。
4. **开启 3D 合成后提示“未检测到画面源”？**
   - 先开始播放视频或进入 3D 游戏渲染画面，再切换为 **3D 合成**。
   - 极少数使用独立系统播放器弹窗或 DRM 加密保护的视频内容，系统不允许读取视频纹理帧，属于 iOS 系统机制限制。
5. **如何反馈问题或导出诊断日志？**
   - 运行日志位于当前 App 沙盒 `Documents/live3d_diag.log`，控制面板点击 **「光学参数报告」** 可查看当前校准与运行状态。欢迎到 QQ 群 **`869206374`** 交流反馈。

---

## English Quick Start

**Live3D** is a **universal iOS glasses-free stereoscopic 3D synthesis tweak** combining three equal core capabilities: **native 3D media & game streaming synthesis (SBS/TB)**, **VR 180°/360° panoramic video glasses-free 3D synthesis (with view rotation & FOV)**, and **real-time AI 2D→3D depth synthesis** (CoreML ANE Depth Anything V2-Small + 32-step DIBR).

1. **Compatibility**: Requires **iOS 15.6+ (arm64)** (verified up to iOS 26 / 27.x; rebuild with `-miphoneos-version-min=15.0` for iOS 15.0–15.5). Works on **LiveContainer** (recommended, shared config), **TrollStore** (inject via **TrollFools** or `insert_dylib`), and **Jailbroken** devices (ElleKit / Substitute with Bundle ID filter; avoid SpringBoard).
2. **Install (LiveContainer)**: Extract `Live3D-v1.0.8-LiveContainer-Tweak.zip`. Copy `Live3D/` into **Files → On My iPhone → LiveContainer → Tweaks/**. If using a **ShenAI Huanjing** film, copy `Live3DShared/` into **On My iPhone → LiveContainer/** (keep `ptcore.framework` isolated outside `Tweaks/` so LiveContainer does not auto-load both SDKs). Enable `Live3D` for your target app, re-sign, and launch.
3. **Select Film Brand & Calibrate Once**: On first open, pick your film brand (**3DFan / Lititong** — verified on device, or **ShenAI Huanjing** — adapted, untested on device; feedback welcome) from the secondary menu (saved globally; switching later via `3D 膜厂家：xxx ›` requires restarting the host app). Run **Manual Calibration**, **Official Sync**, or **Auto Calibration** (mirror box). Both normal and **180° reverse landscape** work seamlessly with exact symmetric eye tracking and phase calibration.
4. **Play & Adjust**: Choose **SBS / TB 3D** (3D movies, SuperDepth3D + Moonlight streaming, split-screen 3D emulators), **VR 180°/360°** (with view rotation & FOV), or **2D to 3D** (CoreML ANE depth, **`0.5x–10.0x`**). Fine-tune **Brightness Compensation** (`1.00–1.25`, default `1.15`), **Auto Backlight Boost**, **Crosstalk Suppression** (default OFF), **2x Center Zoom** (under 3D Full-Width), and **Swap Eyes** as needed. Drag the floating ball anywhere; hide it anytime and **three-finger double-tap** to restore.
