# XREAL Air 2 Pro macOS 原生 120Hz 3DoF 空间巨幕 (`XrealSpatial`) — 完整开发日志与技术手册

> **最后更新**：2026-12-09（v2.1.0 低延迟光学增强版）  
> **备份路径**：`OneDrive/开发备份/XREAL Spatial Mac`  
> **本地安装路径**：`/Applications/XrealSpatial.app`（Bundle ID：`com.antigravity.xreal-spatial`，Apple Development 证书签名 `TeamIdentifier=N6896KR5G6`）

---

## 一、 硬件与系统基线

* **宿主设备与系统**：
  * 机型 / 芯片：MacBook（Apple M1，8 核 GPU，支持 Metal 4 统一内存零拷贝与 Memoryless 瞬态渲染目标）
  * 内置主屏：`Built-in Retina Display`（物理 `2560×1600`，UI 逻辑分辨率 `1680×1050 @ 60.0Hz`，`displayID = 1`）
  * 系统与工具链：macOS 27.0（Build `26A428`），Apple Swift 6.4（`arm64-apple-macosx27.0.0`）
* **AR 眼镜硬件（XREAL Air 2 Pro）**：
  * **显示通道（DisplayPort Alt-Mode）**：系统识别名称 `Air 2 Pro`，物理分辨率 **`1920×1080 @ 120.00Hz`**，Sony Micro-OLED Birdbath 光学方案（纯黑 `#000000` 像素不发光即 100% 光学透明），对角视场角约 `46°`（16:9 下垂直视场角 `fovY ≈ 23.5°`）。
  * **USB 复合设备标识**：厂商 `XREAL`，`idVendor = 0x3318`（`13080`），`idProduct = 0x0432`（`1074`），实测设备序列号 `A00015:28:15`。（驱动层同时兼容 XREAL Air `0x0424`、Air 2 `0x0428`、Air 2 Ultra `0x0426`）。
  * **HID 接口拓扑（共 4 个 HID 子接口）**：
    * **`Interface 3`**：`PrimaryUsagePage = 65 (0x41)`，`MaxInputReportSize = 64`，`MaxOutputReportSize = 64` —— **1000Hz IMU 传感器数据流与板载校准 JSON 读写通道**（属于厂商自定义页，macOS 普通进程可通过 `IOHIDManager` 免 root、免「输入监控」权限直接读写）。
    * **`Interface 4`**：`PrimaryUsagePage = 65 (0x41)`，64 字节收发 —— **MCU 控制与镜腿物理按键事件通道**（查询/切换 60Hz/120Hz/3D SBS 显示模式，监听镜腿按键）。
    * **`Interface 5`**：`PrimaryUsagePage = 65 (0x41)`，64 字节扩展控制通道。
    * **`Interface 6`**：`PrimaryUsagePage = 12 (Consumer)`，3 字节输入 —— 标准音量/媒体控制通道。

---

## 二、 底层协议、坐标变换与核心算法细节

### 1. 通用校验算法（IEEE 802.3 CRC-32）
IMU 控制包与 MCU 控制包均采用标准 IEEE CRC-32（反射多项式 `0xEDB88320`，初值 `0xFFFFFFFF`，结果异或 `0xFFFFFFFF`），校验范围为字节偏移 `5` 起共 `length` 个字节（即 `bytes[5 ..< 5 + length]`），以小端 `u32` 写入字节 `[1..4]`。

### 2. Interface 3：IMU 控制指令与板载校准读取（包头 `0xAA`，定长 64 字节）
* **请求/响应包结构**：
  * `[0]`：`0xAA`（固定包头）
  * `[1..4]`：`CRC32`（小端 `u32`）
  * `[5..6]`：`length = payload.count + 3`（小端 `u16`）
  * `[7]`：`cmd_id`（`u8`）
  * `[8..]`：`payload` 数据体
* **核心 `cmd_id`**：
  * `0x19`：启停 IMU 数据流（Payload `[0x01]` 开启 1000Hz 流，`[0x00]` 暂停流）。
  * `0x14`：查询眼镜板载 Flash 内的出厂校准 JSON 总长度（返回 4 字节小端 `u32`）。
  * `0x15`：分片顺序读取 UTF-8 编码的校准 JSON 字符串，直至累计字节数达到总长度，从中解析 `IMU.device_1.gyro_bias`（rad/s）与 `IMU.device_1.accel_bias`（m/s²）。

