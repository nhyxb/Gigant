shader_type spatial;
// PoC-04 Clipmap VTF 顶点位移着色器（ADR-06 §5.1 / ADR-14 §3.3）。
//
// Mobile 基线约束（AGENTS.md §2 铁律）：
//   * 只用 Vulkan core 能力（顶点纹理采样 + 片元屏幕空间导数 dFdx/dFdy 求法线），
//     无 Forward+ 专属特性（无体积雾/计算着色器/贴花/阴影投射）；
//   * 每级一个 MeshInstance（5 draw call），着色器极简——H2 验证对象是 VTF 本身。
//
// mediump 截断（阶梯伪影）的显式规避（ADR-14 §3.3 逐条）：
//   1. 世界量（相机/原点/瓦片原点）零进入着色器——只消费网格局部属性 + 每级常量 + 纹理字节；
//   2. 网格顶点属性是 s_L 的整数倍（|attr| <= 1024），fp32/fp16 下均精确表示；
//   3. uv = attr * u_inv + u_half，attr/s 为整数 → uv = (i+0.5)/129 恰为纹素中心，
//      单次乘加无中间放大，即使驱动按 fp16 执行 UV 路径误差也 < 0.01 纹素（不跨纹素抖动）；
//   4. 位移仅加在 Y（±~9 m），R32F 采样值 fp32 直通；残余"驱动激进降半"风险由红线 ② 真机目检
//      实证（即 H2 本义：Vulkan/GLSL450 不发射 RelaxedPrecision，语义上即 fp32）；
//   5. NORMAL 在片元由世界坐标导数求取（法线连续、无双倍顶点采样）；地形不投影不收影，
//      红线 ③ 的绘制预算口径干净；
//   6. 纹理 filter_linear + repeat_disable + 精确中心命中 = LINEAR 与 NEAREST 等价。

render_mode cull_back, diffuse_lambert, specular_disabled, shadows_disabled;

uniform sampler2D u_height : filter_linear, repeat_disable; // R32F 129x129（每级一张）
uniform vec2 u_inv;   // 1 / (129 * s_L)（CPU 预计算，每级常量）
uniform vec2 u_half; // 64.5 / 129（半纹素偏移，每级常量）
uniform vec3 u_albedo_a; // 低处草色
uniform vec3 u_albedo_b; // 高处岩色

varying float v_height;
varying vec3 v_world;

void vertex() {
	// 阶段 1：纹素空间坐标（整型对齐，值 <= 128 * s_L——相机/原点量零参与）。
	vec2 uv = VERTEX.xz * u_inv + u_half;
	// 阶段 2：R32F VTF 位移。裙边顶点自带负 y（-裙深），与地表同场下移，遮挡 LOD 硬切换接缝。
	float h = texture(u_height, uv).r;
	VERTEX.y += h;
	v_height = h;
	v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	// 屏幕空间导数法线（Vulkan core；对硬切换 + 裙边拓扑稳健）。
	vec3 n = normalize(cross(dFdx(v_world), dFdy(v_world)));
	if (n.y < 0.0) {
		n = -n;
	}
	NORMAL = n;
	ALBEDO = mix(u_albedo_a, u_albedo_b, clamp(v_height * 0.10 + 0.5, 0.0, 1.0));
	ROUGHNESS = 0.95;
}
