# ADR-08: 大世界坐标体系与 int64 区块网格表示

- **状态**：已采纳（Accepted）——阶段 1 第二步落地
- **决策日期**：阶段 1 第二步实施时
- **上游基线**：AGENTS.md §2 / §3；《巨人架构评审.md》ADR-01；《Godot 4 无限单巨人游戏设计文档（v3.2）》§三.2
- **范围**：仅坐标表示与换算数学。不做地形、不做区块数据管理、不做存档。

## 背景

ADR-01 确立"逻辑世界由 int64 区块坐标驱动 + 单精度渲染/物理 + 浮动原点"。落地前必须先定死三件事：
区块坐标在 API 层如何表达（Godot 内置向量均为 int32 成员）、全局坐标与局部坐标的双向换算规则、
以及跨 int32 边界时的精度合同。

## 决策

1. **区块规格**：64 m × 64 m 区块网格（常量 `CHUNK_SIZE = 64`，int64），覆盖 X/Z 平面。
   64 为 2 的幂，保证换算中乘除 64 在浮点中精确。
2. **区块坐标选型——自定 int64 结构，API 层以两个 int64 参数表达**：
   - C++ 内部使用自定结构（`GigantChunkCoord` 语义：两个 `int64_t`），公开 API（GDScript 边界）
     以 `chunk_x: int64`、`chunk_z: int64` 两个参数或 Dictionary 字段表达。
   - 否决 `Vector2i`/`Vector3i`：成员为 int32，无法承载跨 int32 边界的区块索引（如 2^31 + 1 区块）。
   - 否决注册自定义 64 位向量 Variant 类型：需侵入 Variant 序列化/属性系统，兼容风险高、收益低；
     两个显式 int64 在方法签名层等价于 64 位向量，且完全可单元测试。
3. **全局位置表示**：`(chunk_x, chunk_z: int64) + 区块内偏移 Vector3`。
   - 偏移 x、z 规范化到 `[0, 64)`；y 为**世界高度**，float 直接表示，**不参与区块网格**（Y 按需处理：
     垂直范围为数百米量级，单精度在 ±10 km 高度误差仍 < 1 mm，无需 int64 网格；y 随偏移字段携带，
     参与局部换算 `local.y = offset.y − origin.y`）。
4. **换算规则（C++ 内部一律以 IEEE754 double 为中间精度）**：
   - **规范化**：偏移按 floor 语义进/退位（`floor(offset / 64)`），负偏移向下取整——
     `(chunk 0, off −0.5)` 与 `(chunk −1, off 63.5)` 规范化后完全相同。
   - **global → local**：`local = (chunk − origin_chunk) · 64 + (offset − origin_offset)`（XZ），
     `local.y = offset.y − origin_offset.y`。区块差先做 int64 减法再转 double。
   - **local → global**：`total = origin_offset + local`（double），`floor(total / 64)` 进位得到新区块，
     余数为新偏移；返回 int64 区块 + float 偏移。
   - 所有入口先规范化输入（不接受长期非规范输入）。
5. **精度合同**：
   - 距浮动原点 **±2^24 m（16.7 Mm）** 内：int64→double 无损，区块部分往返**严格一致**；
     偏移部分误差 ≤ 2 ulp(float)（8 km 处 ≈ 2 mm，2 km 处 ≈ 0.05 mm），且每次换算从 int64 重算，
     **无累积漂移**。
   - 原点邻域（局部值小到 float 与 double 均精确）内：往返**按位一致**——这使跨 int32 边界
     （区块索引超出 int32）也能精确服务原点附近的物理与渲染，绝对量级全部由 int64 承载。
   - 超出 ±2^24 m 的点不做直接换算（属于远景 Proxy 层职责，按区块粒度处理）。
6. **噪声格点换算**：提供 `global → lattice` 换算（`cell = chunk · (64/scale) + floor(offset/scale)`，
   格点尺度 scale 必须为 2 的幂且 ∈ [1, 64] m，即 1/2/4/8/16/32/64），输出 int64 格点 + float 小数 ∈ [0, 1)。
   供 ADR-09 噪声采样，保证大坐标不直接进入浮点噪声。

## 后果与边界

- double 只存在于 C++ 局部换算与存储，**不是引擎全局 double**：引擎、API、场景、物理仍为单精度
  （AGENTS.md §2 的 precision=single 基线不变）。
- int64 加法在 ±2^63 区块处仍会溢出，本体系不设运行时检查（理论量级远超需求，文档约束）。
- 偏移经规范化后回转为 float32，存在 < 2^-6 mm 的表示舍入（非累积）。
- 换算函数以 `GigantWorldGrid` 静态方法 + C++ 内部命名空间双轨暴露：C++ 侧零 Variant 开销，
  GDScript 侧可单元测试。