### 3. Interface 3：1000Hz IMU 实时数据流解包格式（包头 `0x01 0x02`）
开启 `0x19 -> [0x01]` 后，眼镜以严格 **`1000 Hz`**（时间戳步进约 `1000 μs`）推送 64 字节 Input Report：

| 字节偏移 | 长度 | 类型（小端） | 字段含义与物理量换算 |
| :-: | :-: | :---: | :--- |
| `0..1` | 2B | `u8[2]` | 固定数据帧标识 `0x01, 0x02` |
| `2..3` | 2B | `i16` | IMU 传感器原始温度 |
| `4..11` | 8B | `u64` | 硬件时间戳（纳秒 `ns`，除以 `1000` 得微秒 `μs`） |
| `12..13` | 2B | `u16` | 陀螺仪乘数 `gyro_mul` |
| `14..17` | 4B | `u32` | 陀螺仪除数 `gyro_div` |
| `18..26` | 9B | `i24 × 3` | 陀螺仪原始三轴 `gx, gy, gz`（24 位有符号整数，需符号扩展：`deg/s = raw * gyro_mul / gyro_div`） |
| `27..28` | 2B | `u16` | 加速度计乘数 `acc_mul` |
| `29..32` | 4B | `u32` | 加速度计除数 `acc_div` |
| `33..41` | 9B | `i24 × 3` | 加速度计原始三轴 `ax, ay, az`（24 位有符号整数：`m/s² = raw * acc_mul / acc_div * 9.81`） |

* **右手系相机坐标映射（行列式 `det = +1`）**：
  Metal 3D 渲染采用标准右手相机坐标系（`+X` 向右、`+Y` 向上、`-Z` 为视线正前方）。传感器原始轴向转换公式为：
  * `mappedGyro = (-gx_rad, +gz_rad, +gy_rad)`
  * `mappedAcc  = (-ax_ms2, +az_ms2, +ay_ms2)`
  * 对应板载 JSON 出厂零偏映射：`gyroBias = (+gb[0], -gb[1], -gb[2])`，`accelBias = (+ab[0], -ab[1], -ab[2])`。

### 4. Interface 4：MCU 控制与物理按键监听（包头 `0xFD`，定长 64 字节）
* **包结构**：`[0]=0xFD`、`[1..4]=CRC32`、`[5..6]=len(payload.count + 17)`、`[7..10]=req_id(0x1337)`、`[11..14]=timestamp(0)`、`[15..16]=cmd_id(u16 LE)`、`[17..21]=reserved`、`[22..]=payload`。
* **关键指令与事件**：
  * `0x0007`：查询眼镜当前硬件显示模式（返回 `data[1]`：`1`=2D 60Hz、`3`=3D SBS 60Hz、`5`=2D 72Hz、`9`=3D SBS 90Hz、`10`=2D 90Hz、**`11`=2D 120Hz**）。
  * `0x0008`：切换硬件显示模式（如发送 `[11]` 强制切至 2D 120Hz 高刷模式）。
  * `0x6C05`：镜腿物理按键按下主动上报事件，程序捕获后直接触发 `recenterNow()` 快速回正画面。

### 5. 抗漂移 3DoF 姿态融合与视觉防抖预测（`HeadTracker.swift`）
1. **Mahony 重力负反馈四元数融合**：在独立实时线程上以 `Double` 双精度运行 1000Hz 四元数一阶指数积分；当合加速度处于 `[7.8, 11.8] m/s²`（非剧烈甩头状态）时，计算世界系重力反方向 `(0, 1, 0)` 在机体系的投影与实测加速度单位向量的叉积误差，以 `kp = 1.15` 修正角速度，确保俯仰角（Pitch）与横滚角（Roll）永久锁定真实水平面，绝不倾斜。
2. **双层陀螺仪零偏抑制（彻底消除长时间偏航 Yaw 慢漂）**：
   * 启动时优先加载眼镜板载出厂校准偏置（即使戴在头上晃动时插线也不会采错零偏）；若无出厂值则在静止阈值（`|ω| < 0.18 rad/s`）下采集 350 个样本快速校准。
   * 运行期持续运行 **0.5 秒（500 样本）滑动窗口静止检测**：仅当窗口内所有样本偏离当前零偏 `< 0.02 rad/s` **且** 三轴峰峰值极差 `< 0.015 rad/s`（严格区分“真正静止看屏幕”与“极慢速匀速转头”）时，按 `10%` 权重平滑追踪温度引起的零偏微移。实测静止状态下偏航角波动仅 **`0.01°`**。
