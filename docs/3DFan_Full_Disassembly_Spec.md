# 官方 3D饭（`com.vstar3d.ddd` v3.5.44）完整逆向拆解与移植规格书

> 本文档基于解密 IPA `com.vstar3d.ddd-3.5.44-Decrypted.ipa` 的静态 Mach-O 符号表、ObjC 运行时元数据、ARM64 汇编反编译及 Metal Shader 二进制解析整理而成，覆盖官方 3D 渲染、AI 2D→3D、人眼追踪、自动/手动校准及跨 App 参数同步的全部底层机制。

---

## 一、应用整体架构与打包资产清单

官方 3D饭采用 **Flutter（业务 UI）+ 原生 Objective-C/C++（3D 播放器/校准/硬件引擎）** 混合架构：

| 层级 | 文件 / 模块 | 职责 |
|---|---|---|
| **Flutter 业务层** | `Frameworks/App.framework`、`Flutter.framework` | 首页推荐、视频列表、用户中心、设置入口（与 3D 算法完全解耦） |
| **原生桥接与播放器层** | `Runner` 主二进制（78 个 `TD*` / `V3D*` / `AJ*` 类） | `TDPlayerModule`、`TDS3DApiManager`、`V3DMTKView`、`TDCusAVPlayer`、`TDSettingView`、`TDHandAdjustVCV2`、`AJAtViewController` |
| **官方 3D 核心引擎 SDK** | `Frameworks/S3dapi.framework`（14.05 MB，零第三方动态库依赖） | 全部裸眼 3D 光学交织模板生成、Metal 合成、TFLite 2D→3D 深度推理、前置摄像头人眼追踪、镜面自动校准（内置 OpenCV + TFLite） |
| **Metal 着色器库** | `v3dstar.metallib`（195 KB，43 个 Shader）、`default.metallib`（47 KB，10 个 Shader） | 裸眼 3D 模板计算、像素交织、YUV/RGB 转换、2D→3D 视差合成、VR180/360 |
| **AI 深度模型** | `fdsr.tflite`（229 KB）、`flwa.tflite`（2.50 MB）、`model.bmd`（66.34 MB） | 实时 2D→3D 深度估计神经网络模型（由 `DepthInput` 加载） |
| **校准与 UI 资源包** | `TDBundle.bundle/` + 根目录校准图（`adjust00..08`、`preview1.png`、`newredblue.png`） | 手动校准条纹底图（`adjust08.png`）、第 3 步 3D 长颈鹿验证图（`preview1.png`）、自动校准盒子示意图（`autoadjust_box.png`） |

```mermaid
flowchart TD
    A["视频/图片源 (AVPlayer / CVPixelBuffer / UIImage)"] --> B["V3DMTKView (MTKView 宿主)"]
    B --> C["MS3DApi (S3dapi.framework 门面类)"]
    C --> D["S3DParam (C++ 光学参数与校准状态)"]
    C --> E["iOSMetal3D -> iOSMetalDraw (Metal 合成管线)"]
    C --> F["VIDetectEyes (前置摄像头人眼追踪)"]
    C --> G["AutomaticCalibration (OpenCV 镜面自动校准)"]
    E --> H["DepthInput (TFLite 2D->3D 深度图)"]
    E --> I["MetalFilter (TB2LR / LR2F / YUV / Scale)"]
    E --> J["v3dstar.metallib (Mould3D 模板 + fragmentShader 交织)"]
    D --> K["Documents/para.json & showpara.json & words.json"]
```

---

## 二、`S3dapi.framework` 全部 12 个原生类详尽拆解

`S3dapi.framework` 共包含 **12 个 Objective-C 类**（及底层 C++ 核心 `S3DParam`、`S3DPhone`、`AutomaticCalibration`、`EyeLocation`）：

### 1. `MS3DApi`（主入口门面，12 个类方法 + 72 个实例方法）

