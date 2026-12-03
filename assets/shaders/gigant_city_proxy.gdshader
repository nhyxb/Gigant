shader_type spatial;
render_mode diffuse_lambert, specular_disabled;

uniform float u_surface_blend = 0.0;
varying vec3 v_color;
varying vec2 facade_m;
varying flat float wall;

void vertex() {
	float along_m = abs(NORMAL.x) > 0.5 ? VERTEX.z * length(MODEL_MATRIX[2].xyz)
			: VERTEX.x * length(MODEL_MATRIX[0].xyz);
	facade_m = vec2(along_m, (MODEL_MATRIX * vec4(VERTEX, 0.0)).y);
	wall = 1.0 - abs(NORMAL.y);
	VERTEX.y *= mix(1.0, 0.05, u_surface_blend);
	v_color = pow(COLOR.rgb, vec3(2.2));
}

void fragment() {
	vec2 grid = facade_m / vec2(7.8, 5.6);
	vec2 width = fwidth(grid);
	vec2 edge = clamp(width * 0.5, vec2(0.03), vec2(0.16));
	vec2 half_window = vec2(0.31, 0.14);
	vec2 window = 1.0 - smoothstep(half_window - edge, half_window + edge, abs(fract(grid) - 0.5));
	float detail = 1.0 - smoothstep(0.12, 0.44, max(width.x, width.y));
	float threshold = fract(52.9829189 * fract(dot(floor(FRAGCOORD.xy), vec2(0.06711056, 0.00583715))));
	if (threshold < u_surface_blend) {
		discard;
	}
	float windows = 0.13 * window.x * window.y * detail * wall * step(0.0, facade_m.y);
	ALBEDO = mix(v_color * (1.0 - windows), vec3(0.270, 0.240, 0.198), u_surface_blend);
	ROUGHNESS = 0.94;
}
