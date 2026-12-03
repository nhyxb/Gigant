#include "gigant_profile.h"

#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/json.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>

#include <cmath>

using namespace godot;

bool GigantQualityProfile::load_from_file(const String &p_path) {
	errors.clear();
	loaded = false;
	path = p_path;

	if (!FileAccess::file_exists(p_path)) {
		_err(String("profile file not found: ") + p_path);
		return false;
	}
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	if (f.is_null()) {
		_err(String("profile file cannot be opened: ") + p_path);
		return false;
	}
	const String text = f->get_as_text();
	f->close();

	Ref<JSON> json;
	json.instantiate();
	const Error parse_err = json->parse(text);
	if (parse_err != OK) {
		_err(String("profile JSON parse error (") + itos((int64_t)parse_err) + String("): ")
				+ json->get_error_message() + String(" @line ") + itos(json->get_error_line()));
		return false;
	}
	const Variant root = json->get_data();
	if (root.get_type() != Variant::DICTIONARY) {
		_err("profile JSON root is not an object");
		return false;
	}
	return _validate_and_store(root);
}

bool GigantQualityProfile::load_from_dictionary(const Dictionary &p_data) {
	errors.clear();
	loaded = false;
	path = "<dictionary>";
	return _validate_and_store(p_data);
}

bool GigantQualityProfile::_validate_and_store(const Dictionary &p_data) {
	const auto has_num = [&](const Dictionary &d, const char *k) -> bool {
		return d.has(k) && (d[k].get_type() == Variant::INT || d[k].get_type() == Variant::FLOAT);
	};
	// JSON 数字经 Godot JSON 解析一律为 double（Godot 4 行为）：整数字段接受整数值的 FLOAT，
	// 非整数值拒绝（下游 get_int 走 double→int64 显式转换）。
	const auto has_int = [&](const Dictionary &d, const char *k) -> bool {
		if (!d.has(k)) {
			return false;
		}
		const Variant &v = d[k];
		if (v.get_type() == Variant::INT) {
			return true;
		}
		if (v.get_type() == Variant::FLOAT) {
			const double f = static_cast<double>(v);
			return std::floor(f) == f && std::isfinite(f);
		}
		return false;
	};
	const auto get_num = [&](const Dictionary &d, const char *k) -> double {
		return static_cast<double>(d[k]);
	};
	const auto get_int = [&](const Dictionary &d, const char *k) -> int64_t {
		return static_cast<int64_t>(d[k]);
	};

	// ---- 顶层标识 ----
	if (!has_int(p_data, "profile_version") || get_int(p_data, "profile_version") != SCHEMA_VERSION) {
		_err("profile_version must be 1");
	}
	if (!p_data.has("platform") || p_data["platform"].get_type() != Variant::STRING) {
		_err("platform (String) missing");
	}
	if (!p_data.has("renderer") || p_data["renderer"].get_type() != Variant::STRING) {
		_err("renderer (String) missing");
	}
	// ---- 调度参数 ----
	if (!has_int(p_data, "background_threads_max")) {
		_err("background_threads_max (int) missing");
	}
	if (!has_int(p_data, "lru_chunk_cache_max")) {
		_err("lru_chunk_cache_max (int) missing");
	}
	// ---- 四套半径 ----
	Dictionary rings;
	if (p_data.has("rings") && p_data["rings"].get_type() == Variant::DICTIONARY) {
		rings = p_data["rings"];
	}
	if (rings.is_empty()) {
		_err("rings (object) missing or empty");
	} else {
		if (!has_num(rings, "physics_radius_m")) {
			_err("rings.physics_radius_m (number) missing");
		}
		if (!has_num(rings, "s0_fine_render_radius_m")) {
			_err("rings.s0_fine_render_radius_m (number) missing");
		}
		if (!has_num(rings, "s1_far_lod_radius_m")) {
			_err("rings.s1_far_lod_radius_m (number) missing");
		}
		if (!has_num(rings, "s2_roaming_base_radius_m")) {
			_err("rings.s2_roaming_base_radius_m (number) missing");
		}
	}
	// ---- 阴影 / 雾效 / 贴花预算 ----
	Dictionary shadow;
	if (p_data.has("shadow") && p_data["shadow"].get_type() == Variant::DICTIONARY) {
		shadow = p_data["shadow"];
	}
	if (shadow.is_empty()) {
		_err("shadow (object) missing or empty");
	} else {
		if (!shadow.has("enabled") || shadow["enabled"].get_type() != Variant::BOOL) {
			_err("shadow.enabled (bool) missing");
		}
		if (!has_num(shadow, "max_distance_m")) {
			_err("shadow.max_distance_m (number) missing");
		}
		if (!has_int(shadow, "cascades")) {
			_err("shadow.cascades (int) missing");
		}
	}
	Dictionary fog;
	if (p_data.has("fog") && p_data["fog"].get_type() == Variant::DICTIONARY) {
		fog = p_data["fog"];
	}
	if (fog.is_empty()) {
		_err("fog (object) missing or empty");
	} else {
		if (!fog.has("mode") || fog["mode"].get_type() != Variant::STRING) {
			_err("fog.mode (String) missing");
		}
		if (!fog.has("volumetric_enabled") || fog["volumetric_enabled"].get_type() != Variant::BOOL) {
			_err("fog.volumetric_enabled (bool) missing");
		}
		if (!has_num(fog, "density")) {
			_err("fog.density (number) missing");
		}
		if (!has_num(fog, "max_distance_m")) {
			_err("fog.max_distance_m (number) missing");
		}
	}
	Dictionary decals;
	if (p_data.has("decals") && p_data["decals"].get_type() == Variant::DICTIONARY) {
		decals = p_data["decals"];
	}
	if (decals.is_empty()) {
		_err("decals (object) missing or empty");
	} else {
		if (!has_int(decals, "max_on_screen")) {
			_err("decals.max_on_screen (int) missing");
		}
		if (!has_num(decals, "near_max_radius_m")) {
			_err("decals.near_max_radius_m (number) missing");
		}
	}

	// Optional presentation budgets. Absent fields keep the desktop defaults.
	Dictionary effects;
	if (p_data.has("effects") && p_data["effects"].get_type() == Variant::DICTIONARY) {
		effects = p_data["effects"];
	}
	if (effects.has("debris_per_impact") && !has_int(effects, "debris_per_impact")) {
		_err("effects.debris_per_impact must be an integer");
	}
	if (effects.has("dust_per_impact") && !has_int(effects, "dust_per_impact")) {
		_err("effects.dust_per_impact must be an integer");
	}
	if (effects.has("particle_capacity_scale") && !has_int(effects, "particle_capacity_scale")) {
		_err("effects.particle_capacity_scale must be an integer");
	}
	if (effects.has("footprint_cells") && !has_int(effects, "footprint_cells")) {
		_err("effects.footprint_cells must be an integer");
	}
	if (effects.has("palette_ring_radius_m") && !has_num(effects, "palette_ring_radius_m")) {
		_err("effects.palette_ring_radius_m must be a number");
	}

	if (!errors.is_empty()) {
		return false;
	}

	// ---- 值域校验（ADR-15 §2.2 合同）----
	profile_version = get_int(p_data, "profile_version");
	platform = p_data["platform"];
	renderer = p_data["renderer"];
	background_threads_max = get_int(p_data, "background_threads_max");
	lru_chunk_cache_max = get_int(p_data, "lru_chunk_cache_max");
	physics_radius_m = get_num(rings, "physics_radius_m");
	s0_radius_m = get_num(rings, "s0_fine_render_radius_m");
	s1_radius_m = get_num(rings, "s1_far_lod_radius_m");
	s2_base_radius_m = get_num(rings, "s2_roaming_base_radius_m");
	shadow_enabled = shadow["enabled"];
	shadow_max_distance_m = get_num(shadow, "max_distance_m");
	shadow_cascades = get_int(shadow, "cascades");
	fog_mode = fog["mode"];
	fog_volumetric = fog["volumetric_enabled"];
	fog_density = get_num(fog, "density");
	fog_max_distance_m = get_num(fog, "max_distance_m");
	decal_max_on_screen = get_int(decals, "max_on_screen");
	decal_near_max_radius_m = get_num(decals, "near_max_radius_m");
	effect_debris_per_impact = has_int(effects, "debris_per_impact") ? get_int(effects, "debris_per_impact") : 72;
	effect_dust_per_impact = has_int(effects, "dust_per_impact") ? get_int(effects, "dust_per_impact") : 48;
	effect_particle_capacity_scale = has_int(effects, "particle_capacity_scale")
			? get_int(effects, "particle_capacity_scale") : 4;
	footprint_cell_budget = has_int(effects, "footprint_cells") ? get_int(effects, "footprint_cells") : 12288;
	palette_ring_radius_m = has_num(effects, "palette_ring_radius_m")
			? get_num(effects, "palette_ring_radius_m") : 1024.0;

	if (background_threads_max < 1 || background_threads_max > 8) {
		_err("background_threads_max must be within [1, 8]");
	}
	if (lru_chunk_cache_max < 16) {
		_err("lru_chunk_cache_max must be >= 16");
	}
	if (physics_radius_m < 128.0 || physics_radius_m > 256.0) {
		_err("rings.physics_radius_m must be within [128, 256] m (design doc §三.1)");
	}
	if (s0_radius_m < 256.0) {
		_err("rings.s0_fine_render_radius_m must be >= 256 m");
	}
	if (s1_radius_m < 2048.0 || s1_radius_m > 8192.0) {
		_err("rings.s1_far_lod_radius_m must be within [2048, 8192] m (2-8 km, design doc §三.1)");
	}
	if (s2_base_radius_m < 512.0) {
		_err("rings.s2_roaming_base_radius_m must be >= 512 m");
	}
	if (shadow_max_distance_m < 0.0 || shadow_cascades < 0) {
		_err("shadow budget must be non-negative");
	}
	if (fog_max_distance_m < 0.0 || fog_density < 0.0) {
		_err("fog budget must be non-negative");
	}
	if (decal_max_on_screen < 0 || decal_near_max_radius_m < 0.0) {
		_err("decal budget must be non-negative");
	}
	if (effect_debris_per_impact < 0 || effect_dust_per_impact < 0 ||
			effect_particle_capacity_scale < 1 || effect_particle_capacity_scale > 64) {
		_err("effects particle counts must be non-negative and the capacity scale within [1, 64]");
	}
	if (footprint_cell_budget < 256 || footprint_cell_budget > 65536) {
		_err("effects.footprint_cells must be within [256, 65536]");
	}
	if (palette_ring_radius_m < 256.0 || palette_ring_radius_m > 4096.0) {
		_err("effects.palette_ring_radius_m must be within [256, 4096] m");
	}

	if (!errors.is_empty()) {
		return false;
	}
	loaded = true;
	return true;
}

