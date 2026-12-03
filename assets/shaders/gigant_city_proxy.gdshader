shader_type spatial;
render_mode diffuse_lambert, specular_disabled;

uniform float u_surface_blend = 0.0;
varying vec3 v_color;

void vertex() {
	VERTEX.y *= mix(1.0, 0.05, u_surface_blend);
	v_color = pow(COLOR.rgb, vec3(2.2));
}

void fragment() {
	float threshold = fract(52.9829189 * fract(dot(floor(FRAGCOORD.xy), vec2(0.06711056, 0.00583715))));
	if (threshold < u_surface_blend) {
		discard;
	}
	ALBEDO = mix(v_color, vec3(0.270, 0.240, 0.198), u_surface_blend);
	ROUGHNESS = 0.94;
}
