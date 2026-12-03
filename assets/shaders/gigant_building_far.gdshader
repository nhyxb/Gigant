shader_type spatial;
render_mode diffuse_lambert, specular_disabled;

varying vec3 facade_color;
varying float height_m;
varying flat float roof;

void vertex() {
	facade_color = pow(COLOR.rgb, vec3(2.2));
	// World-sized storeys measured from the building's base stay stable across rebases.
	height_m = (MODEL_MATRIX * vec4(VERTEX, 0.0)).y;
	roof = abs(NORMAL.y);
}

void fragment() {
	float storey = height_m / 3.1;
	float width = fwidth(storey);
	float edge = clamp(width * 0.45, 0.035, 0.16);
	float band = 1.0 - smoothstep(0.17 - edge, 0.17 + edge, abs(fract(storey) - 0.52));
	float visible_band = band * (1.0 - smoothstep(0.16, 0.55, width));
	float wall = mix(0.61, 0.95 - 0.26 * visible_band, smoothstep(0.0, 0.18, height_m));
	ALBEDO = facade_color * mix(wall, 0.62, roof);
	ROUGHNESS = 0.96;
}