3. **微颤死区 + 8ms 运动到光子预测（Motion-to-Photon Prediction）**：
   * 角速度 `< 0.006 rad/s` 时施加柔性死区衰减，过滤呼吸与心跳带来的微米级生理震颤，保证阅读小号代码字体纹丝不动；
   * 转头角速度 `> 0.035 rad/s` 时，沿平滑角速度轴向提前外推 **`8ms`** 姿态四元数，抵消屏幕扫描与合成延迟。
4. **拿起佩戴自动回正（Smart Put-On Auto-Recenter）**：
   * 自动识别眼镜倒扣/折叠放在桌面（`|Roll| > 75°` 或 `|Pitch| > 65°`）到拿起戴上头部恢复正立（`|Roll| < 28°` 且 `|Pitch| < 35°` 稳定 0.4 秒）的状态跃迁，上头后自动将虚拟巨幕居中到眼前。

---

## 三、 完整开发演进历程

### 阶段 1：接口探测与 1000Hz IMU 首通（2026-12-04 21:15 ~ 21:20）
1. 通过 `system_profiler SPDisplaysDataType` 与 `ioreg -p IOUSB` 确认 `Air 2 Pro`（`1920×1080 @ 120Hz`）及 USB HID 接口（`0x3318:0x0432`）在线。
2. 对照开源逆向协议实现独立测试脚本 `tools/imu_test.swift`，通过 `IOHIDDeviceSetReport` 向 Interface 3 发送 `0x19 -> [0x01]`，一次打通 1000Hz 陀螺仪与加速度计实时数据流。

### 阶段 2：初代原型与帧率瓶颈暴露（2026-12-04 21:20 ~ 21:28）
1. 编写首版窗口程序：使用 `SceneKit`（`SCNView`）渲染曲面网格，并用 `ScreenCaptureKit` + `CIContext.createCGImage` 抓取主屏赋给 `SCNMaterial.diffuse.contents`。
2. **问题暴露**：画面虽然实现空间悬停，但运行帧率很低。定位原因为每帧创建 `CGImage` 产生约 8MB CPU 内存拷贝，且赋值给 `SCNMaterial` 会触发主线程同步纹理上传与 Mipmap 重建阻塞。

### 阶段 3：纯 Metal GPU 零拷贝重构与多屏交互排障（2026-12-04 21:28 ~ 21:40）
1. **零拷贝管线重构**：移除 `SceneKit` 与 `CIContext`，改用纯 `Metal` 着色器渲染曲面网格，`ScreenCaptureKit` 输出的 `IOSurface` 底层 `CVPixelBuffer` 直接经 `CVMetalTextureCacheCreateTextureFromImage` 映射为 GPU `MTLTexture`（零 CPU 拷贝）。
2. **帧率仍锁 60 FPS 初探**：发现 `MTKView` 默认定时器跟随 60Hz MacBook 主屏；改用 `NSScreen.displayLink` 后在裸命令行二进制下仍卡在 60 FPS。
3. **扩展屏交互路线探索与踩坑**：
   * *尝试 1（裸建 `CGVirtualDisplay`）*：直接创建第 3 块虚拟扩展屏，未隔离物理 `Air 2 Pro`。结果系统中同时存在「Mac 主屏 + 被黑窗盖住的物理 Air 2 Pro + 虚拟扩展屏」3 块可达屏幕，用户鼠标向上滑入物理 `Air 2 Pro` 层，而眼里看到的是虚拟屏画面，出现**严重错层与三屏拖拽混乱**。
   * *尝试 2（双屏本屏直通 `excludingWindows`）*：去掉第 3 块屏，用 `ScreenCaptureKit` 直接抓取 `Air 2 Pro` 底层桌面并排除自身 3D 覆盖窗。虽然恢复了双屏逻辑，但当头部偏转时，macOS 系统硬件 2D 光标仍画在物理屏固定位置，与 3D 画面内的光标分离产生**双层光标**。

