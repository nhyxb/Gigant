extends Node3D
## Streams the baseline world and presents the authoritative impact results.

signal ruins_requested(slots: Array)
signal impacts_resolved(impacts: Array)

const Catalog = preload("res://scripts/world/gigant_building_catalog.gd")
const EnvironmentPreset = preload("res://scripts/world/gigant_environment.gd")
const Soundscape = preload("res://scripts/world/gigant_soundscape.gd")
const WORLD_SEED := 20261204
const CHUNK_M := 64.0
const RING_S0 := 1
const RING_S1 := 2
enum CityDetail { BUILDINGS, PROXIES, SURFACE }
const SKY_SHADER := preload("res://assets/shaders/gigant_sky.gdshader")
const CITY_COLOR_ATLAS := preload("res://data/city/tokyo_color_v1.png")
const TERRAIN_SHADER := preload("res://assets/shaders/gigant_terrain_clipmap.gdshader")
const FOOTPRINT_SHADER := preload("res://assets/shaders/gigant_footprint.gdshader")
const DUST_SHADER := preload("res://assets/shaders/gigant_impact_dust.gdshader")
const CLOUD_SHADER := preload("res://assets/shaders/gigant_transition_clouds.gdshader")
const RIPPLE_SHADER := preload("res://assets/shaders/gigant_impact_ripple.gdshader")
# ADR-20 表现层附录 §2: city tiers by giant height, in metres.
const PALETTE_HEIGHT_M := 400.0
const LAST_SINGLE_BUILDING_HEIGHT_M := 1600.0
const SURFACE_HEIGHT_M := 6400.0
# Relief fades by this factor for every doubling above 3,200 m, reached at 6,400 m.
const RELIEF_DECAY := 0.72
const RELIEF_RESPONSE := 3.0
const RELIEF_LAST_FULL_M := 3200.0
const RELIEF_FIRST_FADED_M := 6400.0
const FOOTPRINT_MIN_PIXELS := 2.0

@onready var terrain: GigantTerrain = $Terrain
@onready var city_renderer: GigantCityRenderer = $CityRenderer
@onready var stream: GigantStreamScheduler = $Stream
@onready var origin: GigantFloatingOrigin = $FloatingOrigin
@onready var sun: DirectionalLight3D = $Sun
@onready var environment: WorldEnvironment = $Environment

var height := GigantTerrainHeight.new()
var city := GigantCityGenerator.new()
var authority := GigantWorldCore.new()
var profile := GigantQualityProfile.new()
var footprints := GigantFootprintRenderer.new()
var effects := GigantImpactEffects.new()
var soundscape: Node3D = Soundscape.new()
var mobile := false
var spawn: Dictionary
var catalog_report: Dictionary
var _surface_dirty := false
var _city_detail := CityDetail.BUILDINGS
var _palette_ring := false
var _relief := 1.0
var _observer_height_m := 0.0
var _prefetched_city: Dictionary = {}
var _prefetch_detail := CityDetail.BUILDINGS
var _city_commit_count := 0
var _city_commit_deadline := 0
var _city_commit_peak := 0
var metrics_city_usec := 0
var metrics_scroll_usec := 0
var metrics_horizon_usec := 0
var metrics_surface_flush_usec := 0
var _sky_blend := 0.0
var _terrain_view_far_m := 0.0
var _clouds := MeshInstance3D.new()
var _cloud_material: ShaderMaterial
var _building_shadow_zone := Vector4(INF, INF, 0.0, 0.0)


