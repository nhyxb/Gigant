shader_type spatial;
// 落地扬尘（ADR-20 表现层附录 §5）：朝向相机的软圆片，实例颜色给出浓淡，实例缩放给出大小。
// Mobile 基线：unshaded、不写深度、不采样场景纹理。

render_mode unshaded, blend_mix, depth_draw_never;

uniform vec3 u_tint : source_color = vec3(0.72, 0.74, 0.76);

varying vec4 v_color;

void vertex() {
	// Face the camera while keeping the instance scale. Godot 4 has no billboard
	// render mode, so the quad takes the view axes and the instance position.
	mat4 model = MODEL_MATRIX;
	MODELVIEW_MATRIX = VIEW_MATRIX * mat4(
			INV_VIEW_MATRIX[0] * length(model[0].xyz),
			INV_VIEW_MATRIX[1] * length(model[1].xyz),
			INV_VIEW_MATRIX[2],
			model[3]);
	v_color = COLOR;
}

void fragment() {
	vec2 from_centre = abs(UV - vec2(0.5)) * 2.0;
	float radial = 1.0 - smoothstep(0.09, 1.0, length(from_centre));
	ALBEDO = u_tint * v_color.rgb;
	ALPHA = radial * v_color.a;
}
