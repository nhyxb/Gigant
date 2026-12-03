shader_type spatial;
// 大气波纹（ADR-20 表现层附录 §5）：高空观察时看到的高处扩散光环。
// 大气压力波参与深度测试并随扩散渐淡。

render_mode unshaded, cull_disabled, blend_mix, depth_draw_never;

uniform vec3 u_tint : source_color = vec3(0.72, 0.76, 0.76);

varying vec4 v_color;
varying vec2 v_uv;

void vertex() {
	v_color = COLOR;
	v_uv = UV;
}

void fragment() {
	float angle = v_uv.x * TAU;
	float billow = sin(angle * 17.0 + TIME * 1.7) * sin(angle * 29.0 - TIME * 2.1);
	float smoke = 0.62 + 0.38 * sin(angle * 8.0 + v_uv.y * 9.0 + TIME) * billow;
	float low = smoothstep(0.0, 0.39 + 0.10 * billow, v_uv.y);
	float high = 1.0 - smoothstep(0.52 + 0.10 * billow, 1.0, v_uv.y);
	ALBEDO = u_tint * mix(0.78, 1.08, smoke);
	ALPHA = low * high * smoke * v_color.a * 0.63;
}