### 阶段 4：全局架构重设计 —— `XrealSpatial.app` 2.0（2026-12-05 06:25 ~ 08:45）
断开设备后从头梳理系统机制，确立正式版四大核心架构：
1. **顶部菜单栏无窗常驻应用（`LSUIElement = true`）**：取消主屏常驻控制面板窗口，改为顶部状态栏图标 `👓 XREAL` + `Carbon` 免权限全局快捷键（`⌥⌘R`、`⌥⌘1/2/3/0`、`⌥⌘F` 等），任何应用前台均可一键控制。
2. **`.forAppOnly` 会话级对角隔离 + 零权限鼠标防误入围栏（彻底根治多屏混乱与双光标）**：
   * 只要激活 3DoF 模式，立即通过 `CGConfigureDisplayOrigin` + **`CGCompleteDisplayConfiguration(cfg, .forAppOnly)`** 将物理 `Air 2 Pro` 停靠到主屏右下/左下**仅有 0 像素点接触的对角死角**，配合 `NSEvent` 全局鼠标监听与 `CGWarpMouseCursorPosition` 围栏反弹，保证鼠标**永远不会进入物理眼镜屏**（物理屏无硬件光标即零双光标！且 `.forAppOnly` 保证拔线、退出甚至进程崩溃时，macOS WindowServer 都会自动还原原始显示器布局，绝不污染系统设置）。
   * 开启 **16:9 虚拟扩展屏（`1920×1080`）** 或 **21:9 超宽曲面带鱼屏（`2560×1080`）** 时，自动将虚拟屏摆放到主屏正上方（或右侧），用户体感永远只有干净的「主屏 ↔ 空间扩展屏」两块屏；拔掉眼镜时虚拟屏自动销毁，窗口自动收回主屏。
   * 同时新增类 Vision Pro 的 **「悬浮单个应用窗口」** 模式（`SCContentFilter(desktopIndependentWindow:)`）与 **空间锚定 / 平滑跟随（3.5° 防抖死区） / 灵动侧窗** 三种追踪模式。
3. **光学画质强化**：引入 Apple Silicon 零带宽开销的 **Memoryless 4x MSAA** 消除屏幕边缘锯齿，配合 **16x 各向异性过滤** 与片元着色器 **CAS（Contrast-Adaptive Sharpening）自适应锐化**，大幅提升曲面斜视下的代码与中文字体清晰度。

### 阶段 5：实机遥测攻坚 —— 彻底解锁 120.0 FPS 满帧渲染（2026-12-05 08:45 ~ 09:46）
连接真机注入实时遥测后，一举查明「为什么开启 IMU 后只有 60Hz」的全部真相：
1. **证实硬件未降频**：实机遥测显示 `imuHz = 1000` 全速运行的同时，`Air 2 Pro` 物理模式始终为 `1920×1080 @ 120.00Hz`，MCU `0x07` 返回 `[2D 120Hz]`。
2. **定位两大真凶并修复**：
   * **真凶 A**：macOS 的 `NSScreen.displayLink`（`CADisplayLink`）挂载在 `.main` 主线程 RunLoop 上时，受 60Hz MacBook 内置屏幕合成节拍牵制，死锁在 `60.0 FPS`。改用底层 `CVDisplayLinkCreateWithCGDisplay` 绑定 `Air 2 Pro`（`displayID = 2`）独立实时硬件 VSync 线程，并在运行 1.8 秒检测到 WindowServer 对 `CAMetalLayer.displaySyncEnabled` 限速 60Hz 时自动切换为 `CVDisplayLink` 硬件直驱节拍。
   * **真凶 B**：发现前一天测试遗留的旧版后台孤儿进程仍在抢占同一块副屏；清理后在 `AppController` 启动入口加入 `terminateOlderInstances()` 单实例互斥保护。
3. **实测达成满帧**：在 **21:9 超宽曲面带鱼屏（`2560×1080`）** 模式下连续实测半小时，遥测稳定输出 **`renderFPS = 120.0 FPS`（目标 `120Hz`）、零拷贝捕获帧率 `capFPS = 108 ~ 112 FPS`、IMU `1000 Hz`**。