void GigantQualityProfile::_err(const String &p_msg) {
	errors.push_back(p_msg);
}

bool GigantQualityProfile::is_loaded() const {
	return loaded;
}

String GigantQualityProfile::get_path() const {
	return path;
}

PackedStringArray GigantQualityProfile::get_last_errors() const {
	return errors;
}

int64_t GigantQualityProfile::get_profile_version() const {
	return profile_version;
}

String GigantQualityProfile::get_platform() const {
	return platform;
}

String GigantQualityProfile::get_renderer() const {
	return renderer;
}

int64_t GigantQualityProfile::get_background_threads_max() const {
	return background_threads_max;
}

int64_t GigantQualityProfile::get_lru_chunk_cache_max() const {
	return lru_chunk_cache_max;
}

double GigantQualityProfile::get_physics_radius_m() const {
	return physics_radius_m;
}

double GigantQualityProfile::get_s0_fine_render_radius_m() const {
	return s0_radius_m;
}

double GigantQualityProfile::get_s1_far_lod_radius_m() const {
	return s1_radius_m;
}

double GigantQualityProfile::get_s2_roaming_base_radius_m() const {
	return s2_base_radius_m;
}

bool GigantQualityProfile::is_shadow_enabled() const {
	return shadow_enabled;
}

double GigantQualityProfile::get_shadow_max_distance_m() const {
	return shadow_max_distance_m;
}

