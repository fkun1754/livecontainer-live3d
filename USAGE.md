# Live3D 模块安装与使用说明

适用对象：**立体通（3DFan）裸眼 3D 钢化膜 / 手机膜** + iOS **LiveContainer**  
作者说明：纯 AI 构建项目（Gemini + Antigravity）  
交流 QQ 群：`869206374`

---

## 一、安装步骤

1. 下载并解压完整压缩包 `Live3D-v1.0.2-LiveContainer-Tweak.zip`，得到 `Live3D` 文件夹。
2. 打开 iPhone 的 **「文件」App**，进入目录：
   `我的 iPhone` → `LiveContainer` → `Tweaks`
3. 将整个 **`Live3D`** 文件夹复制/移动进去，确保路径结构为：
   - `LiveContainer/Tweaks/Live3D/Live3D.dylib`
   - `LiveContainer/Tweaks/Live3D/S3dapi.framework/`
   - `LiveContainer/Tweaks/Live3D/Live3DResources/`
   - `LiveContainer/Tweaks/Live3D/Live3DConfig/`
   *(更新模块时直接用新版 `Live3D.dylib` 覆盖原文件即可，已保存的校准配置 `Live3DConfig/` 不会丢失。)*
4. 打开 **LiveContainer**，长按你要使用的目标 App（视频播放器、浏览器、串流客户端或游戏）→ 打开 **设置 / Tweak** → 勾选启用 **`Live3D`**（全局默认插件或单独指定该文件夹），保存并重新签名运行 App。
5. 启动 App 后，屏幕边缘会出现一个**白色悬浮球（会自动贴边收起为细条）**，点击即可打开 Live3D 控制面板。

---

## 二、首次使用：光栅膜校准（只需校准一次，容器内全局通用）

在贴好立体通裸眼 3D 膜后，**必须先做一次光栅校准**，否则会出现重影或串扰。校准参数保存在 `Live3DConfig/` 中，LiveContainer 里所有开启 Live3D 的 App 自动共享同一套配置。

> **重要横屏方向**：竖屏可直接使用；**横屏观看或校准时请尽量让前置摄像头位于屏幕左侧（顺时针旋转手机）**。若反向横屏，面板会提示旋转方向；手动校准界面的调节条会自动切换到远离前置摄像头的一侧。

你可以从下面三种方式任选一种完成校准：

### 方式 1：从正版「3D饭 / 立体通」一键同步（最推荐）
如果你已经用正版《3D饭 / 立体通》App 校准好了手机膜：
1. 在正版 App 的校准/设置页面复制校准参数，或在控制面板点击 **「3D饭同步」** 直接同步本机参数；
2. 也可以在其他 App 里点击 **「复制参数」** / **「粘贴参数」** 迁移。

### 方式 2：手动校准（3 步法，无镜子校准盒也能完成）
点击控制面板中的 **「手动校准」**：
- **第 1 步（水平位置对齐）**：闭上一只眼，仅用单眼看屏幕，用右侧（反横屏时为左侧）的滑杆或 `+/-` 微调，直到看清一条连续不间断、没有错位的竖线（或两个视角图形完全对齐），点击下一步。
- **第 2 步（光栅节距对齐）**：保持单眼观看，微调滑杆让整个画面上下颜色均一、没有斜纹或条纹干扰，点击下一步。
- **第 3 步（精细相位锁定）**：微调至画面最清晰、最纯净且无重影，点击保存。保存后立即全局生效，无需重启 App。

### 方式 3：自动校准（需要镜子校准盒）
点击 **「自动校准」**，按界面提示授权前置摄像头权限并将屏幕对准镜子完成自动识别。*(三指轻点屏幕可随时取消自动校准。)*

---

## 三、看片与玩游戏操作指南

### 1. 悬浮球与手势
- **拖动**：按住悬浮球可任意拖动到屏幕四周合适位置，会自动记忆上次位置。
- **贴边收起**：无操作几秒后会自动收缩为半透明贴边细条，减少遮挡。
- **隐藏与呼出**：面板底部可点击 **「隐藏悬浮球（三指双击呼出）」**；隐藏后随时用 **三根手指同时双击屏幕** 即可重新呼出。

### 2. 显示模式与片源格式
打开视频或进入游戏界面后，点击悬浮球：
- **显示模式**：切换 **「2D 原画」** / **「3D 合成」**。
  - 若开启“2D 原画”，相当于暂停裸眼 3D 交织渲染。
