# ADR-11: 键鼠与 Android 触屏统一输入抽象

- **状态**：已采纳（Accepted）——阶段 1 第二步落地
- **决策日期**：阶段 1 第二步实施时
- **上游基线**：《Godot 4 无限单巨人游戏设计文档（v3.2）》§五.2（双端输入约束）、L3 层职责
- **范围**：仅输入抽象与可测试输入源。不绑定人类/巨人角色、不做移动解算、不做相机控制、不做攻击输入。

## 背景

Linux PC 键鼠与 Android 触屏（虚拟摇杆 + 拖拽）要在阶段 2 喂给同一套角色/相机逻辑，
必须先收敛为同一输出结构，并可在 headless CI 中注入事件断言，而非只能真机验证。

## 决策

1. **类**：
   - `GigantInputState`（C++ GDExtension，RefCounted）：纯状态机，事件全部可注入，headless 可测；
   - `GigantInputNode`（C++ GDExtension，Node 胶水）：在 `_input` 中把引擎 InputEvent 转发进
     内部 state；`feed_event(event)` 公开方法供测试直接注入构造的事件。
2. **统一输出结构（两种输入源输出完全同构）**：
   - `get_move_vector() -> Vector2`：移动向量。x 右为正、y 前为正，长度 ∈ [0, 1]（无副作用读）。
   - `consume_look_delta() -> Vector2`：视角增量，单位弧度。x 右转为正、y 下转为正
     （消费方自行映射到具体相机欧拉/四元数约定）；**读取即清零**。
3. **键盘（Linux 键鼠）**：W/A/S/D 与上/下/左/右方向键，按**物理键位**（physical_keycode，
   布局无关）判定；键盘向量长度为 0 或 1（二值，无死区）。echo 重复事件忽略。
4. **鼠标**：`relative × mouse_look_sensitivity`（默认 0.002 rad/px，可配置）累积进视角增量。
5. **触屏（Android）**：
   - **分区规则**：触点按下时，起点 x < `joystick_region_ratio`（默认 0.4）× screen_width →
     虚拟摇杆指；否则 → 视角拖拽指。摇杆指已存在时，后续落在摇杆区的新触点降级为视角指。
   - **虚拟摇杆**：向量 = (当前位置 − 按下锚点) / `joystick_radius`（默认 120 px），
     屏幕坐标 y 轴翻转（屏幕向下为正 → 输出向前为正）。
   - **死区与归一化规则**（明确写死）：死区 `move_deadzone`（默认 0.15，按半径比例）**仅作用于摇杆**；
     |v| ≤ 死区 → 0；|v| > 1 → 单位化；其余线性重映射 `(|v| − dz) / (1 − dz)`，方向不变。
   - **视角拖拽**：`relative × touch_look_sensitivity`（默认 0.004 rad/px，可配置）。
   - 屏幕尺寸由 `GigantInputNode` 从 viewport 推送（`refresh_screen_size()`），
     测试/无场景方显式 `set_screen_size()`（默认 1920×1080）。
6. **合成规则**：move = 键盘向量 + 摇杆向量，求和后长度 > 1 则归一化到 1。
   多点触控以 index 区分角色；`clear()` 一键复位全部状态（测试与失焦清理用）。

## 后果与边界

- 抽象只产出 move/look 两量：不做角色移动积分、相机控制、攻击或交互输入（阶段 2 复用）。
- 手柄等后续输入源按同一输出结构扩展，不改现有语义；Godot InputMap 的 action 体系与本抽象并存，
  阶段 2 可把 action 映射接入。
- 触控角色以触点 index 管理；系统手势/多指冲突由引擎层（`InputEventScreenTouch.canceled`）承接，
  canceled 一律按释放处理。
