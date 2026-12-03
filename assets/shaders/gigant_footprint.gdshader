shader_type spatial;
// 全尺度矢量脚印（ADR-20 表现层附录 §4）。
//
// Mobile 基线：只用片元屏幕空间导数做抗锯齿，不读深度图、不采样场景纹理；
// 轮廓由解析的脚掌 / 坐姿有符号距离给出，任何尺寸都保持锐利。
//
// 实例（每个脚印网格单元一个四边形）：
//   * 实例矩阵的 X / Z 列是相邻两角相对原点的位移（含高度差），Y 列恒为 (0,1,0)；
//   * COLOR 存第四角的高度修正、轮廓编号、淡出和偏航；
//   * INSTANCE_CUSTOM 存单元在脚印局部坐标中的起点（米）与单元格距；
//   * u_shapes 的每一行给出一个脚印的宽度、长度、接触类型（0 左脚 / 1 右脚 / 2 坐姿）。

render_mode unshaded, cull_disabled, blend_mix, depth_draw_never;

uniform sampler2D u_shapes : filter_nearest, repeat_disable;
uniform vec3 u_soil_color : source_color = vec3(0.245, 0.207, 0.163);
uniform vec3 u_dust_color : source_color = vec3(0.48, 0.40, 0.30);

varying vec2 v_local; // 脚印局部坐标（米），x 横向，y 纵向
varying flat vec4 v_shape;
varying flat float v_fade;

// L1 接触轮廓的八边形脚掌，顶点按 (宽, 长) 归一化。
const vec2 SOLE_CORNERS[8] = {
	vec2(-0.30, -0.50), vec2(0.30, -0.50), vec2(0.50, -0.29), vec2(0.50, 0.34),
	vec2(0.37, 0.50), vec2(-0.37, 0.50), vec2(-0.50, 0.34), vec2(-0.50, -0.29)
};

float sd_polygon(vec2 p, vec2 size) {
	float d = dot(p - SOLE_CORNERS[0] * size, p - SOLE_CORNERS[0] * size);
	float s = 1.0;
	for (int i = 0; i < 8; i++) {
		int j = i - 1;
		if (j < 0) {
			j = 7;
		}
		vec2 vi = SOLE_CORNERS[i] * size;
		vec2 vj = SOLE_CORNERS[j] * size;
		vec2 e = vj - vi;
		vec2 w = p - vi;
		vec2 b = w - e * clamp(dot(w, e) / dot(e, e), 0.0, 1.0);
		d = min(d, dot(b, b));
		bvec3 c = bvec3(p.y >= vi.y, p.y < vj.y, e.x * w.y > e.y * w.x);
		if (all(c) || all(not(c))) {
			s *= -1.0;
		}
	}
	return s * sqrt(d);
}

float sd_round_box(vec2 p, vec2 half_size, float radius) {
	return length(max(abs(p) - half_size + radius, vec2(0.0))) - radius;
}

void vertex() {
	float u = UV.x;
	float v = UV.y;
	// 三个角由实例变换给出，第四角补高。网格与地形使用相同对角线。
	VERTEX = vec3(u, COLOR.r * u * v, v);
	float c = cos(COLOR.a);
	float s = sin(COLOR.a);
	v_local = INSTANCE_CUSTOM.xy + vec2(u * c - v * s, u * s + v * c) * INSTANCE_CUSTOM.z;
	v_shape = texelFetch(u_shapes, ivec2(int(COLOR.g + 0.5), 0), 0);
	v_fade = COLOR.b;
}

void fragment() {
	vec4 shape = v_shape;
	vec2 metres = v_local;
	float seated = step(1.5, shape.z);
	float foot = sd_polygon(metres, shape.xy);
	float seat = sd_round_box(metres, shape.xy * 0.5, min(shape.x, shape.y) * 0.22);
	float d = mix(foot, seat, seated);

	// Use the signed distance to feather compacted soil into a low-opacity dust
	// fringe. Noise is fixed in the footprint frame and fades below a pixel.
	float pixel = max(fwidth(d), 1e-5);
	float width = max(min(shape.x, shape.y) * 0.045, pixel * 1.25);
	vec2 p = metres / max(shape.xy, vec2(0.01));
	float grain = sin(dot(p, vec2(112.0, 91.0))) * sin(dot(p, vec2(-83.0, 142.0)));
	float resolvable = 1.0 - smoothstep(0.012, 0.026, max(fwidth(p.x), fwidth(p.y)));
	d += grain * width * 0.22 * resolvable;
	float compressed = 1.0 - smoothstep(-1.9 * width, 0.55 * width, d);
	float fringe = (1.0 - smoothstep(0.0, 1.8 * width, d)) * (1.0 - compressed);
	float particle = 0.7 + 0.3 * grain * resolvable;
	vec3 warm = mix(vec3(0.94, 1.0, 1.06), vec3(1.06, 1.0, 0.94), step(0.5, shape.w));
	ALBEDO = mix(u_soil_color * warm, u_dust_color, fringe);
	ALPHA = (compressed * 0.36 + fringe * particle * 0.17) * v_fade;
}