#### (1) 初始化与销毁
| 方法 | 作用与底层实现 |
|---|---|
| `- InitMetal:(id<MTLDevice>)device` | 标准初始化（非调试模式，从 Keychain 读 UUID） |
| `- InitMetalWithUUID:(id<MTLDevice>)device uuid:(NSString *)uuid` | **官方正常播放使用此接口**（`V3DMTKView::createMTKView`）：传入激活 UUID 并初始化 `S3DParam` |
| `- InitMetalWithDebug:(id<MTLDevice>)device uuid:(NSString *)uuid` | **官方手动校准使用此接口**：开启调试参数读写权限并初始化 `S3DParam` |
| `- initS3DParam:(BOOL)isDebug` | 读取 `CFBundleIdentifier`、设备型号（`S3DUtil getDeviceName`）、UUID（`getKeyChainUUID`）、配置路径（`S3DUtil getConfigPath`），加载 `words.json` / `para.json` / `showpara.json`。**注意：内部校验 `CFBundleIdentifier`，非 `com.vstar3d.ddd` 需在当前线程临时伪装 Bundle ID。** |
| `- shutDown` | 释放 `iOSMetal3D`、`VIDetectEyes`、`S3DParam` 资源 |

#### (2) 核心 3D 渲染管线接口
| 方法 | 参数含义与反编译确认的隐藏规则 |
|---|---|
| `- SetTextureMixParam:(int)flipX texturewidth:(int)texW textureHeight:(int)texH outTextureType:(int)outType displaywidth:(int)dispW displayHeight:(int)dispH outscaleType:(int)scaleType orientation:(int)ori colorPixelFormat:(MTLPixelFormat)fmt` | **极其关键的 6 个硬性契约（反编译 `V3DMTKView` + `iOSMetal3D` 逐行验证）**：<br>1. `flipX`：固定传 **`1`**。<br>2. `texturewidth / textureHeight`：**官方传的是 `mtkView.drawableSize` 的物理像素宽高**（在 `drawableSizeWillChange:` 中更新），不是输入视频帧分辨率！<br>3. `outTextureType`：**`0` = 3D 输出**（内部调 `SetOutputType(2)` 触发 `Draw3DTemplate`），**`1` = 2D 原画直通**（内部调 `SetOutputType(1)`）。<br>4. `displaywidth / displayHeight`：**官方永远传 `MAX(nativeW, nativeH)` 和 `MIN(nativeW, nativeH)`（例如 iPhone 16e 永远是 `2532, 1170`），无论横屏还是竖屏都不交换！**<br>5. `outscaleType`：`0` = 满屏（`SetDisplayMode(0)`），`1` = 标准/适应（`SetDisplayMode(2)`），`2` = 3D 全宽（`SetDisplayMode(3)`）。<br>6. `orientation`：**`0` = 横屏**（内部 `SetOriention(3)`），**`1` = 竖屏**（内部 `SetOriention(1)`），同时同步更新 `VIDetectEyes setOriention:`。<br>7. **隐藏陷阱（已验证 `0xc91a8`）**：`iOSMetal3D::setTextureData:` 开头检查 `if (self->_drawable != nil) return;`，因此如果在调用 `SetTextureMixParam` 前 `_drawable` 没被清为 `nil`，SDK 会静默跳过 `screenW/H` 更新！ |
| `- setDrawable:(id<CAMetalDrawable>)drawable renderPassDescriptor:(MTLRenderPassDescriptor *)rpd` | 绑定当前帧的渲染目标。**最佳实践**：渲染完立即再调一次 `setDrawable:nil renderPassDescriptor:nil`，既避免占住 CoreAnimation 的 3-Drawable 池，又保证后续 `SetTextureMixParam` 100% 生效。 |
| `- RenderByTextureId:(id<MTLTexture>)tex inTextureType:(int)inType viewX:(int)x viewY:(int)y viewW:(int)w viewH:(int)h` | 执行本帧渲染：<br>- `inTextureType = 0` → `SetInputType(1)` 并调用 **`CaleDepth:`（TFLite 2D→3D 深度推理）**<br>- `inTextureType = 1` → `SetInputType(2)`（**3D 左右 SBS**）<br>- `inTextureType = 2` → `SetInputType(3)`（**3D 上下 TB**）<br>- `viewX/Y/W/H`：渲染视图在根窗口坐标系的物理像素矩形 `floor(val * nativeScale + 0.5)`。 |
| `- RenderByTextureIds:inTextureType:RtextureID:viewX:viewY:viewW:viewH:` | 双纹理（独立左眼/右眼纹理）渲染接口（游戏双目渲染可直接调用）。 |
| `- setPlusMode:(BOOL)enabled` / `- getPlusMode` | 3D 效果增强模式开关（`S3DParam::SetPlusMode`）。 |
| `- swipeGesture:(float)ratioX ratioY:(float)ratioY fov:(float)fov` | VR 180°/360° 视角拖拽。 |

