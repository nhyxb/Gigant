# ADR-09: 确定性整数格点哈希噪声（版本化）

- **状态**：已采纳（Accepted）——阶段 1 第二步落地
- **决策日期**：阶段 1 第二步实施时
- **上游基线**：《Godot 4 无限单巨人游戏设计文档（v3.2）》§三.2（大坐标不得直接传入 FastNoiseLite）；ADR-08
- **范围**：仅 2D（XZ）格点哈希噪声机制。不做地形高度场、不做五层生成管线。

## 背景

单精度噪声库（含 FastNoiseLite）在远离原点后采样退化；跨 Linux / Android 双端生成必须**按位一致**，
否则同一世界种子在两端生成不同的城市与地形，破坏"确定性种子"根基。算法升级时旧世界必须可复现，
因此需要显式算法版本号。

## 决策

1. **类**：`GigantLatticeNoise`（C++ GDExtension，RefCounted）。属性：`world_seed: int64`、
   `algorithm_version: int64`（默认 `NOISE_ALGORITHM_VERSION = 1`，显式常量）。
2. **哈希算法**（固定写死，版本变更必须递增版本号）：
   - 核心：SplitMix64（常数 `0x9E3779B97F4A7C15` / `0xBF58476D1CE4E5B9` / `0x94D049BB133111EB`）。
   - 混合次序（全部 uint64 运算）：
     `h = splitmix64(version + K1)` → `h = splitmix64(h ⊕ seed)` → `h = splitmix64(h ⊕ (cell_x + K2))`
     → `h = splitmix64(h ⊕ (cell_z · K3))` → `h = splitmix64(h)`。
     K1 = `0x9E3779B97F4A7C15`，K2 = `0x165667B19E3779F9`，K3 = `0xD6E8FEB86659FD93`。
   - 输入为 int64 格点坐标（负数按二补码转 uint64），大坐标不经过浮点。
3. **值映射**：`v = (h >> 11) · 2^-53 ∈ [0, 1)`（乘 2 的幂，精确），corner 值 = `2v − 1 ∈ [−1, 1)`。
4. **插值方式**：2D value noise——四角格点值，quintic fade 权重 `t³(t(6t−15)+10)`，
   先 X 后 Z 双线性插值；全程 double，最终 cast float，输出 ∈ [−1, 1]。
   选 value noise 而非 Perlin 梯度噪声：无梯度计算、确定性路径最短，Low-Poly 风格对噪声质量要求有限；
   后续需要高频细节时叠加倍频程（仍走同一哈希核心）。
5. **版本隔离**：版本号参与哈希第一级混合——同一 (seed, cell) 下不同版本输出必然不同，
   可测试断言；旧版本语义永不原地修改，升级只递增版本号。
6. **采样入口**：
   - `sample_2d(cell_x, cell_z, frac_x, frac_z)`：直接按 int64 格点 + 小数采样（合同 frac ∈ [0,1)）。
   - `sample_global_2d(chunk_x, chunk_z, off_x, off_z, lattice_scale)`：内部先经 ADR-08 的
     global → lattice 换算再采样。**同一世界点无论以何种 (chunk, offset) 表示
     （如 `(0, −0.5)` 与 `(−1, 63.5)`、或跨 int32 的区块索引），输出按位一致。**
7. **双端按位一致的保障**（Linux x86_64 与 Android ARM64）：
   - 哈希为纯 64 位整数运算，无平台差异；
   - 采样路径只含 IEEE754 double 基本运算（+、−、×、乘 2 的幂），无 libm 超越函数、
     无 Vector::length() 等可能引入平台实现差异的调用；
   - SConstruct 对全部目标追加 **`-ffp-contract=off`**，禁止编译器 FMA 收缩差异
     （GCC 默认 fast 收缩、Clang 默认 on，两端不一致）；
   - 两端默认 round-to-nearest IEEE 舍入。
   同一 seed + 同一格点坐标 + 同一版本号 ⇒ 双端输出按位一致（可在阶段 2 双端联测中复验）。

## 后果与边界

- 修改任何哈希常数、混合次序或插值方式都必须递增 `NOISE_ALGORITHM_VERSION`，
  且旧版本行为通过保留版本号可复现（存档/脏块兼容由版本号隔离）。
- 当前仅 2D（XZ）；3D 与 fbm 倍频程留待后续阶段以同一哈希核心扩展，不改变本决策。
- `lattice_scale` 不合规（非 2 的幂或超出 [1, 64]）时返回失败（`sample_global_2d` 返回 0 并报错）。