func setup(force_whitebox: bool) -> bool:
	mobile = EnvironmentPreset.is_mobile_active()
	var platform_key := "android" if mobile else "linux"
	if not profile.load_from_file("res://data/profiles/gigant_profile_%s.json" % platform_key):
		push_error("Gigant quality profile: %s" % profile.get_last_errors())
		return false
	height.world_seed = WORLD_SEED
	if not height.load_city_layout("res://data/city/tokyo_v1.gcity", "res://data/city/tokyo_surface_v1.gmask"):
		push_error("Main could not load the ADR-23 nine-district city")
		return false
	if not city.setup(WORLD_SEED, height) or not authority.setup(city, height, WORLD_SEED):
		return false
	EnvironmentPreset.apply_preset(environment, sun, profile, mobile)
	var sky_material := _shader_material(SKY_SHADER)
	environment.environment.sky.sky_material = sky_material
	if mobile and DisplayServer.window_get_size().x > 1500:
		# The HUD and the separate character pass retain their own resolutions.
		get_viewport().scaling_3d_scale = 0.73
	# Clipmap transforms and city LOD slots are published in the render frame.
	terrain.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	city_renderer.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	terrain.setup(WORLD_SEED, TERRAIN_SHADER, height, 6 if mobile else 8, 0, 0, Vector3.ZERO)
	terrain.set_world_core(authority)
	terrain.set_regional_city_surface(city, true)
	terrain.set_city_color_atlas(CITY_COLOR_ATLAS)
	city_renderer.set_height_authority(height)
	city_renderer.set_world_core(authority)
	if mobile:
		city_renderer.configure_lod_distances(35.0, 76.0, 220.0, false)
	else:
		city_renderer.configure_lod_distances(48.0, 140.0, 360.0, false)
	catalog_report = Catalog.load_and_register(city_renderer,
			"res://assets/external/LowPolyJapaneseTownBuildings", force_whitebox, mobile, true, true, true,
			profile.get_s0_fine_render_radius_m())
	if not stream.setup(profile, height):
		return false
	stream.set_city_generator(city)
	stream.set_world_core(authority)
	stream.set_giant_scale(0.0)
	stream.set_max_commits_per_frame(24)
	stream.set_max_city_commits_per_frame(256)
	stream.set_max_near_city_commits_per_frame(16 if mobile else 48)
	stream.city_chunk_activated.connect(_on_city_chunk_activated)
	stream.city_chunk_deactivated.connect(_on_city_chunk_deactivated)
	origin.origin_shifted.connect(_on_origin_shifted)
	_setup_presentation()
	spawn = _pick_spawn()
	return true


## Vector footprints, impact effects and the soundscape consume the same authority.
func _setup_presentation() -> void:
	footprints.name = "Footprints"
	add_child(footprints)
	footprints.setup(FOOTPRINT_SHADER, profile.get_footprint_cell_budget(), FOOTPRINT_MIN_PIXELS)
	footprints.set_terrain(terrain)
	footprints.set_world_core(authority)

	effects.name = "ImpactEffects"
	add_child(effects)
	var capacity := profile.get_effect_particle_capacity_scale()
	var debris_material: StandardMaterial3D = catalog_report["shared_whitebox_mat"]
	effects.setup(debris_material, _shader_material(DUST_SHADER), _shader_material(RIPPLE_SHADER),
			128 * capacity, 64 * capacity, 16)
	effects.set_terrain(terrain)
	effects.configure(profile.get_effect_debris_per_impact(), profile.get_effect_dust_per_impact())

	_clouds.name = "LowCloudLayer"
	_cloud_material = _shader_material(CLOUD_SHADER)
	var sheet := PlaneMesh.new()
	sheet.size = Vector2(2.0, 2.0)
	sheet.material = _cloud_material
	_clouds.mesh = sheet
	_clouds.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_clouds.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	_clouds.hide()
	add_child(_clouds)

	soundscape.name = "Soundscape"
	add_child(soundscape)
	soundscape.setup(origin)


func _shader_material(shader: Shader) -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = shader
	return material


func ground_at(point: Vector3, with_footprints := false) -> float:
	var coord := origin.global_from_local(point)
	var offset: Vector3 = coord["offset"]
	var wx := float(coord["chunk_x"]) * CHUNK_M + offset.x
	var wz := float(coord["chunk_z"]) * CHUNK_M + offset.z
	var delta := authority.height_delta(wx, wz) if with_footprints else 0.0
	return height.sample_world_base(wx, wz) + delta - origin.get_origin_offset().y


