shader_type spatial;
#include "res://assets/shaders/gigant_sky_color.gdshaderinc"
#include "res://assets/shaders/gigant_city_surface_transition.gdshaderinc"
#include "res://assets/shaders/gigant_footprint.gdshaderinc"
// Heights and the ground mask use the same world-cell torus. The ground
// mask is reconstructed after seam morphing; Vulkan linear repeat handles
// interpolation between physical slots 128 and 0 on both renderers.

render_mode cull_back, diffuse_lambert, specular_disabled;

uniform sampler2D u_height : filter_nearest, repeat_disable; // R32F 129x129 toroidal 存储
uniform bool u_authored_city_surface = false;
uniform sampler2D u_city_color_atlas : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform vec4 u_city_atlas_sites[9];
uniform int u_city_site_count = 0;
uniform float u_city_color_blend = 0.0;
uniform sampler2D u_surface_mask : filter_linear, repeat_enable; // RGBA8 129x129 (R:路网 G:城市硬化 B:河谷浅滩 A:接触压面覆盖)
uniform sampler2D u_relief : filter_nearest, repeat_disable; // R32F 129x129 丘陵与山脊的起伏量（与高度同址）
uniform float u_relief_scale = 1.0; // 观察高度越高，几何起伏越小；破坏深度不参与
uniform vec2 u_relief_focus = vec2(0.0); // 保留完整起伏的近域中心（局部场景 XZ）
uniform vec2 u_relief_range = vec2(0.0, 1.0); // 近域内径 / 外径（米）
uniform vec2 u_inv_s;   // 1 / s_L（2 的幂，每级常量）
uniform vec2 u_inv_129; // 1 / 129（每级常量）
uniform vec2 u_wrap;    // 窗口起点 mod 129 ∈ [0,128]（每级常量；toroidal 寻址）
uniform vec2 u_inner_shift = vec2(0.0);
uniform float u_skirt_scale = 1.0;
uniform bool u_has_finer = false;
uniform bool u_has_coarser = false;
uniform vec2 u_finer_wrap;
uniform sampler2D u_finer_height : filter_nearest, repeat_disable;
uniform sampler2D u_coarser_surface : filter_linear, repeat_enable;
uniform vec2 u_coarser_wrap;
uniform vec2 u_coarser_bias;
uniform float u_spacing = 1.0;
uniform vec2 u_macro_center;
uniform float u_macro_blend = 0.0;
uniform float u_horizon_far = 0.0;
uniform sampler2D u_regional_map : filter_linear, repeat_disable;
uniform vec2 u_regional_center;
uniform float u_regional_extent = 0.0;
uniform sampler2D u_giant_shadow : filter_linear, repeat_disable;
uniform vec3 u_shadow_center;
uniform vec3 u_shadow_u;
uniform vec3 u_shadow_v;
uniform float u_shadow_strength = 0.0;
uniform sampler2D u_finer_relief : filter_nearest, repeat_disable;

uniform vec3 u_layer0_albedo; // 荒野河谷草甸
uniform vec3 u_layer1_albedo; // 丘陵台地坡面
uniform vec3 u_layer2_albedo; // 山脊岩（高海拔/陡坡）
uniform vec3 u_layer3_albedo; // 道路沥青主色
uniform vec3 u_urban_albedo; // 城市水泥硬化基底
uniform vec3 u_river_sand_albedo; // 浅滩砂砾岸线
uniform vec3 u_river_water_albedo; // 浅滩河水
uniform vec4 u_layer3_control; // x: 路网强度 y: CraterStamp z: 城市硬化强度 w: 河谷浅滩强度

varying float v_height;
varying vec3 v_world;
varying vec2 v_grid;
varying vec3 v_normal;

vec2 height_uv(vec2 cell) {
	return (mod(clamp(cell, vec2(0.0), vec2(128.0)) + u_wrap, 129.0) + 0.5) * u_inv_129;
}