int64_t GigantQualityProfile::get_shadow_cascades() const {
	return shadow_cascades;
}

String GigantQualityProfile::get_fog_mode() const {
	return fog_mode;
}

bool GigantQualityProfile::is_fog_volumetric_enabled() const {
	return fog_volumetric;
}

double GigantQualityProfile::get_fog_density() const {
	return fog_density;
}

double GigantQualityProfile::get_fog_max_distance_m() const {
	return fog_max_distance_m;
}

int64_t GigantQualityProfile::get_decal_max_on_screen() const {
	return decal_max_on_screen;
}

double GigantQualityProfile::get_decal_near_max_radius_m() const {
	return decal_near_max_radius_m;
}

int64_t GigantQualityProfile::get_effect_debris_per_impact() const {
	return effect_debris_per_impact;
}

int64_t GigantQualityProfile::get_effect_dust_per_impact() const {
	return effect_dust_per_impact;
}

int64_t GigantQualityProfile::get_effect_particle_capacity_scale() const {
	return effect_particle_capacity_scale;
}

int64_t GigantQualityProfile::get_footprint_cell_budget() const {
	return footprint_cell_budget;
}

double GigantQualityProfile::get_palette_ring_radius_m() const {
	return palette_ring_radius_m;
}

Dictionary GigantQualityProfile::to_dictionary() const {
	Dictionary rings;
	rings["physics_radius_m"] = physics_radius_m;
	rings["s0_fine_render_radius_m"] = s0_radius_m;
	rings["s1_far_lod_radius_m"] = s1_radius_m;
	rings["s2_roaming_base_radius_m"] = s2_base_radius_m;

	Dictionary shadow;
	shadow["enabled"] = shadow_enabled;
	shadow["max_distance_m"] = shadow_max_distance_m;
	shadow["cascades"] = shadow_cascades;

	Dictionary fog;
	fog["mode"] = fog_mode;
	fog["volumetric_enabled"] = fog_volumetric;
	fog["density"] = fog_density;
	fog["max_distance_m"] = fog_max_distance_m;

	Dictionary decals;
	decals["max_on_screen"] = decal_max_on_screen;
	decals["near_max_radius_m"] = decal_near_max_radius_m;

	Dictionary effects;
	effects["debris_per_impact"] = effect_debris_per_impact;
	effects["dust_per_impact"] = effect_dust_per_impact;
	effects["particle_capacity_scale"] = effect_particle_capacity_scale;
	effects["footprint_cells"] = footprint_cell_budget;
	effects["palette_ring_radius_m"] = palette_ring_radius_m;

	Dictionary out;
	out["profile_version"] = profile_version;
	out["platform"] = platform;
	out["renderer"] = renderer;
	out["background_threads_max"] = background_threads_max;
	out["lru_chunk_cache_max"] = lru_chunk_cache_max;
	out["rings"] = rings;
	out["shadow"] = shadow;
	out["fog"] = fog;
	out["decals"] = decals;
	out["effects"] = effects;
	return out;
}