func present_impacts(impacts: Array) -> void:
	if impacts.is_empty():
		return
	if terrain.apply_crater_changes(impacts) > 0:
		_surface_dirty = true
	var ruins := city_renderer.apply_destruction(impacts)
	if not ruins.is_empty():
		ruins_requested.emit(ruins)
	# New craters change the surface under outlines that are already drawn.
	footprints.invalidate()
	for impact: Dictionary in impacts:
		effects.present_impact(impact, _observer_height_m)
	impacts_resolved.emit(impacts)


func local_point(coord: Dictionary) -> Vector3:
	return origin.local_from_global(coord["chunk_x"], coord["chunk_z"], coord["offset"])


func update_view(actor: Node3D, camera: Camera3D, view_transform: Transform3D, giant_height_m := 0.0,
		delta := 1.0 / 60.0, visual_height_m := -1.0, measure := false, actor_far_m := 0.0) -> void:
	var center := origin.global_from_local(actor.global_position)
	var camera_position := view_transform.origin
	var view := origin.global_from_local(camera_position)
	var giant_observer := giant_height_m > 0.0
	var focus := actor.get_global_transform_interpolated().origin if giant_observer else camera_position
	var far_city_material: ShaderMaterial = catalog_report["s1_proxy_mat"]
	var shadow_zone := Vector4(focus.x, focus.z, Catalog.KENNEY_SHADOW_START_M, Catalog.KENNEY_SHADOW_END_M)
	if shadow_zone != _building_shadow_zone:
		_building_shadow_zone = shadow_zone
		for material: ShaderMaterial in catalog_report["authored_shadow_materials"]:
			material.set_shader_parameter("u_building_shadow_zone", shadow_zone)
		var ring_radius := profile.get_s1_far_lod_radius_m()
		far_city_material.set_shader_parameter("u_far_lot_range",
				Vector4(focus.x, focus.z, ring_radius * 0.56, ring_radius - 120.0))
	_observer_height_m = giant_height_m
	set_city_view(giant_height_m)
	var visual_height := giant_height_m if visual_height_m < 0.0 else visual_height_m
	var atlas_blend := smoothstep(450.0, 800.0, visual_height)
	terrain.set_city_color_blend(atlas_blend)
	var proxy_blend := smoothstep(3300.0, 6300.0, visual_height)
	far_city_material.set_shader_parameter("u_surface_blend", proxy_blend)
	_city_commit_peak = maxi(_city_commit_peak, _city_commit_count)
	_city_commit_count = 0
	_city_commit_deadline = Time.get_ticks_usec() + (1600 if mobile else 3500)
	var started := Time.get_ticks_usec() if measure else 0
	_mount_prefetched_city(proxy_blend, center)
	if measure:
		metrics_city_usec = Time.get_ticks_usec() - started
	_update_relief(giant_height_m, origin.global_from_local(focus) if giant_observer else view, delta)
	if measure:
		started = Time.get_ticks_usec()
	terrain.set_camera_global(view["chunk_x"], view["chunk_z"], view["offset"])
	if measure:
		metrics_scroll_usec = Time.get_ticks_usec() - started
		started = Time.get_ticks_usec()
	_update_camera_range(camera, camera_position, giant_observer, actor_far_m)
	if measure:
		metrics_horizon_usec = Time.get_ticks_usec() - started
	_update_macro_view(visual_height, camera_position, view, camera.far, delta)
	stream.set_center_global(center["chunk_x"], center["chunk_z"], center["offset"])
	var lod_height := visual_height if giant_observer else 0.0
	var focus_offset := Vector2(focus.x - camera_position.x, focus.z - camera_position.z)
	city_renderer.update_camera_global(view["chunk_x"], view["chunk_z"], view["offset"], lod_height,
			focus_offset.length(), focus_offset, delta)
	_update_footprints(camera, view_transform)
	var effect_origin: Vector3 = origin.get_origin_offset()
	effects.set_origin(origin.get_origin_chunk_x(), origin.get_origin_chunk_z(), effect_origin)
	effects.advance(delta)
	if measure:
		started = Time.get_ticks_usec()
	if _surface_dirty:
		terrain.flush_surface_control()
		_surface_dirty = false
	if measure:
		metrics_surface_flush_usec = Time.get_ticks_usec() - started