float flattened_height(vec2 cell, float flatten) {
	vec2 uv = height_uv(cell);
	return texture(u_height, uv).r - texture(u_relief, uv).r * flatten;
}

vec4 ground_mask(vec2 grid, vec2 wrap, sampler2D mask) {
	vec2 uv = (mod(clamp(grid, vec2(0.0), vec2(128.0)) + wrap, 129.0) + 0.5) * u_inv_129;
	return textureLod(mask, uv, 0.0);
}

float hash_cell(vec2 cell) {
	vec3 p = fract(vec3(cell.xyx) * vec3(0.1031, 0.1030, 0.0973));
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

float field(vec2 world, float wavelength, vec2 salt) {
	vec2 grid = world / wavelength;
	vec2 cell = floor(grid);
	vec2 f = fract(grid);
	f = f * f * (3.0 - 2.0 * f);
	float period = 4194304.0 / wavelength;
	return mix(mix(hash_cell(mod(cell, period) + salt), hash_cell(mod(cell + vec2(1, 0), period) + salt), f.x),
			mix(hash_cell(mod(cell + vec2(0, 1), period) + salt), hash_cell(mod(cell + 1.0, period) + salt), f.x), f.y);
}

void vertex() {
	vec2 k = VERTEX.xz * u_inv_s + 64.0;
	vec2 slot = mod(k + u_wrap, 129.0);
	vec2 uv = (slot + 0.5) * u_inv_129;

	float h = texture(u_height, uv).r;
	float relief = texture(u_relief, uv).r;
	vec2 from_center = abs(k - 64.0);
	float edge = max(from_center.x, from_center.y);
	// Move only the four cells next to the finer ring's inner seam.
	vec2 seam_shift = u_inner_shift * clamp((36.0 - edge) / 4.0, 0.0, 1.0);
	if (u_has_finer && edge == 32.0) {
		// The inner ring and fine patch share the same world positions.
		vec2 fine_k = 2.0 * (k - 32.0);
		vec2 finer_uv = (mod(fine_k + u_finer_wrap, 129.0) + 0.5) * u_inv_129;
		h = texture(u_finer_height, finer_uv).r;
		relief = texture(u_finer_relief, finer_uv).r;
	} else if (u_has_coarser && edge == 64.0) {
		// The extra fine edge vertices lie on the matching coarse edge.
		vec2 odd = mod(k, 2.0);
		if (odd.x + odd.y > 0.0) {
			vec2 uv_a = (mod(k - odd + u_wrap, 129.0) + 0.5) * u_inv_129;
			vec2 uv_b = (mod(k + odd + u_wrap, 129.0) + 0.5) * u_inv_129;
			h = 0.5 * (texture(u_height, uv_a).r + texture(u_height, uv_b).r);
			relief = 0.5 * (texture(u_relief, uv_a).r + texture(u_relief, uv_b).r);
		}
	} else if (seam_shift.x + seam_shift.y > 0.0) {
		// Resample the coarse triangle at the moved vertex.
		vec2 fraction = seam_shift * u_inv_s;
		float major = max(fraction.x, fraction.y);
		float minor = min(fraction.x, fraction.y);
		vec2 axis = fraction.x >= fraction.y ? vec2(1.0, 0.0) : vec2(0.0, 1.0);
		vec2 uv_axis = (mod(slot + axis, 129.0) + 0.5) * u_inv_129;
		vec2 uv_diagonal = (mod(slot + 1.0, 129.0) + 0.5) * u_inv_129;
		h = h * (1.0 - major) + texture(u_height, uv_axis).r * (major - minor)
				+ texture(u_height, uv_diagonal).r * minor;
		relief = relief * (1.0 - major) + texture(u_relief, uv_axis).r * (major - minor)
				+ texture(u_relief, uv_diagonal).r * minor;
	}
	// Hill and ridge relief fades with the observation height (ADR-20 表现层附录 §2).
	// Footprint depth lives in the height texel and keeps its full size.
	vec2 world_xz = (MODEL_MATRIX * vec4(VERTEX.x + seam_shift.x, 0.0, VERTEX.z + seam_shift.y, 1.0)).xz;
	float from_focus = distance(world_xz, u_relief_focus);
	float flatten = (1.0 - u_relief_scale * (1.0 - 0.74 * u_macro_blend)) * smoothstep(u_relief_range.x, u_relief_range.y, from_focus);
	h -= relief * flatten;

	// Central differences at world-grid neighbours, one-sided at window limits.
	// Let raster interpolation smooth the normals across all triangles.
	vec2 step_x = vec2(1.0, 0.0);
	vec2 step_z = vec2(0.0, 1.0);
	float dx = flattened_height(k - step_x, flatten) - flattened_height(k + step_x, flatten);
	float dz = flattened_height(k - step_z, flatten) - flattened_height(k + step_z, flatten);
	vec2 span = min(k + 1.0, 128.0) - max(k - 1.0, 0.0);
	v_normal = normalize(vec3(dx / span.x, u_spacing, dz / span.y));

	VERTEX.y = VERTEX.y * u_skirt_scale + h;
	VERTEX.xz += seam_shift;
	v_height = h;
	v_grid = VERTEX.xz * u_inv_s + 64.0;
	v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

// 4) 16x16 @4m 路网（R 通道 * u_layer3_control.x）：深槽桥面交点保持河水穿行桥下
// Each ring shades roads with its own u_spacing (adjacent levels are exactly x2),
// so the seam needs both rings' results, not a blend of the two coverage masks.
// Returns rgb = road colour, a = road coverage weight.
vec4 road_shading(float coverage_r, float spacing, float sea, float river_raw, float atlas_weight) {
	float road_raw = coverage_r * u_layer3_control.x * (1.0 - sea);
	road_raw *= (1.0 - smoothstep(0.34, 0.56, river_raw));
	float curb_w = smoothstep(0.10, 0.42, road_raw);
	float asphalt_w = smoothstep(0.42, 0.78, road_raw);
	float regional = max(u_macro_blend, max(atlas_weight, smoothstep(8.0, 40.0, spacing)));
	vec3 regional_road = u_authored_city_surface ? vec3(0.12, 0.14, 0.15) : vec3(0.385, 0.378, 0.352);
	vec3 road_col = mix(mix(u_urban_albedo * 0.65, u_layer3_albedo, asphalt_w), regional_road, regional);
	float regional_coverage = min(road_raw * 0.76, 0.55);
	if (u_authored_city_surface) {
		regional_coverage = max(regional_coverage, smoothstep(0.28, 0.68, road_raw) * 0.82);
	}
	return vec4(road_col, mix(curb_w, regional_coverage, regional));
}

vec4 city_color_detail(vec2 position, float camera_distance, float regional_blend) {
	const vec2 half_period = vec2(2286.0, 1221.0);
	float weight = 0.0;
	vec2 atlas_uv = vec2(0.0);
	for (int i = 0; i < u_city_site_count; ++i) {
		vec4 site = u_city_atlas_sites[i];
		vec2 relative = position - site.xy;
		vec2 to_edge = abs(relative) - half_period;
		float edge = min(max(to_edge.x, to_edge.y), length(relative) - site.z);
		float coverage = 1.0 - smoothstep(-45.0, 105.0, edge);
		if (coverage > weight) {
			atlas_uv = relative / (2.0 * half_period) + 0.5;
			weight = coverage;
			if (weight >= 0.999) {
				break;
			}
		}
	}
	// Gradients come from position, so mip choice is continuous across
	// tile repeats, branch boundaries, and the clipmap rings.
	vec2 dx = dFdx(position) / (2.0 * half_period);
	vec2 dy = dFdy(position) / (2.0 * half_period);
	vec4 detail = textureGrad(u_city_color_atlas, atlas_uv, dx, dy);
	float roof_mask = smoothstep(0.48, 0.82, detail.a);
	float distance_weight = gigant_city_surface_distance(camera_distance);
	float roof_weight = max(u_city_color_blend, distance_weight);
	float asphalt = (1.0 - smoothstep(0.04, 0.25, detail.a)) * (1.0 - u_city_color_blend);
	float ground_weight = mix(0.94, 1.0, asphalt) * (1.0 - roof_mask * (1.0 - roof_weight));
	vec3 road_color = mix(detail.rgb, vec3(0.105, 0.126, 0.140), asphalt * 0.68);
	return vec4(road_color, weight * mix(ground_weight, 1.0, u_city_color_blend) * (1.0 - regional_blend));
}

void fragment() {
	float horizon = 0.0;
	if (u_horizon_far > 0.0) {
		horizon = smoothstep(0.61, 0.98, -VERTEX.z / u_horizon_far);
	} else if (u_horizon_far < 0.0) {
		// Human observer looking at a giant beyond its normal terrain depth.
		// Use the guaranteed circle inside the coarse square, with the same sky
		// at every point around the edge instead of exposing a rectangular seam.
		float radial = distance(v_world.xz, CAMERA_POSITION_WORLD.xz) / -u_horizon_far;
		horizon = smoothstep(0.89, 0.99, radial);
	}
	// The last ground pixels emit exactly the background sky in the same ray
	// direction. Both are tone-mapped by the same world viewport.
	if (horizon > 0.0) {
		EMISSION = gigant_sky_color(normalize(v_world - CAMERA_POSITION_WORLD)) * horizon;
	}
	vec3 world_n = normalize(v_normal);
	vec4 surface = ground_mask(v_grid, u_wrap, u_surface_mask);
	// Keep both rings' road coverage before the mask blend: the parent ring samples
	// roads at half the spacing, so its own coverage must shade the seam region.
	float fine_road = surface.r;
	float parent_road = fine_road;
	float road_seam = 0.0;
	if (u_has_coarser) {
		vec2 edge = abs(v_grid - 64.0);
		float seam = smoothstep(54.0, 64.0, max(edge.x, edge.y));
		if (seam > 0.0) {
			vec2 parent_grid = v_grid * 0.5 + 32.0 + u_coarser_bias;
			vec4 parent_surface = ground_mask(parent_grid, u_coarser_wrap, u_coarser_surface);
			parent_road = parent_surface.r;
			surface = mix(surface, parent_surface, seam);
			road_seam = seam;
		}
	}

	// 1) 基础荒野/坡地/山脊层次（避免高海拔城区整体饱和成岩石灰）
	float band = clamp((v_height + 16.0) / 140.0, 0.0, 1.0);
	float steep = smoothstep(0.16, 0.45, 1.0 - world_n.y);
	float peak_rock = smoothstep(145.0, 225.0, v_height);
	float rock = max(steep, peak_rock);
	vec3 ground = mix(u_layer0_albedo, u_layer1_albedo, band);
	vec3 albedo = mix(ground, u_layer2_albedo, rock);

	// 2) 浅滩河谷（B 通道 * u_layer3_control.w）：岸线砂砾 -> 浅水
	float river_fade = 1.0 - u_macro_blend;
	float river_raw = surface.b * u_layer3_control.w * river_fade * river_fade;
	float sea = 0.0;
	if (u_macro_blend > 0.001) {
		vec2 world = u_macro_center + (v_grid - 64.0) * u_spacing;
		vec2 geography = world + vec2(262144.0, -327680.0);
		float continent = 0.72 * field(geography, 131072.0, vec2(17, 4))
				+ 0.21 * field(geography, 32768.0, vec2(59, 83))
				+ 0.07 * field(geography, 8192.0, vec2(101, 35));
		float coast = 1.0 - smoothstep(0.396, 0.414, continent);
		float ocean = 1.0 - smoothstep(0.27, 0.402, continent);
		float land_cover = field(geography, 8192.0, vec2(3, 78));
		vec3 land = mix(vec3(0.062, 0.129, 0.071), vec3(0.219, 0.225, 0.124), land_cover * 0.68 + 0.32 * continent);
		vec3 shore = mix(land, vec3(0.227, 0.220, 0.141), 1.0 - smoothstep(0.405, 0.432, continent));
		vec3 sea_color = mix(vec3(0.046, 0.193, 0.220), vec3(0.020, 0.091, 0.164), ocean);
		albedo = mix(albedo, mix(shore, sea_color, coast), u_macro_blend);
		sea = coast * u_macro_blend;

		float drainage = field(geography, 32768.0, vec2(41, 117))
				+ 0.10 * field(geography, 8192.0, vec2(61, 27));
		float channel = 1.0 - smoothstep(0.002, 0.010, abs(drainage - 0.56));
		float watershed = smoothstep(0.24, 0.52, field(geography, 65536.0, vec2(42, 11)));
		river_raw = max(river_raw, channel * watershed * (1.0 - coast) * u_macro_blend * 0.76);
	}
	float bank_w = smoothstep(0.06, 0.34, river_raw);
	float water_w = smoothstep(0.36, 0.72, river_raw);
	vec3 river_col = mix(u_river_sand_albedo, u_river_water_albedo, water_w);
	albedo = mix(albedo, river_col, bank_w);

	// The regional map holds roads and settlements independently of geometric LOD.
	float atlas_weight = 0.0;
	if (u_regional_extent > 0.0) {
		float distance_weight = smoothstep(9000.0, 24000.0, length(VERTEX));
		vec2 atlas_uv = (v_world.xz - u_regional_center) / u_regional_extent + 0.5;
		vec2 edge = abs(atlas_uv - 0.5);
		atlas_weight = distance_weight * (1.0 - smoothstep(0.36, 0.49, max(edge.x, edge.y)));
		if (atlas_weight > 0.0) {
			vec2 atlas = textureLod(u_regional_map, atlas_uv, 0.0).rg;
			surface.rg = mix(surface.rg, atlas, atlas_weight);
			// Both rings share the same regional road value and weight.
			fine_road = mix(fine_road, atlas.r, atlas_weight);
			parent_road = mix(parent_road, atlas.r, atlas_weight);
		}
	}
	NORMAL = normalize((VIEW_MATRIX * vec4(mix(world_n, vec3(0.0, 1.0, 0.0), sea * 0.96), 0.0)).xyz);

	// 3) 城市水泥硬化区（G 通道 * u_layer3_control.z）：避开深水河槽
	float settlement = surface.g;
	vec3 roof_color = mix(u_urban_albedo, vec3(0.322, 0.279, 0.244), max(atlas_weight, u_macro_blend));
	if (u_authored_city_surface) {
		float roof_mask = smoothstep(0.18, 0.38, settlement) * (1.0 - smoothstep(0.59, 0.78, settlement));
		vec3 paved = mix(roof_color, vec3(0.41, 0.37, 0.29), 0.47);
		vec3 roofs = mix(vec3(0.22, 0.22, 0.21), vec3(0.45, 0.31, 0.20), smoothstep(0.39, 0.65, settlement));
		roof_color = mix(paved, roofs, roof_mask);
		settlement = smoothstep(0.08, 0.28, settlement);
	}
	float urban_w = settlement * u_layer3_control.z * (1.0 - max(water_w, sea));
	albedo = mix(albedo, roof_color, urban_w * 0.94);

	// 4) 16x16 @4m 路网（R 通道 * u_layer3_control.x）：深槽桥面交点保持河水穿行桥下
	float road_raw = surface.r * u_layer3_control.x * (1.0 - sea);
	road_raw *= (1.0 - smoothstep(0.34, 0.56, river_raw));
	float curb_w = smoothstep(0.10, 0.42, road_raw);
	// The fine ring shades with its own spacing; past the seam the parent ring's own
	// spacing (x2) must own the road, so blend the shaded results, not the masks.
	vec4 fine_layer = road_shading(fine_road, u_spacing, sea, river_raw, atlas_weight);
	vec3 albedo_fine = mix(albedo, fine_layer.rgb, fine_layer.a);
	if (road_seam > 0.0) {
		vec4 coarse_layer = road_shading(parent_road, u_spacing * 2.0, sea, river_raw, atlas_weight);
		vec3 albedo_coarse = mix(albedo, coarse_layer.rgb, coarse_layer.a);
		albedo = mix(albedo_fine, albedo_coarse, road_seam);
	} else {
		albedo = albedo_fine;
	}

	if (u_city_site_count > 0) {
		vec4 city_detail = city_color_detail(v_world.xz, distance(v_world.xz, CAMERA_POSITION_WORLD.xz), atlas_weight);
		// Retain the warm pavement from the layout under the outdoor skylight.
		albedo = mix(albedo, city_detail.rgb * vec3(0.91, 0.83, 0.72), city_detail.a);
		vec3 map_normal = (VIEW_MATRIX * vec4(0.0, 1.0, 0.0, 0.0)).xyz;
		NORMAL = normalize(mix(NORMAL, map_normal, city_detail.a * u_city_color_blend * 0.28));
	}

	// Replace every surface layer inside the contact. Feather the exposed soil
	// where the filtered texel is only partly covered.
	float coverage = surface.a * clamp(u_layer3_control.y, 0.0, 1.0);
	float soil = smoothstep(0.04, 0.50, coverage);
	vec2 soil_world = u_macro_center + (v_grid - 64.0) * u_spacing;
	float metres_per_pixel = max(fwidth(soil_world.x), fwidth(soil_world.y));
	vec4 mark = vec4(0.0);
	if (u_footprint_enabled && u_layer3_control.y > 0.0) {
		float inside = 0.0;
		mark = footprint_surface(v_world.xz, v_grid, metres_per_pixel, inside);
		soil = max(soil, inside);
	}
	if (soil > 0.0) {
		vec3 turned = mix(vec3(0.224, 0.160, 0.102), vec3(0.151, 0.101, 0.065), coverage);
		float clods = (field(soil_world, 4.0, vec2(67, 19)) - 0.5) * (1.0 - smoothstep(0.8, 2.4, metres_per_pixel));
		float grains = (field(soil_world, 0.5, vec2(3, 53)) - 0.5) * (1.0 - smoothstep(0.10, 0.30, metres_per_pixel));
		float exposed = 0.75 + 0.25 * smoothstep(0.17, 0.47, 1.0 - world_n.y);
		albedo = mix(albedo, turned * exposed * (1.0 + 0.34 * clods + 0.28 * grains), soil);
		NORMAL = normalize(mix(NORMAL, (VIEW_MATRIX * vec4(world_n, 0.0)).xyz, soil));
	}
	albedo = mix(albedo, mark.rgb, mark.a);
	if (u_shadow_strength > 0.001) {
		vec3 rel = v_world - u_shadow_center;
		vec2 uv = vec2(dot(rel, u_shadow_u), dot(rel, u_shadow_v)) + 0.5;
		if (all(greaterThan(uv, vec2(0.005))) && all(lessThan(uv, vec2(0.995)))) {
			float shadow = textureLod(u_giant_shadow, uv, 0.0).a;
			albedo *= 1.0 - u_shadow_strength * shadow;
		}
	}
	ALBEDO = albedo * (1.0 - horizon);
	ROUGHNESS = mix(0.94, 0.32, max(sea, water_w * (1.0 - curb_w)) * (1.0 - soil));
}
