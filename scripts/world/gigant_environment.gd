extends RefCounted
## 阶段 2 第三步：双端轻量 WorldEnvironment 与日光阴影预设加载器（ADR-17 §4）。
##
## ADR-20 双端去雾。Mobile 使用短距 2 级联阴影，Linux 的 Forward+ 使用 4 级联阴影。

const MOBILE_ENV_PATH := "res://data/environments/gigant_env_mobile.tres"
const FORWARD_PLUS_ENV_PATH := "res://data/environments/gigant_env_forward_plus.tres"


static func is_mobile_active(force_mobile: bool = false) -> bool:
	if force_mobile:
		return true
	var method := String(RenderingServer.get_current_rendering_method())
	if method == "mobile" or method == "gl_compatibility":
		return true
	return OS.get_name() == "Android"


static func apply_preset(
		world_env: WorldEnvironment,
		sun: DirectionalLight3D,
		profile: GigantQualityProfile,
		force_mobile: bool = false) -> Dictionary:
	var use_mobile := is_mobile_active(force_mobile)
	var env_path := MOBILE_ENV_PATH if use_mobile else FORWARD_PLUS_ENV_PATH
	var loaded := ResourceLoader.load(env_path) as Environment
	assert(loaded != null, "GigantEnvironment: failed to load %s" % env_path)
	var env := loaded.duplicate(true) as Environment
	# 无论预设如何，若当前实际渲染器为 mobile/gl_compatibility，强制关闭体积雾保底兼容
	if is_mobile_active(false) or use_mobile:
		env.volumetric_fog_enabled = false
	if world_env != null:
		world_env.environment = env

	var shadow_dist := 300.0 if use_mobile else 768.0
	var cascades := 2 if use_mobile else 4
	var shadow_enabled := true
	if profile != null and profile.is_loaded():
		shadow_enabled = profile.is_shadow_enabled()
		shadow_dist = profile.get_shadow_max_distance_m()
		cascades = profile.get_shadow_cascades()
		if use_mobile:
			shadow_dist = minf(shadow_dist, 400.0)
			cascades = mini(cascades, 2)

	if sun != null:
		sun.light_energy = 1.15
		sun.light_color = Color(1.0, 0.96, 0.90)
		sun.rotation_degrees = Vector3(-42.0, 34.0, 0.0)
		sun.shadow_enabled = shadow_enabled
		sun.shadow_bias = 0.08
		sun.shadow_normal_bias = 1.5
		sun.directional_shadow_max_distance = shadow_dist
		if cascades >= 4:
			sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
		elif cascades >= 2:
			sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
		else:
			sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
		sun.directional_shadow_blend_splits = not use_mobile
		sun.directional_shadow_fade_start = 0.82

	return {
		"preset": "mobile" if use_mobile else "forward_plus",
		"env_path": env_path,
		"fog_enabled": env.fog_enabled,
		"volumetric_fog_enabled": env.volumetric_fog_enabled,
		"shadow_enabled": shadow_enabled,
		"shadow_max_distance_m": shadow_dist,
		"shadow_cascades": cascades,
	}
