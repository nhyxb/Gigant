shader_type spatial;
render_mode diffuse_lambert, specular_disabled;

varying vec3 facade_color;
varying vec2 facade_m;
varying flat float roof;

void vertex() {
	facade_color = pow(COLOR.rgb, vec3(2.2));
	// World-sized storeys measured from the building's base stay stable across rebases.
	float along_m = abs(NORMAL.x) > 0.5 ? VERTEX.z * length(MODEL_MATRIX[2].xyz)
			: VERTEX.x * length(MODEL_MATRIX[0].xyz);
	facade_m = vec2(along_m, (MODEL_MATRIX * vec4(VERTEX, 0.0)).y);
	roof = abs(NORMAL.y);
}

void fragment() {
	vec2 grid = facade_m / vec2(3.8, 3.1);
	vec2 width = fwidth(grid);
	vec2 edge = clamp(width * 0.5, vec2(0.03), vec2(0.16));
	vec2 half_window = vec2(0.31, 0.16);
	vec2 window = 1.0 - smoothstep(half_window - edge, half_window + edge, abs(fract(grid) - 0.5));
	float detail = 1.0 - smoothstep(0.18, 0.6, max(width.x, width.y));
	float wall = mix(0.65, 0.96 - 0.20 * window.x * window.y * detail, smoothstep(0.0, 0.18, facade_m.y));
	ALBEDO = facade_color * mix(wall, 0.62, roof);
	ROUGHNESS = 0.96;
}