- **片源格式**：
  - **2D 转 3D**：普通 2D 视频、直播、B站、短视频、网页视频等，通过 CoreML 神经引擎（ANE）实时计算深度图并合成为 3D。
  - **3D 左右 (SBS)** / **3D 上下 (TB)**：原生 3D 电影、3D 串流（如配合游戏 3D 补丁/Moonlight 串流）。
  - **VR 180 上下 / 左右**、**VR 360 上下 / 左右**：全景 VR 视频转裸眼 3D 观看。
- **画面比例**：可在 **「满屏」 / 「标准」 / 「3D 全宽」** 之间切换，适配全幅（Full-SBS）和半幅（Half-SBS）片源。
- **AI 深度强度（0.5x ~ 5.0x）**：仅在 **「2D 转 3D」** 时生效，实时调节立体出屏/景深强度；若觉得边缘重影增大可适当回调（建议日常 `1.5x ~ 2.5x`）。
- **左右眼交换**：如果发现前后景深反了（近的凹进去、远的凸出来），或观看交叉眼片源时开启即可瞬间对调。
- **无画面自动关闭 3D**：
  - 默认关闭（即保持用户当前开启的 3D 合成状态）。
  - 如需退出播放器页自动停用合成，可自行打开此开关。

### 3. 人眼追踪与常亮说明
- **人眼跟踪**：默认开启，利用前置摄像头实时追踪双眼位置并动态补偿光栅视角，移动头部也能减少重影。
- **显示人眼距离 / 距离过近提醒**：在右上角实时显示当前眼睛到屏幕的距离（mm），小于 `300mm` 时提醒适当拿远。
- **屏幕常亮保护**：在开启 **3D 合成** 且检测到正在播放/渲染画面时，模块会自动保持屏幕常亮（防止因前置摄像头被眼追占用导致系统注视感知失效而自动息屏）；切回 **2D 原画** 或退出合成后自动恢复宿主 App 原有的息屏规则。
- **3D 截屏**：点击 **「3D 截屏」** 可保存当前合成/原始画面到系统相册（需授予相册写入权限）。

---

## 四、常见问题排查

1. **画面有重影、发虚或立体感反了？**
   - 检查是否做过**光栅校准**，重影明显优先重新执行一次 **手动校准**。
   - 检查手机是否**反向横屏**（前置摄像头应在左侧），或试着关闭后重新打开一次 **「人眼跟踪」**。
   - 若远近凹凸是反的，打开控制面板里的 **「左右眼交换」**。
2. **「2D 转 3D」没有立体效果或显示还是平的？**
   - 确认顶部状态栏里深度引擎显示已就绪（如 `DA-V2 (518x294 XXms XXHz)`），而不是 `未加载`。
   - 检查 `Live3DResources/DepthAnythingV2Small.mlmodelc/` 文件夹是否完整放入手机目录。
3. **开启 3D 合成后提示“未检测到画面源”？**
   - 先开始播放视频或进入 3D 游戏渲染画面，再切换为 **3D 合成**。
   - 极少数使用独立系统播放器弹窗或 DRM 加密保护的视频内容，系统不允许读取视频纹理帧，属于 iOS 系统机制限制。
4. **如何反馈问题或导出诊断日志？**
   - 运行日志位于当前 App 沙盒 `Documents/live3d_diag.log`，控制面板点击 **「光学参数报告」** 可查看当前校准与运行状态。欢迎到 QQ 群 **`869206374`** 交流反馈。

---

## English Quick Start

1. **Install**: Extract `Live3D-v1.0.2-LiveContainer-Tweak.zip` and copy the `Live3D/` folder into iOS **Files → On My iPhone → LiveContainer → Tweaks/**. Enable the `Live3D` tweak for your target app in LiveContainer, re-sign, and launch.
2. **Calibrate Once**: Tap the edge floating ball → run **Manual Calibration (3 steps)** (or **3DFan Sync** / **Auto Calibration** with mirror box). Keep the front camera on the **left** side in landscape orientation. Calibration data in `Live3DConfig/` is shared across all LiveContainer apps.
3. **Play & Switch Formats**: Choose **2D to 3D** (CoreML ANE real-time depth, `0.5x–5.0x`), **SBS / TB 3D**, or **VR 180°/360°**. Toggle **Swap Eyes** if depth appears inverted.
4. **Controls**: Drag the floating ball anywhere (position is saved); hide it anytime and **three-finger double-tap** the screen to bring it back.

