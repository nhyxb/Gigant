shader_type spatial;

uniform sampler2D kenney_texture : source_color, filter_nearest;

varying vec3 roof_tint;
varying float roof_surface;

void vertex() {
	roof_tint = INSTANCE_CUSTOM.rgb;
	roof_surface = smoothstep(0.37, 0.74, NORMAL.y) * smoothstep(0.43, 0.63, UV2.x);
}

void fragment() {
	vec3 original = texture(kenney_texture, UV).rgb;
	float lightness = dot(original, vec3(0.2126, 0.7152, 0.0722));
	vec3 facade = mix(original, mix(original, vec3(lightness), 0.36) * vec3(0.98, 0.94, 0.86), 0.65);
	vec3 roof = mix(original, roof_tint * mix(0.86, 1.07, lightness), 0.85);
	ALBEDO = mix(facade, roof, roof_surface);
	ROUGHNESS = 0.91;
	SPECULAR = 0.19;
}
