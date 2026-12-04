shader_type spatial;
#include "res://assets/shaders/gigant_city_facade.gdshaderinc"
#include "res://assets/shaders/gigant_city_surface_transition.gdshaderinc"
render_mode diffuse_lambert, specular_disabled;

uniform sampler2D kenney_texture : source_color, filter_nearest;
uniform bool u_mid_lod = false;
uniform vec4 u_building_shadow_zone = vec4(0.0); // Actor XZ, fade start, fade end.

varying vec3 roof_tint;
varying float roof_surface;
varying flat float lod_opacity;
varying flat float shadow_coverage;

void vertex() {
	roof_tint = pow(COLOR.rgb, vec3(2.2));
	roof_surface = smoothstep(0.37, 0.74, NORMAL.y) * smoothstep(0.43, 0.63, UV2.x);
	lod_opacity = COLOR.a;
	shadow_coverage = 1.0;
	if (IN_SHADOW_PASS && u_building_shadow_zone.w > u_building_shadow_zone.z) {
		float distance_to_actor = distance(MODEL_MATRIX[3].xz, u_building_shadow_zone.xy);
		shadow_coverage = 1.0 - smoothstep(u_building_shadow_zone.z, u_building_shadow_zone.w, distance_to_actor);
	}
}

void fragment() {
	if (IN_SHADOW_PASS && shadow_coverage < 1.0 && gigant_city_dither(FRAGCOORD.xy) >= shadow_coverage) {
		discard;
	}
	if (lod_opacity < 1.0) {
		float threshold = gigant_city_dither(FRAGCOORD.xy);
		if (u_mid_lod ? threshold < 1.0 - lod_opacity : threshold >= lod_opacity) {
			discard;
		}
	}
	vec3 original = texture(kenney_texture, UV).rgb;
	float lightness = dot(original, vec3(0.2126, 0.7152, 0.0722));
	float masonry = smoothstep(0.06, 0.72, lightness);
	vec3 plaster = gigant_city_plaster(roof_tint);
	vec3 shade = mix(GIGANT_CITY_GLAZING, plaster, 0.23);
	vec3 facade = mix(mix(shade, plaster, masonry), original, 0.24);
	vec3 roof = mix(original, roof_tint * mix(0.86, 1.07, lightness), 0.88);
	ALBEDO = mix(facade, roof, roof_surface);
	ROUGHNESS = 0.91;
}
