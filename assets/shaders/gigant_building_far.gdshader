shader_type spatial;
#include "res://assets/shaders/gigant_city_facade.gdshaderinc"
#include "res://assets/shaders/gigant_city_surface_transition.gdshaderinc"
render_mode diffuse_lambert, specular_disabled;

uniform float u_surface_blend = 0.0;
uniform bool u_authored_facade = false;
uniform bool u_crossfade_lod = false;
uniform int u_view_proxy = 0;
uniform vec4 u_far_lot_range = vec4(0.0); // Focus XZ, mesh-to-atlas start, end.

varying vec3 facade_color;
varying vec2 facade_m;
varying flat float roof;
varying vec3 local_face;
varying flat float lod_opacity;
varying flat float far_lot_fade;

void vertex() {
	facade_color = pow(COLOR.rgb, vec3(2.2));
	if (u_view_proxy > 0 && abs(NORMAL.y) < 0.5) {
		vec3 to_camera = CAMERA_POSITION_WORLD - MODEL_MATRIX[3].xyz;
		vec2 camera_side = vec2(dot(to_camera, normalize(MODEL_MATRIX[0].xyz)),
				dot(to_camera, normalize(MODEL_MATRIX[2].xyz)));
		if (u_view_proxy == 1 && abs(camera_side.x) > abs(camera_side.y)) {
			VERTEX.xz = vec2(VERTEX.z, -VERTEX.x);
			NORMAL.xz = vec2(NORMAL.z, -NORMAL.x);
		}
		if (dot(NORMAL.xz, camera_side) < 0.0) {
			VERTEX.xz = -VERTEX.xz;
			NORMAL.xz = -NORMAL.xz;
		}
	}
	// World-sized storeys measured from the building's base stay stable across rebases.
	float along_m = abs(NORMAL.x) > 0.5 ? VERTEX.z * length(MODEL_MATRIX[2].xyz)
			: VERTEX.x * length(MODEL_MATRIX[0].xyz);
	facade_m = vec2(along_m, (MODEL_MATRIX * vec4(VERTEX, 0.0)).y);
	roof = abs(NORMAL.y);
	local_face = VERTEX;
	lod_opacity = COLOR.a;
	far_lot_fade = 0.0;
	if (u_view_proxy > 0 && u_far_lot_range.w > u_far_lot_range.z) {
		float distance_to_focus = distance(MODEL_MATRIX[3].xz, u_far_lot_range.xy);
		far_lot_fade = smoothstep(u_far_lot_range.z, u_far_lot_range.w, distance_to_focus);
	}
	VERTEX.y *= mix(1.0, 0.05, u_surface_blend) * (1.0 - far_lot_fade);
}

void fragment() {
	if (far_lot_fade >= 1.0) {
		discard;
	}
	if (u_crossfade_lod && lod_opacity < 1.0 && gigant_city_dither(FRAGCOORD.xy) >= lod_opacity) {
		discard;
	}
	if (u_surface_blend > 0.0 && gigant_city_dither(FRAGCOORD.xy) < u_surface_blend) {
		discard;
	}
	vec2 grid = facade_m / (u_authored_facade ? vec2(2.65, 2.85) : vec2(3.8, 3.1));
	vec2 width = fwidth(grid);
	vec2 edge = clamp(width * 0.5, vec2(0.03), vec2(0.16));
	vec2 half_window = vec2(0.31, 0.16);
	vec2 window = 1.0 - smoothstep(half_window - edge, half_window + edge, abs(fract(grid) - 0.5));
	float detail = 1.0 - smoothstep(0.18, 0.6, max(width.x, width.y));
	float wall = mix(0.65, 0.96 - 0.20 * window.x * window.y * detail, smoothstep(0.0, 0.18, facade_m.y));
	vec3 painted = facade_color * mix(wall, 0.62, roof);
	if (u_authored_facade) {
		float sill = smoothstep(0.17, 0.25, abs(fract(grid.y) - 0.1));
		vec3 plaster = gigant_city_plaster(facade_color);
		plaster *= mix(0.88, 1.0, sill);
		float glazing = window.x * window.y * detail * smoothstep(0.08, 0.24, facade_m.y);
		vec3 facade = mix(plaster, GIGANT_CITY_GLAZING, glazing * 0.82);
		facade *= mix(0.58, 1.0, smoothstep(0.0, 0.48, facade_m.y));
		float eave = smoothstep(0.87, 0.96, local_face.y);
		facade = mix(facade, facade_color * 0.82, eave);
		vec2 rooftop = abs(local_face.xz);
		float parapet = smoothstep(0.40, 0.49, max(rooftop.x, rooftop.y));
		vec3 covering = mix(facade_color * 0.88, plaster * 0.88, parapet * 0.52);
		float vent = 1.0 - smoothstep(0.105, 0.158,
				max(abs(local_face.x - 0.15), abs(local_face.z + 0.13) * 1.36));
		covering = mix(covering, facade_color * 0.44, vent * detail * 0.45);
		painted = mix(facade, covering, roof);
	}
	painted = mix(painted, facade_color * vec3(0.91, 0.83, 0.72), far_lot_fade);
	ALBEDO = mix(painted, vec3(0.270, 0.240, 0.198), u_surface_blend);
	ROUGHNESS = 0.96;
}