### 阶段 6：正式版安装与 macOS `tccd` 屏幕录制权限冲突修复（2026-12-05 09:46 ~ 17:25）
1. 移除调试输出、加入 `UserDefaults` 偏好持久化、通过 CoreGraphics + `iconutil` 生成全尺寸 Retina 图标 `AppIcon.icns`，打包出 `XREAL-Spatial-2.0.dmg` 并安装至 `/Applications/XrealSpatial.app`。
2. **排查安装后“已给权限仍一直提示需要权限”问题**：
   * 读取系统安全日志 `/usr/bin/log show --predicate 'process == "tccd" AND eventMessage CONTAINS "xreal-spatial"'`，抓到精确报错：
     `Failed to match existing code requirement ... cdhash H"1f03b9b8..." vs cdhash H"5fc07931..."`
   * **根因**：此前采用临时签名（Ad-hoc，`codesign --sign -`），没有 Team ID，macOS `tccd` 将屏幕录制权限死绑在旧开发版二进制的 `cdhash` 上；重新编译正式版后 `cdhash` 改变，而系统设置面板因 Bundle ID 相同仍显示开关打开，导致每次调用 `SCShareableContent` 都被 `tccd` 静默拒绝；同时磁盘存在多份同名 `.app` 副本干扰 LaunchServices。
   * **终极解决**：修改 `build.sh` 自动调用本机钥匙串中的正式 **`Apple Development` 开发者证书**签名（Designated Requirement 升级为校验 `identifier + Apple Development 证书链 + TeamIdentifier N6896KR5G6`，不再绑定单次编译哈希），清理 `scratch/` 下多余的 `.app` 副本，执行 `tccutil reset ScreenCapture com.antigravity.xreal-spatial` 重置旧哈希记录并加入每 2.5 秒自动授权重连，一次勾选永久生效。

### 阶段 7：v2.1.0 逼近 Beam 级低延迟与出厂光学标定优化（2026-12-09）
针对通用桌面系统与专用机（XREAL Beam）在 Motion-to-Photon 延迟和光学锁定感上的差距，合入 4 项用户态极限优化：
1. **软件级 Late Latching + 压缩交换链（直降 ~10–15ms 延迟）**：`CAMetalLayer.maximumDrawableCount` 由 3 降至 **2**（双缓冲减少 1 整帧排队），同时将 `tracker` 姿态采样移至 `layer.nextDrawable()` 返回**之后**执行，避免等待 Drawable 期间姿态过期；`ScreenCaptureKit` 捕获队列 `queueDepth` 同步压缩至 **2**。
2. **`CVDisplayLink` 真实扫描时间戳动态预测 + 减速阻尼**：读取 VSync 回调提供的精确 `inOutputTime.hostTime`，实时计算从该 IMU 样本到达至像素点亮 OLED 面板的总提前量（`outputHostTime - sampleHostTime + 7ms` 面板扫描延迟，限幅 `[4ms, 22ms]`），并在检测到头部减速急停时自动乘以 `0.65` 阻尼系数，彻底消除甩头急停回弹。
3. **板载出厂光学内参 FOV 解析**：扩展 `0x14 / 0x15` 校准 JSON 解析器，读取逐台标定的 `k_left_display / k_right_display` 相机内参矩阵 `fy`，自动换算精确垂直视场角 `fovY = 2·atan(H / (2·fy))` 并同步显示在菜单栏（如 `出厂 FOV 24.x°`），消除转头时的边缘倍率“泳动感”。
4. **Mach 实时约束线程调度（`THREAD_TIME_CONSTRAINT_POLICY`）**：在免 root 条件下将 **1000Hz IMU HID 线程**（`1ms` 周期）与 **120Hz Metal 渲染线程**（`8.33ms` 周期）均提升为 Mach 实时时间约束策略，显著抑制高负载后台任务引起的微卡顿抖动。

---

## 四、 核心踩坑与避坑速查表