func _update_footprints(camera: Camera3D, view_transform: Transform3D) -> void:
	# Outlines of every scale share one draw; small or distant ones drop out by
	# projected size before any geometry is produced (ADR-20 表现层附录 §4).
	var size := camera.get_viewport().get_visible_rect().size
	var pixels_per_metre := size.y / (2.0 * tan(deg_to_rad(camera.fov * 0.5)))
	var outline_far_m := minf(camera.far, _terrain_view_far_m) if _terrain_view_far_m > 0.0 else camera.far
	footprints.update_view(view_transform, pixels_per_metre, size, outline_far_m,
			origin.get_origin_chunk_x(), origin.get_origin_chunk_z(), origin.get_origin_offset())


func _relief_for(giant_height_m: float) -> float:
	if giant_height_m <= RELIEF_LAST_FULL_M:
		return 1.0
	var tiers := clampf(log(giant_height_m / RELIEF_FIRST_FADED_M) / log(2.0) + 1.0, 0.0, 4.0)
	return pow(RELIEF_DECAY, tiers)


func _update_relief(giant_height_m: float, focus: Dictionary, delta: float) -> void:
	var target := _relief_for(giant_height_m)
	_relief = target if is_equal_approx(_relief, target) else lerpf(_relief, target, 1.0 - exp(-RELIEF_RESPONSE * delta))
	terrain.set_relief_scale(_relief)
	if giant_height_m > 0.0:
		var wx := float(focus["chunk_x"]) * CHUNK_M + (focus["offset"] as Vector3).x
		var wz := float(focus["chunk_z"]) * CHUNK_M + (focus["offset"] as Vector3).z
		# The ground the giant stands on keeps its full relief for exact foot contact.
		terrain.set_relief_focus(wx, wz, giant_height_m * 0.18,
				giant_height_m * lerpf(2.0, 0.55, _sky_blend))


func _update_macro_view(height_m: float, local_camera: Vector3, coord: Dictionary, far_m: float, delta: float) -> void:
	var target := smoothstep(0.0, 1.0, log(maxf(1600.0, height_m) / 1600.0) / log(4.0))
	_sky_blend = lerpf(_sky_blend, target, 1.0 - exp(-4.0 * delta))
	terrain.set_macro_blend(_sky_blend)
	var density := smoothstep(0.35, 1.0, _sky_blend) * 0.47
	_clouds.visible = density > 0.005
	if _clouds.visible:
		var extent := maxf(far_m * 0.84, 20000.0)
		var offset := coord["offset"] as Vector3
		const PERIOD_CHUNKS := 65536
		var centre := Vector2(posmod(coord["chunk_x"], PERIOD_CHUNKS) * CHUNK_M + offset.x,
				posmod(coord["chunk_z"], PERIOD_CHUNKS) * CHUNK_M + offset.z)
		_clouds.position = Vector3(local_camera.x, 2300.0 - origin.get_origin_offset().y, local_camera.z)
		_clouds.scale = Vector3(extent, 1.0, extent)
		_cloud_material.set_shader_parameter("u_world_center", centre)
		_cloud_material.set_shader_parameter("u_extent", extent)
		_cloud_material.set_shader_parameter("u_density", density)


func _city_detail_for(giant_height_m: float) -> int:
	if giant_height_m >= SURFACE_HEIGHT_M:
		return CityDetail.SURFACE
	if giant_height_m >= PALETTE_HEIGHT_M:
		return CityDetail.PROXIES
	return CityDetail.BUILDINGS


func prepare_tier_view(target_height: float) -> void:
	_prefetch_detail = _city_detail_for(target_height)
	stream.set_city_detail(_city_detail, _prefetch_detail)
	if _is_palette_height(target_height):
		# The palette ring streams in while the proxies are still shown.
		stream.set_palette_ring(profile.get_palette_ring_radius_m())