#### (3) 人眼追踪接口
| 方法 | 作用 |
|---|---|
| `- SetEyesStatusCallback:(void (^)(int status))cb` | 回调观看距离（单位 `mm`；`<= 0` 表示未检测到人脸/眼睛，正常约 `250~500 mm`）。 |
| `- openDetectEyes` / `- openDebugDetectEyes:(UIImageView *)preview` | 启动 `VIDetectEyes` 前置摄像头实时追踪人眼坐标，动态修正交织相位，防止串扰重影。 |
| `- closeDetectEyes` | 停止前置摄像头追踪。 |
| `- setCameraEyesPosition:leftY:rightX:rightY:adjustMode:` | 外部输入人眼坐标接口（`MLEyeUtil` 可替代内置摄像头追踪）。 |

#### (4) 手动校准 V2 接口（对应 `TDHandAdjustVCV2` + `TDHandAdjust2ViewV2`）
| 方法 | 作用 |
|---|---|
| `- handAdjust:(int)mode` | `mode = 1`：重置并进入第 1 步（调倾角 `Rotate`）；`mode = 2`：进入第 2 步（调光栅节距 `CotFix`）；`mode = 0`：退出校准条纹模式，恢复正常 3D 显示（用于第 3 步长颈鹿图和正常播放）。 |
| `- setHandADImagePath:(NSString *)path mtkDevice:(id<MTLDevice>)device` | **关键**：传入 `TDBundle.bundle/adjust08.png` 路径，`S3DParam::getADJustImageData` 内部生成 `3840×1080 RGBA8Unorm` 官方条纹方框纹理供第 1、2 步使用。 |
| `- getUserRotate` / `- getUserRotateStep` / `- setUserRotate:(double)val` | 第 1 步倾角参数：滑杆范围 `[-150, +150]`，公式 `initRotate + rate * step * 3.0`。 |
| `- getHandADCotFix` / `- setHandADCotFix:(double)val` | 第 2 步节距微调：公式 `rate * getHandADCotFix`（`getHandADCotFix` 返回固定步长常量）。 |
| `- getUserMove` / `- setUserMove:(double)val` | 第 3 步相位偏移（看 `preview1.png` 3D 长颈鹿清晰无重影）：公式 `initMove + rate * 0.03`。 |
| `- handADSave` / `- setSave` / `- setReset` | 将校准参数持久化写入 `showpara.json` / `para.json`。 |

#### (5) 自动校准接口（对应 `TDAutoAdjustVC` + `AJAtViewController`）
| 方法 | 作用与隐藏契约 |
|---|---|
| `- AutoAdjustInit:(UIView *)containerView` | 内部调用 `initS3DParam:YES`、`setMainView:containerView`（在 `containerView` 中挂入 `iOSMetalView` 绘制镜面校准色块），并创建 `AutomaticCalibration` C++ 实例。<br>**隐藏崩溃陷阱（`0xccda0`）**：`iOSMetalView::drawRect:` 调用了 `[[UIApplication.sharedApplication delegate] window]`，SwiftUI 应用必须动态补齐 `AppDelegate.window`！ |
| `- AutoAdjustProcess:(UIImage *)image` | 通过 `UIImageToMat` 转为 `cv::Mat` 送入 `AutomaticCalibration::AutoAdjustProcess`。<br>**返回码（反编译 `AJAtViewController` `0x10004d9d0`）**：<br>- `0`：识别中，继续送帧<br>- **`7`**：粗识别完成，调用方必须切换摄像头为 **`640×480` VGA**（`startVga`）进行精校<br>- **`10`**：自动校准成功！保存参数并结束<br>- `< 0`：失败<br>**隐藏崩溃陷阱**：`func_ImGCanny_find` 中的 `cv::Canny` 在极端帧上可能抛出 C++ `cv::Exception`，必须用 `try / catch` 保护！ |

