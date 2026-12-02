shader_type spatial;
// 正式 Toroidal 2.5D Clipmap 地形着色器（ADR-15 §5.4；PoC-04 着色器的正式化后继）。
//
// Mobile 基线铁律（AGENTS.md §2；先在 Mobile 验证，Forward+ 仅开发对照）：
//   * 只用 Vulkan core 能力（顶点纹理采样 + 片元屏幕空间导数 dFdx/dFdy 法线），
//     无 Forward+ 专属特性（无体积雾/计算着色器/贴花/阴影投射）；
//   * 每级一个 MeshInstance，着色器极简。
//
// toroidal 存储的 mediump 安全 UV 路径（ADR-15 §5.4；全部整数步进，fp16 下逐步精确）：
//   1. 网格属性 attr = (k−64)·s（|attr| ≤ 256·s，s 为 2 的幂）→ k = attr·(1/s) + 64 精确
//      （整数 ≤ 128，fp16 尾数 11 位足够）；
//   2. slot = mod(k + u_wrap, 129)：k+u_wrap ∈ [0,256] 整数（fp16 精确；129/129 等整除边界
//      精确，mod 结果 ∈ [0,128]）——u_wrap = 窗口起点 mod 129，为世界量在着色器侧的唯一投影
//      （每级每帧常量，非顶点级大坐标）；
//   3. uv = (slot + 0.5)·(1/129) ∈ (0,1)：fp16 相对误差 2^-11 → ≤ 0.063 纹素；
//   4. 高度纹理 filter_nearest：toroidal 存储中相邻槽位可能对应不相邻的世界列（wrap 接缝），
//      linear 跨槽混色在接缝处语义错误；每顶点精确命中纹素中心（漂移 < 0.5 纹素），
//      nearest 恒取正确纹素且零混色——比 PoC-04 的 filter_linear（精确中心下等价）更稳健。
//
// 4 层地表着色通道（ADR-15 §5.4 预留扩展协议）：
//   * u_layer0 河谷草甸/浅滩、u_layer1 丘陵台地、u_layer2 山脊岩：当前按高度带 + 坡度程序化混合；
//   * u_layer3 + u_layer3_control：路网（阶段 2 第二步）与 CraterStamp（阶段 4 足印凹陷着色）
//     的预留扩展通道——当前 control 恒 0（无贴图依赖、无空采样器陷阱），后续按 control 分量
//     接入路网遮罩/凹陷染色而不改本 shader 的主结构。

render_mode cull_back, diffuse_lambert, specular_disabled, shadows_disabled;

uniform sampler2D u_height : filter_nearest, repeat_disable; // R32F 129x129 toroidal 存储（每级一张）
uniform vec2 u_inv_s;   // 1 / s_L（2 的幂，每级常量）
uniform vec2 u_inv_129; // 1 / 129（每级常量）
uniform vec2 u_wrap;    // 窗口起点 mod 129 ∈ [0,128]（每级常量；toroidal 寻址）

uniform vec3 u_layer0_albedo; // 河谷草甸/浅滩
uniform vec3 u_layer1_albedo; // 丘陵台地
uniform vec3 u_layer2_albedo; // 山脊岩（高海拔/陡坡）
uniform vec3 u_layer3_albedo; // 路网/CraterStamp 预留扩展占位
uniform vec4 u_layer3_control; // 预留通道控制（x: 路网强度 y: 凹陷染色 z/w: 预留；当前恒 0）

varying float v_height;
varying vec3 v_world;

void vertex() {
	// 阶段 1：网格局部属性 → 窗口内格点序 k ∈ [0,128]（整数精确；相机/原点量零参与）。
	vec2 k = VERTEX.xz * u_inv_s + 64.0;
	// 阶段 2：toroidal 槽位（整数 ≤ 256，mod 精确）→ 纹素中心 UV。
	vec2 slot = mod(k + u_wrap, 129.0);
	vec2 uv = (slot + 0.5) * u_inv_129;
	// 阶段 3：R32F VTF 位移。裙边顶点同 xz → 同 UV，与地表同步位移遮挡 LOD 硬切换接缝。
	float h = texture(u_height, uv).r;
	VERTEX.y += h;
	v_height = h;
	v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	// 屏幕空间导数法线（Vulkan core；对硬切换 + 裙边拓扑稳健，同 PoC-04）。
	vec3 n = normalize(cross(dFdx(v_world), dFdy(v_world)));
	if (n.y < 0.0) {
		n = -n;
	}
	NORMAL = n;

	// 高度带（近域 ±~30 m；远景山脊 0–250 m 饱和成岩带）与坡度。
	float band = clamp(v_height / 40.0 + 0.5, 0.0, 1.0);
	float steep = clamp((1.0 - n.y) * 3.0, 0.0, 1.0);
	float rock = max(steep, band * band); // 陡坡或高海拔 → 岩
	vec3 ground = mix(u_layer0_albedo, u_layer1_albedo, band);
	vec3 albedo = mix(ground, u_layer2_albedo, rock);
	// 预留扩展通道（路网/CraterStamp；当前 control 恒 0 → 恒无贡献）。
	albedo = mix(albedo, u_layer3_albedo, clamp(u_layer3_control.x, 0.0, 1.0));

	ALBEDO = albedo;
	ROUGHNESS = 0.95;
}
