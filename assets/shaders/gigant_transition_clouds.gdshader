shader_type spatial;
render_mode unshaded, cull_disabled, blend_mix, depth_draw_never, shadows_disabled;

uniform vec2 u_world_center;
uniform float u_extent = 1.0;
uniform float u_density = 0.0;
varying vec2 v_offset;

float cloud_hash(vec2 cell) {
	vec3 p = fract(vec3(cell.xyx) * vec3(0.1031, 0.1030, 0.0973));
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

float cloud_field(vec2 p, float wavelength, float period) {
	vec2 grid = p / wavelength;
	vec2 cell = floor(grid);
	vec2 f = fract(grid);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(cloud_hash(mod(cell, period)), cloud_hash(mod(cell + vec2(1, 0), period)), f.x),
			mix(cloud_hash(mod(cell + vec2(0, 1), period)), cloud_hash(mod(cell + 1.0, period)), f.x), f.y);
}

void vertex() {
	v_offset = VERTEX.xz * u_extent;
}

void fragment() {
	vec2 p = u_world_center + v_offset + vec2(13.0, 5.0) * TIME;
	float cloud = 0.65 * cloud_field(p, 32768.0, 128.0)
			+ 0.25 * cloud_field(p + 5821.0, 8192.0, 512.0)
			+ 0.10 * cloud_field(p - 1995.0, 2048.0, 2048.0);
	float wisps = smoothstep(0.49, 0.71, cloud);
	float edge = 1.0 - smoothstep(0.64, 1.0, length(v_offset) / u_extent);
	ALBEDO = mix(vec3(0.39, 0.49, 0.56), vec3(0.89, 0.92, 0.94), wisps);
	ALPHA = wisps * edge * u_density;
}