#### (6) 跨 App 参数同步与持久化类方法
| 方法 | 作用 |
|---|---|
| `+ checkADJustData` | 检查本地 `showpara.json` 校准数据是否有效 |
| `+ getParams` | 导出当前设备的加密校准参数字符串（供 3D饭 回传给其他 App） |
| `+ flushParams:(NSString *)params` | 解析外部传入的校准参数字符串并写入本地 `showpara.json` / Keychain UUID（返回 `> 0` 成功） |
| `+ getUUID` / `+ getVer` | 读取设备激活 UUID / SDK 版本号 |

### 2. `S3dapi.framework` 其余 11 个内部类一览
- **`iOSMetal3D`**：持有 `iOSMetalDraw`、`_outTexture`、`_depthTexture`（`MTLPixelFormatDepth32Float_Stencil8 = 0x104`）、`screenW/screenH`、`_drawable`。
- **`iOSMetalDraw`**：Metal 渲染核心（71 个 ivar），`loadAssets` 从 `v3dstar.metallib` 加载机型对应的 `Mould3D*` 模板 Compute Shader 和 `fragmentShader*` 交织 Fragment Shader；`Draw3DTemplate` 生成 `MAX(W,H) × MIN(W,H)` 物理子像素光栅模板纹理；`draw:y:width:height:ScreenWidth:ScreenHeight:Drawable:renderPassDescriptor:` 执行完整多 Pass 合成。
- **`iOSMetalView`**：`MTKView` 子类，用于 `AutoAdjustInit:` 渲染镜面自动校准色块。
- **`MetalFilter`**：Metal Compute 滤镜封装（`FilterTB2LR`、`FilterLR2F`、`Filter2Dto3D`、`YuvToRgb`、`RGBToTM`、`rotate90`、`FilterScale` 等）。
- **`DepthInput` + `TFLBufferConvert`**：封装 `TfLiteInterpreter` + Metal GPU Delegate，加载 `fdsr.tflite` / `flwa.tflite` / `model.bmd`，内置帧差跳帧检测（`shouldSkipDepthCalculation:`）以降低 2D→3D 推理负载。
- **`VIDetectEyes`**：管理前置 `AVCaptureSession` + 眼部定位 C++ 算法 `EyeLocation`，实时更新 `S3DParam` 观看距离与水平偏移。
- **`VRInput`** / **`GlbRender`**：VR 180°/360° 球面投影 & `.glb` 3D 模型渲染。
- **`S3DUtil`** / **`KeyChainTool`**：提供 `+getConfigPath`（默认 `Documents/`，移植时需 swizzle 到共享配置目录）、`+getDeviceName`、`+isSupportDevice`、Keychain 读写。

---

## 三、`v3dstar.metallib`（43 个）与 `default.metallib`（10 个）着色器功能分类

| 类别 | Shader 函数名 | 功能 |
|---|---|---|
| **光学光栅模板生成 (`Draw3DTemplate`)** | `Mould3D`、`Mould3DBGR`、`Mould3DLBRB`、`Mould3DLED`、`Mould3DLEDBGR`、`Mould3DLEDLine`、`Mould3DLEDNEW`、`Mould3DLEDNEW202502`、`Mould3DLine`、`Mould3DRGBX`、`Mould3Dtriangle`、`Mould3Dtriangle90`、`Mould3Dtriangle901`、`oMould3D`、`oMould3Dtriangle90` | 根据当前 iPhone 屏幕像素排列（如 iPhone 16e OLED 钻石排列对应 `Mould3DLEDNEW202502` 等）和 `LcdCot/ShowD/UserMove` 计算每个 RGB 子像素的左右眼权重模板 |
| **裸眼 3D 最终交织渲染** | `vertexShader`、`vertex2dShader`、`fragmentShader`、`fragmentShaderAled`、`fragmentShaderLedLine`、`fragmentShaderint`、`fragmentoutShader`、`fImgShader`、`fRightShader` | 将左右眼纹理按模板纹理交织混合输出至屏幕 Drawable |
| **2D→3D 深度视差合成** | `DepthInput`、`Depth0`、`Depth2Right`、`Depth2Rightnot`、`Filter2Dto3D` | 预处理输入图给 TFLite、根据深度图生成右眼视差图并合成为左右 3D |
| **片源格式与色彩转换** | `FilterTB2LR`、`FilterLR2F`、`Filter3DtoLR`、`Filter3DtoLeft`、`FilterLR2Fill`、`FilterLR2Filldot`、`FilterLR2Fillnot`、`FilterScale`、`YuvToRgb`、`YuvToTM`、`RGBToTM`、`rotate90` | 上下转左右、双目合并、裁剪/满屏缩放、YUV→RGB |
| **VR 与旧版校准** | `VRvertexShader`、`VRfragmentShader`；`default.metallib` 中的 `calibration*` / `displayTexture` / `mapTexture` | 全景投影与旧版校准视图 |