func _is_palette_height(giant_height_m: float) -> bool:
	return giant_height_m >= PALETTE_HEIGHT_M and giant_height_m <= LAST_SINGLE_BUILDING_HEIGHT_M


## Publish queued near-field geometry with one shared budget per rendered frame.
func _mount_prefetched_city(proxy_blend: float, center: Dictionary) -> void:
	if _prefetched_city.is_empty():
		return
	# Give the contact area first use of the budget on the frame a lower tier commits.
	if _city_detail == CityDetail.BUILDINGS or _palette_ring:
		for radius in 4:
			for dz in range(-radius, radius + 1):
				for dx in range(-radius, radius + 1):
					if maxi(absi(dx), absi(dz)) != radius:
						continue
					var key := [RING_S0, int(center["chunk_x"]) + dx, int(center["chunk_z"]) + dz]
					if _prefetched_city.has(key):
						if not _has_city_commit_budget():
							return
						_commit_city_chunk(RING_S0, key[1], key[2], _prefetched_city[key])
						_prefetched_city.erase(key)
	var mounted: Array = []
	for key: Array in _prefetched_city:
		if not _has_city_commit_budget():
			break
		var ring := int(key[0])
		var fading_in_proxy := ring == RING_S1 and _prefetch_detail < _city_detail and proxy_blend < 0.995
		if ring > _city_detail or (ring == RING_S0 and _palette_ring) or fading_in_proxy:
			_commit_city_chunk(ring, key[1], key[2], _prefetched_city[key])
			mounted.append(key)
	for key: Array in mounted:
		_prefetched_city.erase(key)


func _has_city_commit_budget() -> bool:
	return _city_commit_count == 0 or (_city_commit_count < (16 if mobile else 48)
			and Time.get_ticks_usec() < _city_commit_deadline)


func set_city_view(giant_height_m: float) -> void:
	var detail := _city_detail_for(giant_height_m)
	if detail != _city_detail:
		_city_detail = detail
		_prefetch_detail = detail
		stream.set_city_detail(detail)
	# At 400 m a smaller ring keeps single buildings around the giant.
	# Legacy catalog entries use palette LOD2 in this ring.
	var palette := _is_palette_height(giant_height_m)
	if palette != _palette_ring:
		_palette_ring = palette
		stream.set_palette_ring(profile.get_palette_ring_radius_m() if palette else 0.0)
		city_renderer.set_palette_only(palette)


func _update_camera_range(camera: Camera3D, camera_position: Vector3, giant_observer: bool,
		actor_far_m := 0.0) -> void:
	var eye_height := maxf(camera_position.y - ground_at(camera_position), 1.0)
	var size := camera.get_viewport().get_visible_rect().size
	var aspect := size.x / maxf(size.y, 1.0)
	var half_fov := tan(deg_to_rad(camera.fov * 0.5))
	var other_fov := half_fov * aspect if camera.keep_aspect == Camera3D.KEEP_HEIGHT else half_fov / maxf(aspect, 0.01)
	# The diagonal bounds every yaw and pitch, including the far corners.
	var frustum_radius_per_meter := sqrt(1.0 + half_fov * half_fov + other_fov * other_fov)
	var target_far := maxf(2600.0, (eye_height + 320.0) * 6.0) if giant_observer else 9500.0
	var coverage := terrain.update_horizon(target_far * frustum_radius_per_meter, not giant_observer)
	camera.near = maxf(0.30, eye_height / 4096.0) if giant_observer else 0.06
	_terrain_view_far_m = maxf(camera.near + 1.0, minf(target_far, coverage / frustum_radius_per_meter))
	# Extend only depth, not streaming, so buildings and ground still occlude
	# the oversized avatar naturally. Reuse the terrain's sky-edge blend rather
	# than showing the rectangular outer ring behind the newly visible giant.
	camera.far = _terrain_view_far_m if giant_observer else maxf(_terrain_view_far_m, actor_far_m)
	if giant_observer:
		terrain.set_horizon_far(_terrain_view_far_m)
	elif camera.far > _terrain_view_far_m + 0.05:
		# Negative carries the real horizontal terrain coverage, not the old
		# conservative depth cap. Keep drawing the already-loaded coarse land
		# beneath distant scenery and fade only its final edge into the sky.
		terrain.set_horizon_far(-coverage)
	else:
		terrain.set_horizon_far(0.0)


