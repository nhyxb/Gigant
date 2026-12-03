shader_type spatial;
// 正式 Toroidal 2.5D Clipmap 地形着色器（ADR-15 §5.4 / ADR-17 §4）。
//
// Mobile 基线铁律（AGENTS.md §2；先在 Mobile 验证，Forward+ 仅开发对照）：
//   * 只用 Vulkan core 能力（顶点纹理采样 + 片元屏幕空间导数 dFdx/dFdy 法线），
//     无 Forward+ 专属特性（无体积雾/计算着色器/贴花）；
//   * 允许接收方向光阴影（去掉 shadows_disabled），地形节点自身保持 SHADOW_CASTING_SETTING_OFF；
//   * 每级一个 MeshInstance，着色器极简；u_surface_mask 在 vertex() 采样避免 TBDR 片元多纹理开销。
//
// toroidal 存储的 mediump 安全 UV 路径（ADR-15 §5.4；全部整数步进，fp16 下逐步精确）：
//   1. 网格属性 attr = (k−64)·s → k = attr·(1/s) + 64 ∈ [0,128]
//   2. slot = mod(k + u_wrap, 129) ∈ [0,128]
//   3. uv = (slot + 0.5)·(1/129) ∈ (0,1)
//   4. filter_nearest：对高度与地表控制同址 toroidal 存储，跨 wrap 接缝零混色。

render_mode cull_back, diffuse_lambert, specular_disabled;

uniform sampler2D u_height : filter_nearest, repeat_disable; // R32F 129x129 toroidal 存储
uniform sampler2D u_surface_mask : filter_nearest, repeat_disable; // RGBA8 129x129 (R:路网 G:城市硬化 B:河谷浅滩 A:脚印变化幅度)
uniform vec2 u_inv_s;   // 1 / s_L（2 的幂，每级常量）
uniform vec2 u_inv_129; // 1 / 129（每级常量）
uniform vec2 u_wrap;    // 窗口起点 mod 129 ∈ [0,128]（每级常量；toroidal 寻址）
uniform vec2 u_inner_shift = vec2(0.0);
uniform float u_skirt_scale = 1.0;
uniform bool u_has_finer = false;
uniform bool u_has_coarser = false;
uniform vec2 u_finer_wrap;
uniform sampler2D u_finer_height : filter_nearest, repeat_disable;
uniform sampler2D u_finer_surface : filter_nearest, repeat_disable;

uniform vec3 u_layer0_albedo; // 荒野河谷草甸
uniform vec3 u_layer1_albedo; // 丘陵台地坡面
uniform vec3 u_layer2_albedo; // 山脊岩（高海拔/陡坡）
uniform vec3 u_layer3_albedo; // 道路沥青主色
uniform vec3 u_urban_albedo; // 城市水泥硬化基底
uniform vec3 u_river_sand_albedo; // 浅滩砂砾岸线
uniform vec3 u_river_water_albedo; // 浅滩河水
uniform vec4 u_layer3_control; // x: 路网强度 y: CraterStamp z: 城市硬化强度 w: 河谷浅滩强度

varying float v_height;
varying vec3 v_world;
varying vec4 v_surface;

void vertex() {
	vec2 k = VERTEX.xz * u_inv_s + 64.0;
	vec2 slot = mod(k + u_wrap, 129.0);
	vec2 uv = (slot + 0.5) * u_inv_129;

	float h = texture(u_height, uv).r;
	vec4 surface = texture(u_surface_mask, uv);
	vec2 from_center = abs(k - 64.0);
	float edge = max(from_center.x, from_center.y);
	if (u_has_finer && edge == 32.0) {
		// The inner ring and fine patch share the same world positions.
		vec2 fine_k = 2.0 * (k - 32.0);
		vec2 finer_uv = (mod(fine_k + u_finer_wrap, 129.0) + 0.5) * u_inv_129;
		h = texture(u_finer_height, finer_uv).r;
		surface = texture(u_finer_surface, finer_uv);
	} else if (u_has_coarser && edge == 64.0) {
		// The extra fine edge vertices lie on the matching coarse edge.
		vec2 odd = mod(k, 2.0);
		if (odd.x + odd.y > 0.0) {
			vec2 uv_a = (mod(k - odd + u_wrap, 129.0) + 0.5) * u_inv_129;
			vec2 uv_b = (mod(k + odd + u_wrap, 129.0) + 0.5) * u_inv_129;
			h = 0.5 * (texture(u_height, uv_a).r + texture(u_height, uv_b).r);
			surface = 0.5 * (texture(u_surface_mask, uv_a) + texture(u_surface_mask, uv_b));
		}
	}
	VERTEX.y = VERTEX.y * u_skirt_scale + h;
	float edge_weight = clamp((64.0 - edge) / 32.0, 0.0, 1.0);
	VERTEX.xz += u_inner_shift * edge_weight;
	v_height = h;
	v_surface = surface;
	v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	vec3 world_n = normalize(cross(dFdx(v_world), dFdy(v_world)));
	if (world_n.y < 0.0) {
		world_n = -world_n;
	}
	// Godot fragment NORMAL 需为视图空间（world_n 保留于世界空间判定陡坡）
	NORMAL = normalize((VIEW_MATRIX * vec4(world_n, 0.0)).xyz);

	// 1) 基础荒野/坡地/山脊层次（避免高海拔城区整体饱和成岩石灰）
	float band = clamp((v_height + 16.0) / 140.0, 0.0, 1.0);
	float steep = smoothstep(0.16, 0.45, 1.0 - world_n.y);
	float peak_rock = smoothstep(145.0, 225.0, v_height);
	float rock = max(steep, peak_rock);
	vec3 ground = mix(u_layer0_albedo, u_layer1_albedo, band);
	vec3 albedo = mix(ground, u_layer2_albedo, rock);

	// 2) 浅滩河谷（B 通道 * u_layer3_control.w）：岸线砂砾 -> 浅水
	float river_raw = clamp(v_surface.b, 0.0, 1.0) * clamp(u_layer3_control.w, 0.0, 1.0);
	float bank_w = smoothstep(0.06, 0.34, river_raw);
	float water_w = smoothstep(0.36, 0.72, river_raw);
	vec3 river_col = mix(u_river_sand_albedo, u_river_water_albedo, water_w);
	albedo = mix(albedo, river_col, bank_w);

	// 3) 城市水泥硬化区（G 通道 * u_layer3_control.z）：避开深水河槽
	float urban_w = clamp(v_surface.g, 0.0, 1.0) * clamp(u_layer3_control.z, 0.0, 1.0) * (1.0 - water_w);
	albedo = mix(albedo, u_urban_albedo, urban_w * 0.92);

	// 4) 16x16 @4m 路网（R 通道 * u_layer3_control.x）：深槽桥面交点保持河水穿行桥下
	float road_raw = clamp(v_surface.r, 0.0, 1.0) * clamp(u_layer3_control.x, 0.0, 1.0);
	road_raw *= (1.0 - smoothstep(0.34, 0.56, river_raw));
	float curb_w = smoothstep(0.10, 0.42, road_raw);
	float asphalt_w = smoothstep(0.42, 0.78, road_raw);
	vec3 road_col = mix(u_urban_albedo * 0.65, u_layer3_albedo, asphalt_w);
	albedo = mix(albedo, road_col, curb_w);

	float crater = v_surface.a * u_layer3_control.y;
	ALBEDO = mix(albedo, u_urban_albedo * vec3(1.05, 0.83, 0.66), crater);
	ROUGHNESS = mix(0.94, 0.32, water_w * (1.0 - curb_w));
}