---

## 四、`Runner` 原生播放与校准核心流程（逐类解析）

### 1. `V3DMTKView` — 官方标准 3D 渲染视图（最核心参考模板！）
1. **`initWithFrame:withIsManualCalibration:`**：
   - 保存 `isManualCalibration`、`m_frame`，初始化 `mOutTextureType = 0`（3D）、`mOutscaleType = 0`（标准）、`mOrientation = 0`（横屏）、`mInTextureType = 1`（左右）。
2. **`createMTKView`**：
   - 创建内部 `MTKView`，设 `delegate = self`，`device = MTLCreateSystemDefaultDevice()`，**`depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8`（`0x104`）**！
   - 实例化 `MS3DApi`：若 `isManualCalibration == YES` 调 `InitMetalWithDebug:uuid:`，否则调 `InitMetalWithUUID:uuid:`；随后调 `openDetectEyes`。
   - **计算固定物理屏尺寸**：`mScreenWidth = MAX(nativeBounds.w, nativeBounds.h)`，`mScreenHeight = MIN(nativeBounds.w, nativeBounds.h)`（永远为长边×短边！）。
   - 调 `updateS3DParams`。
3. **`setupVideo:(CVPixelBufferRef)`**（由 `TDCusAVPlayer` 的 `AVPlayerItemVideoOutput` 喂帧）：
   - 按 `CVPixelBuffer` 宽高复用或新建 `MTLPixelFormatBGRA8Unorm`（`80`）纹理（`MTLTextureUsageShaderRead`），调用 `replaceRegion:mipmapLevel:withBytes:bytesPerRow:` 拷贝像素。
4. **`mtkView:drawableSizeWillChange:(CGSize)`**：
   - 更新 `mTextureWidth = size.width`、`mTextureHeight = size.height`，调用 `updateS3DParams`。
5. **`drawInMTKView:(MTKView *)`**：
   - `[s3dapi setDrawable:view.currentDrawable renderPassDescriptor:view.currentRenderPassDescriptor]`
   - 将 `self.bounds` 转换到根窗口坐标乘以 `nativeScale` 并 `floor(v + 0.5)`，得到 `(viewX, viewY, viewW, viewH)`
   - `[s3dapi RenderByTextureId:_texture inTextureType:mInTextureType viewX:viewX viewY:viewY viewW:viewW viewH:viewH]`

### 2. `TDS3DApiManager` & `TDSettingView` — 播放控制映射
| UI 控制项 | `TDS3DApiManager` 方法 | `V3DMTKView` / `MS3DApi` 映射 |
|---|---|---|
| 显示模式（3D / 2D） | `setDisplayFormat:` | `setS3DOutTextureType:`（`0` = 3D，`1` = 2D） |
| 片源格式（2D / 3D左右 / 3D上下） | `setSourceFormat:` | `setS3DInTextureType:`（`0` = 2D AI，`1` = 左右，`2` = 上下） |
| 画面比例（满屏 / 标准 / 3D 全宽） | `setDisplayScale:` | `setS3DOutscaleType:`（`0` = 满屏，`1` = 标准，`2` = 3D 全宽） |
| 屏幕方向（横屏 / 竖屏） | `setOrientation:` | `setS3DOrientation:`（`0` = 横屏，`1` = 竖屏） |
| 人眼跟踪 | `setTraceEye:` | `openDetectEyes` / `closeDetectEyes` + `SetEyesStatusCallback:` |
| 3D 效果增强模式 | `setPlusMode:` | `[s3dapi setPlusMode:]` |

