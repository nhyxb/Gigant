shader_type spatial;

varying vec3 roof_tint;
varying float roof_surface;

void vertex() {
	roof_tint = INSTANCE_CUSTOM.rgb;
	roof_surface = step(0.25, NORMAL.y);
}

void fragment() {
	vec3 wall = mix(vec3(0.52, 0.47, 0.38), roof_tint, 0.16);
	ALBEDO = mix(wall, roof_tint, roof_surface);
	ROUGHNESS = 0.93;
	SPECULAR = 0.15;
}