void GigantQualityProfile::_bind_methods() {
	ClassDB::bind_method(D_METHOD("load_from_file", "path"), &GigantQualityProfile::load_from_file);
	ClassDB::bind_method(D_METHOD("load_from_dictionary", "data"), &GigantQualityProfile::load_from_dictionary);
	ClassDB::bind_method(D_METHOD("is_loaded"), &GigantQualityProfile::is_loaded);
	ClassDB::bind_method(D_METHOD("get_path"), &GigantQualityProfile::get_path);
	ClassDB::bind_method(D_METHOD("get_last_errors"), &GigantQualityProfile::get_last_errors);
	ClassDB::bind_method(D_METHOD("get_profile_version"), &GigantQualityProfile::get_profile_version);
	ClassDB::bind_method(D_METHOD("get_platform"), &GigantQualityProfile::get_platform);
	ClassDB::bind_method(D_METHOD("get_renderer"), &GigantQualityProfile::get_renderer);
	ClassDB::bind_method(D_METHOD("get_background_threads_max"), &GigantQualityProfile::get_background_threads_max);
	ClassDB::bind_method(D_METHOD("get_lru_chunk_cache_max"), &GigantQualityProfile::get_lru_chunk_cache_max);
	ClassDB::bind_method(D_METHOD("get_physics_radius_m"), &GigantQualityProfile::get_physics_radius_m);
	ClassDB::bind_method(D_METHOD("get_s0_fine_render_radius_m"), &GigantQualityProfile::get_s0_fine_render_radius_m);
	ClassDB::bind_method(D_METHOD("get_s1_far_lod_radius_m"), &GigantQualityProfile::get_s1_far_lod_radius_m);
	ClassDB::bind_method(D_METHOD("get_s2_roaming_base_radius_m"), &GigantQualityProfile::get_s2_roaming_base_radius_m);
	ClassDB::bind_method(D_METHOD("is_shadow_enabled"), &GigantQualityProfile::is_shadow_enabled);
	ClassDB::bind_method(D_METHOD("get_shadow_max_distance_m"), &GigantQualityProfile::get_shadow_max_distance_m);
	ClassDB::bind_method(D_METHOD("get_shadow_cascades"), &GigantQualityProfile::get_shadow_cascades);
	ClassDB::bind_method(D_METHOD("get_fog_mode"), &GigantQualityProfile::get_fog_mode);
	ClassDB::bind_method(D_METHOD("is_fog_volumetric_enabled"), &GigantQualityProfile::is_fog_volumetric_enabled);
	ClassDB::bind_method(D_METHOD("get_fog_density"), &GigantQualityProfile::get_fog_density);
	ClassDB::bind_method(D_METHOD("get_fog_max_distance_m"), &GigantQualityProfile::get_fog_max_distance_m);
	ClassDB::bind_method(D_METHOD("get_decal_max_on_screen"), &GigantQualityProfile::get_decal_max_on_screen);
	ClassDB::bind_method(D_METHOD("get_decal_near_max_radius_m"), &GigantQualityProfile::get_decal_near_max_radius_m);
	ClassDB::bind_method(D_METHOD("get_effect_debris_per_impact"), &GigantQualityProfile::get_effect_debris_per_impact);
	ClassDB::bind_method(D_METHOD("get_effect_dust_per_impact"), &GigantQualityProfile::get_effect_dust_per_impact);
	ClassDB::bind_method(D_METHOD("get_effect_particle_capacity_scale"), &GigantQualityProfile::get_effect_particle_capacity_scale);
	ClassDB::bind_method(D_METHOD("get_footprint_cell_budget"), &GigantQualityProfile::get_footprint_cell_budget);
	ClassDB::bind_method(D_METHOD("get_palette_ring_radius_m"), &GigantQualityProfile::get_palette_ring_radius_m);
	ClassDB::bind_method(D_METHOD("to_dictionary"), &GigantQualityProfile::to_dictionary);
}

GigantQualityProfile::GigantQualityProfile() {
}

GigantQualityProfile::~GigantQualityProfile() {
}
