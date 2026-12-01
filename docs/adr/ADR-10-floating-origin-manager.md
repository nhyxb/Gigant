# ADR-10: L2/L3 同步浮动原点管理器（含插值重置链路）

- **状态**：已采纳（Accepted）——阶段 1 第二步落地
- **决策日期**：阶段 1 第二步实施时
- **上游基线**：《巨人架构评审.md》ADR-01；《Godot 4 无限单巨人游戏设计文档（v3.2）》§三.2 / v3.2 修订记录第 3 条
- **范围**：仅平移机制、受管节点接口、插值重置与信号。不执行 PoC-02 实机画面/刚体实测（阶段纪律）。

## 背景

ADR-01：原生单精度 + Origin Shifting——当主角/相机偏离局部原点超过阈值（如 512 m）触发平移；
平移发生时遍历受管辖的 L2 物理节点与 L3 渲染节点执行反向平移，并显式调用
`reset_physics_interpolation()` 重置物理插值环形缓冲。本 ADR 把该要求固化为可测试的接口契约。

## 决策

1. **类**：`GigantFloatingOrigin`（C++ GDExtension，继承 Node，挂入场景树；L2 物理对象与
   L3 渲染节点通过注册接口共用同一实例）。
2. **触发条件**：调用方每帧传入参考点（主角/相机）局部坐标 `update_reference_position(local)`；
   **XZ 平面距离**（Y 不参与触发）**严格大于** `shift_threshold`（单位米，可配置，默认 **512 m**）才触发；
   返回 bool 表示是否触发。原点直接前进到参考点的全局位置（XZ），参考点回到局部 (0, 0, ·)。
3. **平移语义**：触发时对每个受管 Node3D 的**世界位置**加 `node_shift = (−ref.x, 0, −ref.z)`
   （方向即"反向平移"，Y 不平移——垂直范围小，单精度足够，见 ADR-08 第 3 条）。
   遍历顺序为注册顺序。受管节点合同：始终位于原点邻域（局部坐标小）。
4. **插值重置链路**：平移当帧，对每个受管 Node3D 显式调用
   `reset_physics_interpolation()`（Godot 4.7 中该方法由 Node 基类提供，Node3D 继承），
   紧邻调用处递增计数器。可观测面：
   - `get_last_shift_report() -> Dictionary`：`applied`、`offset`（施加给节点的平移量）、
     `distance`、`threshold`、`shifted_nodes`、`reset_calls`、`shift_count`、`old_chunk_x/z`、
     `old_offset`、`origin_chunk_x/z`、`origin_offset`（平移后的原点状态）；
   - `get_shift_count()`、`get_last_reset_calls()`、`get_total_reset_calls()` 累计/单次计数。
   断言规则：`reset_calls == shifted_nodes == 有效受管节点数`。
5. **信号**：`origin_shifted(offset: Vector3)`——参数为施加给受管节点的世界平移量
   （即参考点位移的相反数，Y 分量恒为 0）；在全部节点平移并完成插值重置后发射一次，
   供粒子系统、音频监听器、在途异步任务等后续系统监听（本步不实现这些系统）。
6. **注册接口**：`register_node(Node3D)`（重复注册与空指针拒绝）、`unregister_node(Node3D)`、
   `get_managed_nodes()`、`get_managed_node_count()`。内部存 ObjectID，平移时经 ObjectDB 解析，
   失效节点（已释放）自动跳过并从列表移除。
7. **原点状态**：`set_origin_global(chunk_x, chunk_z, offset)`（初始化用，内部按 ADR-08 规范化）；
   `get_origin_chunk_x()/z()`、`get_origin_offset()`；`local_from_global(...)`、
   `global_from_local(...)` 复用 ADR-08 换算（C++ 侧直调内部实现，无 Variant 开销）。

## 后果与边界

- 参考点自身（相机/主角节点）若需要被拉回局部零点，同样必须注册为受管节点——管理器不隐式处理任何节点。
- 管理器只处理受管节点；世界空间粒子、音频监听器、在途异步区块任务等由对应系统在后续阶段
  监听 `origin_shifted` 自行平移（ADR-01 的"位移回调管理"要求由信号契约承接）。
- 远距（> ±2^24 m 于原点）受管节点的世界位置平移会引入 float 误差——按第 3 条合同禁止
  （远距对象不属于受管范围）。
- 本步只验证机制与调用链路（计数/信号断言）；PoC-02 的画面抖动与刚体冲量实测不在本步范围。
