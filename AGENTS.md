# AGENTS.md — Gigant（巨临）长期工程规范

本文件对本仓库内的所有开发工作（包括 AI 代理）具有长期约束力。与《巨人架构评审.md》或任何旧文档冲突时，以本文件为准；若基线需要变更，必须先修订本文件并记录决策。

## 1. 项目身份
- 英文名：Gigant；中文名：巨临。
- 定位：无限单巨人 3D 沙盒，设计基线为 [v3.3](<Godot 4 无限单巨人游戏设计文档（v3.2）.md>)，沿用 GIGANT-TECH-ADR-v3.1-REV1 的技术基线并纳入 ADR-20。
- 目标平台：Linux PC（当前唯一 PC 平台，兼开发验证环境）与 Android ARM64（发布目标）。

## 2. 技术基线（不可擅自更改）
- 引擎：官方 Godot 标准发行版（当前 4.7.x），不维护自定义引擎分支源码，不启用全局双精度（precision=double）。
- 物理：统一使用官方内置 Jolt Physics（`physics/3d/physics_engine="Jolt Physics"`）。
- 渲染管线（双端基线，通过 feature override 表达）：
  - Linux PC 默认使用 **Forward+** 渲染器：`rendering/renderer/rendering_method="forward_plus"`。
  - Android ARM64 默认使用 **Mobile** 渲染器：`rendering/renderer/rendering_method.mobile="mobile"`。
  - **Mobile 是最低功能兼容基线，不是 PC 的默认渲染器**：所有 shader / 特效 / 渲染参数必须兼容 Mobile（Android TBDR 架构），任何渲染相关改动必须在 Mobile 基线上验证，再于 Forward+ 上开发验证。

## 3. 代码架构
- 核心代码采用 **C++ GDExtension**（含高热路径：区块数据、物理执行、MultiMesh 批管理等）。
- GDScript 仅用于场景胶水、调试与非热路径逻辑。

## 4. 当前阶段约束（重要）
- **阶段 4 已闭环，当前实施阶段 5 第一步**。工作范围是超大尺度表现、跨尺度过渡和降档帧预算。人类观察者近域始终保留精细模拟与三维建筑。[ADR-20 主决策](docs/adr/ADR-20-multiscale-world-representation.md)
- 新增系统、引入依赖或偏离基线前，先更新决策记录（本文件或 ADR），再动代码。
- Main 的正式城市布局遵循 [ADR-23](docs/adr/ADR-23-nine-district-city-layout.md)。保留 64 m 流式、地形和跨尺度结算契约。

## 5. 验证纪律
- 修改任何 `.gd` / `.tscn` / `project.godot` 后，必须以 headless 方式用引擎实际验证（如 `godot --headless --check-only`、`--quit-after`、`--import`），以引擎输出为准；不允许"看起来正确"即宣称完成。
- Godot 以退出码 0 结束不代表脚本无运行时错误，必须检查输出中的 ERROR / WARNING。