### 3. `TDHandAdjustVCV2` & `TDHandAdjust2ViewV2` — 手动校准 V2
- 强制横屏 `orientation = 0`，`V3DMTKView` 以 `isManualCalibration = YES` 初始化，滑杆范围 `[-150, +150]`，微调按钮步长 `±1`。
- **第 1 步**：`handAdjust:1` + `setHandADImagePath:adjust08.png` + 水平绿线 → `setUserRotate: initRotate + rate * getUserRotateStep * 3.0`。
- **第 2 步**：`handAdjust:2` + `setHandADImagePath:adjust08.png` + 双垂直绿线 → `setHandADCotFix: rate * getHandADCotFix`。
- **第 3 步**：`handAdjust:0` + 加载 `TDBundle.bundle/preview1.png`（3D 左右长颈鹿） + 隐藏绿线 → `setUserMove: initMove + rate * 0.03`。
- **保存**：调用 `setSave`（并可调用 `handADSave`），发送 `AdjustSucceedNotification`。

### 4. `TDAutoAdjustVC` & `AJAtViewController` — 镜面自动校准
- 强制横屏，屏幕亮度调至 `1.0`，禁止自动锁屏。
- 调 `AutoAdjustInit:self.view`（挂载 `iOSMetalView`）+ `SetTextureMixParam:`。
- 前置摄像头配置手动曝光 `CMTimeMake(30, 1000)` + `activeFormat.minISO` 防止镜面反射过曝；每第 5 帧经 `CGBitmapContextCreate` 转 `UIImage` 送入 `AutoAdjustProcess:`。
- 返回 `7` 切换至 `AVCaptureSessionPreset640x480`（VGA 精校）；返回 `10` 保存成功。

### 5. `TDPlayerModule` — 跨 App 同步协议（`tdconnect://`）
- 唤起官方 3D饭：`tdconnect://getConfig?appid=3dconnect&ver=2.0&backurl=<scheme>&appname=<name>`（或无 `ver` 版本）。
- 3D饭 读取本地校准参数（`+[MS3DApi getParams]`）后跳回 `<scheme>://...?data=<加密参数>`。
- 宿主 App 在 `openURL` / `scene:openURLContexts:` 收到后调用 `+[MS3DApi flushParams:data]` 即完成免重校同步。

---

## 五、基于本规格书的独立原型验证 App（`Live3DPrototype`）设计

为了在**完全排除第三方 App Hook 干扰**的纯净环境中 100% 验证以上移植层，我们构建独立 iOS 原型 App `Live3DPrototype.ipa`（可直接导入 LiveContainer 运行）：

1. **纯净 1:1 `L3DProtoMTKView`**：逐行复刻官方 `V3DMTKView`（含 `Depth32Float_Stencil8`、`MAX/MIN` 固定 `mScreenWidth/Height`、`drawableSize` 驱动 `mTextureWidth/Height`、`setDrawable:nil` 释放修复）。
2. **内置播放器 & 媒体源**：
   - 开箱即用的内置测试源（`preview1.png` 3D 长颈鹿、`adjust03.jpg` 3D 蝴蝶、`adjust02.jpg` 3D 泼墨、以及实时动态 2D 动画源测试 2D→3D AI）；
   - 支持从系统相册 / 文件 App 选取任意本地视频（`AVPlayer` + `AVPlayerItemVideoOutput` 直连 `setupVideo:`）或图片进行 3D 播放。
3. **完整官方控制条**：2D/3D 显示切换、2D/左右/上下片源切换、标准/满屏/全宽比例、人眼追踪开关 + 实时毫米距离、3D 增强模式、手动校准 V2、自动校准、3D饭参数同步、实时 FPS 与底层参数诊断条。

待原型 App 在你的 iPhone 16e 上通过全部验证后，再将这份经过 100% 实机验证的 `V3DMTKView / S3DApi` 核心无缝封装回第三方 App 注入模块 `Live3D.dylib`。