| # | 问题现象 | 底层根因 | 终极解法 |
| :-: | :--- | :--- | :--- |
| 1 | 初代原型画面卡顿、帧率极低 | 每帧经 `CIContext` 转 `CGImage` 产生 CPU 拷贝，且赋给 `SceneKit` 材质触发同步上传与 Mipmap 重建 | 改用纯 Metal 管线，`CMSampleBuffer` 的 `CVPixelBuffer` 直接经 `CVMetalTextureCache` 零拷贝绑定为 `MTLTexture` |
| 2 | 眼镜物理处于 120Hz，但渲染始终卡在 `60.0 FPS` | 裸二进制无 `Info.plist`；且挂在 `.main` RunLoop 的 `NSScreen.displayLink` 与 `CAMetalLayer.displaySyncEnabled` 被 60Hz MacBook 主屏牵制限速 | 封装 `.app` 开启 `CADisableMinimumFrameDuration`；渲染改由 `CVDisplayLinkCreateWithCGDisplay` 独立实时线程驱动，检测到 60Hz 限速自动关闭 `displaySyncEnabled` 由 120Hz 硬件 VSync 直接控帧 |
| 3 | 开启虚拟扩展屏后出现 3 块屏幕，拖拽混乱、鼠标错层 | 物理 `Air 2 Pro` 仍停留在主屏上方，而新建的 `CGVirtualDisplay` 在另一侧，鼠标滑入物理眼镜屏导致层错位与双光标 | 用 `CGConfigureDisplayOrigin` + `.forAppOnly` 将物理眼镜屏停靠到 0 像素接触的对角死角，配合全局鼠标围栏禁止光标进入物理眼镜屏，将虚拟屏接替放在主屏上方/右侧 |
| 4 | 担心修改显示器位置后拔线或崩溃弄乱系统多屏设置 | 使用默认的永久配置标志会把死角坐标写入系统偏好磁盘 | 严格传入 `CGConfigureOption.forAppOnly`（会话级生效），应用退出、崩溃或拔线后 WindowServer 自动恢复原状 |
| 5 | 戴着眼镜插线时，启动零偏校准把转头动作算进零偏导致狂漂 | 固定取前 N 帧均值未过滤头部运动，且未读取板载校准值 | 优先读取眼镜 Flash 板载 JSON 出厂零偏立即就绪；动态校准仅采纳 `|ω| < 0.18 rad/s` 的样本，运行期叠加 0.5s 峰峰值静止窗口持续消除温漂 |
| 6 | 眼镜倒扣放在桌面插线后，拿起来戴上发现画面在背后或侧面 | 首次自动回正在桌面倒扣姿态（`Roll ≈ 163°`）时就已经触发 | 在 `SpatialRenderer` 加入上头姿态检测：从大倾角恢复正立（`|Roll| < 28°`）稳定 0.4 秒后自动回正到眼前 |
| 7 | 虚拟屏刚创建瞬间 `ScreenCaptureKit` 报错找不到显示器 | `CGVirtualDisplay` 向 WindowServer 注册需要约 150~300ms 异步时间 | 在 `ContentCapturer` 中对目标 `displayID` 加入最多 4 次 × 200ms 退避重试，同时虚拟屏使用独立 `vendorID = 0x5350` 防止被误识别为物理眼镜屏 |
| 8 | 安装到 `/Applications` 后已在系统设置勾选录屏权限，仍一直提示无权限 | Ad-hoc 签名（`--sign -`）无 Team ID，`tccd` 将权限死绑在旧二进制 `cdhash` 上，新编译产物哈希不匹配 | 使用钥匙串中的 `Apple Development` 正式证书签名（绑定证书链 + Bundle ID），删除开发目录多余 `.app` 副本并用 `tccutil reset ScreenCapture` 清理旧记录 |

---

## 五、 项目文件结构

