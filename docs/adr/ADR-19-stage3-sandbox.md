# ADR-19 · 阶段 3 第二步：正式双视角沙盒

状态：已采纳。沿用 v3.2 第一、三、五、六章与 ADR-17、ADR-18。

- 正式 Main 为一次身份选择与一个世界。人类由静态 Jolt 高度场支撑，跟随相机查询地形和已流式挂载的楼体包围盒。巨人漫游与玩家控制共用一份 C++ 位置、档位和切档提交；阶段 2 地形、城市、流式调度与浮动原点继续使用同一世界种子及权威高度。
- 角色用 Godot GLTFDocument 运行时读入，优先用户目录，再读取本地外部资产；缺少可用人形时生成带骨架的低模。VRM 人形索引优先于名字映射，统一使用 Y 轴向上、角色前方为 +Z 的世界约定。外部资产继续由 Git 忽略，不使用静态资源依赖。
- S0 使用可动人形和四点足底 IK，S1 使用轻量姿态剪影，S2 延续 L1 漫游。正式 Main 的 Mobile 楼体 LOD 半径为 35 / 76 / 220 m，为近景角色保留三角面预算。S0 由轻量剪影投影，避免原模型重复进入阴影级联。
- 只有落地支撑足和已接触地面的坐姿压面可触发死亡。程序化坐姿从臀部后侧蒙皮估算支撑高度，并读取坐点地面高度。重生仅重置人类控制器，落地及坐下接触信号供阶段 4 订阅。
- 切档期间渲染缩放、相机和视觉步幅采用 ADR-18 的连续输出。旧档物理轮廓保持到提交帧，切换后使用新档完整轮廓。阶段 4 的形变、倒塌和声速延迟另行排期。
- 主场景开启物理插值。相机目标高度在物理帧做指数平滑，遮挡时快速收臂并受安全距离约束，脱离遮挡后缓慢恢复距离。渲染帧按插值后的相机和巨人位置更新 Clipmap 与裁剪范围，地形窗口直接同步渲染帧。重生时重置相机平滑和插值状态。
- 默认走路由 gba（Scalebreaker）正式玩法 `scenes/giant_visual.gd::show_motion()` 在 50、100、200 m 采样。资源只保存标准人形骨骼的姿态、骨盆位移和鞋底轨迹，重定向后按 Gigant 的步时与步幅播放（该步时与步幅已由 [ADR-21](ADR-21-gba-walk-equivalence.md) 修订为 gba 原始公式）。地形接触继续由四点 IK 求解，角色自带的走路剪辑优先。

## 验证入口

```sh
godot --headless --path . --fixed-fps 60 --script res://tests/stage3/gigant_sandbox_test.gd -- --require-vrm
godot --path . --rendering-method mobile --fixed-fps 30 --script res://tests/stage3/gigant_sandbox_capture.gd -- builds/stage3-captures/mobile
godot --path . --rendering-method forward_plus --fixed-fps 30 --script res://tests/stage3/gigant_sandbox_capture.gd -- builds/stage3-captures/forward_plus
godot --headless --path . --export-debug Android builds/android/gigant-stage3-debug.apk
```

公开工作树可省略 `--require-vrm` 以验证白模分支。导出使用正式 Main，打包设备 Profile JSON 与导出机上存在的外部角色源文件。调试 APK 位于 Git 忽略的 `builds/`。

## 验收记录

以下峰值基于本地 VRM 0.x、日本楼体资产、两种身份、三档切换与坐下起身。Android 运行的是签名调试 APK，Linux 渲染采集使用 Vulkan llvmpipe。

| 运行环境 | 峰值 DrawCall | 峰值三角面 |
| --- | ---: | ---: |
| Mi MIX 2S / Adreno 630 / Vulkan Mobile | 31 | 336,505 |
| Linux Vulkan Mobile | 32 | 335,031 |
| Linux Vulkan Forward+ | 64 | 1,446,880 |

Android 调试版可通过 `adb shell run-as org.gigant.game touch files/sandbox_metrics.flag` 开启采样，重启应用后用 `adb logcat -s godot` 查看 `[gigant-sandbox]`。每两秒输出本窗口的渲染计数峰值。移动端直接处理触屏按钮并过滤由触屏合成的鼠标事件，防止视角按钮重复切换。

Linux x86_64 与 Android ARM64 的 debug/release 扩展四目标编译通过。既有 12 项测试、PoC-02/03/04 和新沙盒冒烟均通过，新冒烟在有外部模型与无外部资产的工作树中分别运行。Linux H3 的权威高度 8 点、16 点和 Jolt 代理 16 点单次最大耗时分别为 0.014736、0.016692、0.028146 ms。