func _pick_spawn() -> Dictionary:
	var nearest := city.find_city_near(0, 0, 3)
	var center := Vector2(float(nearest.get("anchor_wx", 0.0)), float(nearest.get("anchor_wz", 0.0)))
	var target := center + Vector2(0.0, -91.0)
	var selected := target
	var best := -INF
	# The central avenue is the first candidate. Offset samples keep the
	# spawn on an actual dry road even when the nearest anchor moves.
	for z in range(-32, 33, 2):
		for x in range(-32, 33, 2):
			var point := target + Vector2(x, z)
			var surface := city.sample_layout_surface(point.x, point.y)
			if surface.x < 0.83 or surface.z > 0.12:
				continue
			var base_y := height.sample_world_base(point.x, point.y)
			var forward_y := height.sample_world_base(point.x, point.y + 3.0)
			var score := surface.x * 8.0 - Vector2(x, z).length() * 0.11 - absf(forward_y - base_y) * 3.0
			if score > best:
				best = score
				selected = point
	return origin.global_from_local(Vector3(selected.x, height.sample_world_base(selected.x, selected.y), selected.y))


func _on_origin_shifted(offset: Vector3) -> void:
	terrain.on_origin_shifted(offset)
	stream.on_origin_shifted(offset)
	city_renderer.on_origin_shifted(offset)
	effects.shift(offset)
	soundscape.shift()


func _on_city_chunk_activated(ring: int, chunk_x: int, chunk_z: int, payload: Dictionary) -> void:
	var visible_now := ring > _city_detail or (ring == RING_S0 and _palette_ring)
	if not visible_now or not _has_city_commit_budget():
		_prefetched_city[[ring, chunk_x, chunk_z]] = payload
		return
	_commit_city_chunk(ring, chunk_x, chunk_z, payload)


func _commit_city_chunk(ring: int, chunk_x: int, chunk_z: int, payload: Dictionary) -> void:
	_city_commit_count += 1
	if ring == RING_S0:
		city_renderer.on_s0_chunk_loaded(chunk_x, chunk_z, payload)
	elif ring == RING_S1:
		city_renderer.on_s1_chunk_loaded(chunk_x, chunk_z, payload)
	else:
		return
	if city.uses_city_layout():
		return
	var counts: Dictionary = payload["counts"]
	var surface: PackedFloat32Array = payload["surface_control"]
	var has_edge := surface.size() == 256 and (
			surface[0] > 0 or surface[15] > 0 or surface[240] > 0 or surface[255] > 0)
	var urban: bool = counts["buildings"] > 0 or counts["blocks"] > 0 or (counts["corridors"] == 0 and has_edge)
	if urban or counts["corridors"] > 0 or has_edge:
		terrain.set_chunk_surface_control(chunk_x, chunk_z, surface, float(urban), false)
		_surface_dirty = true


func _on_city_chunk_deactivated(ring: int, chunk_x: int, chunk_z: int) -> void:
	if _prefetched_city.erase([ring, chunk_x, chunk_z]):
		return
	if ring == RING_S0:
		city_renderer.on_s0_chunk_unloaded(chunk_x, chunk_z)
	elif ring == RING_S1:
		city_renderer.on_s1_chunk_unloaded(chunk_x, chunk_z)
	var remaining_ring := RING_S1 if ring == RING_S0 else RING_S0
	if _city_detail == CityDetail.SURFACE or stream.get_active_city_payload(remaining_ring, chunk_x, chunk_z).is_empty():
		terrain.clear_chunk_surface_control(chunk_x, chunk_z, false)
		_surface_dirty = true