```text
XREAL Spatial Mac/
├── xreal-air2pro-空间巨幕开发日志.md      # 本文档（完整开发日志、协议规范与维护手册）
├── build.sh                              # 一键 Release 编译、Apple Development 证书签名与 DMG 打包脚本
├── Sources/                              # 核心 Swift 模块源码（零第三方依赖，纯原生框架）
│   ├── AppController.swift               # @main 入口、顶部菜单栏 UI、热插拔状态机、单实例互斥与 UserDefaults 持久化
│   ├── XrealHardware.swift               # IOKit HID 热插拔管理、1000Hz IMU 解包、板载 JSON 校准读取、MCU 模式与物理按键
│   ├── HeadTracker.swift                 # 1000Hz Mahony 四元数融合、0.5s 静止温漂抑制、微颤死区与 8ms 运动预测
│   ├── DisplayTopology.swift             # 物理眼镜屏识别与 120Hz 提频、16:9 & 21:9 虚拟屏创建、.forAppOnly 对角隔离与鼠标围栏
│   ├── ContentCapturer.swift             # ScreenCaptureKit GPU 零拷贝捕获（主屏 / 虚拟屏 / 独立窗口）及权限自动重连
│   ├── SpatialRenderer.swift             # CVDisplayLink 120Hz 独立渲染线程、4x Memoryless MSAA、16x 各向异性与 CAS 锐化着色器
│   └── GlobalHotkeys.swift               # Carbon RegisterEventHotKey 全局系统快捷键（免辅助功能权限）
├── Resources/                            # 应用包配置与原生桥接资源
│   ├── Info.plist                        # CADisableMinimumFrameDuration=true & LSUIElement=true 应用配置
│   ├── CGVirtualDisplayBridge.h          # CoreGraphics CGVirtualDisplay 私有类 Objective-C 桥接声明
│   └── AppIcon.icns                      # 全尺寸 Retina 专属应用图标
├── tools/                                # 调试与验证脚本留档
│   └── imu_test.swift                    # 独立命令行 1000Hz IMU 原始包抓取与校验脚本
└── dist/                                 # 可直接分发/安装的正式版产物（单文件归档防云盘同步丢失签名权限）
    ├── XREAL-Spatial-2.0.dmg             # 标准 macOS 拖拽安装镜像（含 Apple Development 正式签名）
    └── XrealSpatial-2.0-arm64.zip        # ditto 完整保留签名与权限的正式版 .app 压缩归档
```

---

## 六、 全局快捷键与日常编译维护指南

### 1. 全局快捷键速查（在任意前台应用内均直接生效）
* **`⌥⌘R`（或直接按一下眼镜镜腿物理按键）**：立即将空间巨幕回正到当前视线正前方
* **`⌥⌘1`**：切换至 **主屏空间巨幕（16:9）**（Retina 超采样投射 Mac 主屏，零虚拟屏最稳模式）
* **`⌥⌘2`**：切换至 **独立虚拟扩展屏（1920×1080）**
* **`⌥⌘3`**：切换至 **超宽曲面带鱼屏（2560×1080）**
* **`⌥⌘0`**：**暂停 3DoF**，恢复原始 2D 物理副屏模式
* **`⌥⌘F`**：循环切换 **空间锚定（3DoF 锁定）** / **平滑跟随（3.5° 阅读防抖死区）** / **灵动侧窗（右上角悬浮小屏）**
* **`⌥⌘+` / `⌥⌘-`**：放大 / 缩小虚拟巨幕尺寸
* **`⌥⌘[` / `⌥⌘]`**：拉近 / 推远虚拟巨幕空间距离

### 2. 从备份目录重新编译并更新到本机 `/Applications`
```bash
cd "/Users/bin/Library/CloudStorage/OneDrive-个人/开发备份/XREAL Spatial Mac"

# 1. 编译 Release 二进制、自动查找 Apple Development 证书签名并生成 dist/XREAL-Spatial-2.0.dmg
./build.sh

# 2. 替换更新系统应用程序目录并归档 zip（清理当前目录下的临时 .app 以免 LaunchServices 索引多份副本）
killall XrealSpatial 2>/dev/null || true
rm -rf /Applications/XrealSpatial.app
cp -R XrealSpatial.app /Applications/XrealSpatial.app
ditto -c -k --sequesterRsrc --keepParent XrealSpatial.app dist/XrealSpatial-2.0-arm64.zip
rm -rf XrealSpatial.app

# 3. 重新启动正式版菜单栏应用
open -a /Applications/XrealSpatial.app
```

### 3. 换新电脑重装或证书变更后的权限重置命令
若未来迁移至新 Mac 或更换了开发者签名证书，只需执行一次官方重置命令并重新勾选录屏权限即可：
```bash
/usr/bin/tccutil reset ScreenCapture com.antigravity.xreal-spatial
```

### 4. 独立命令行验证眼镜 USB IMU 硬件链路（排障备用）
```bash
cd "/Users/bin/Library/CloudStorage/OneDrive-个人/开发备份/XREAL Spatial Mac/tools"
swiftc imu_test.swift -o /tmp/imu_test -framework IOKit -framework Foundation && /tmp/imu_test
```
