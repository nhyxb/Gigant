extends Node3D
## Streams the baseline world and presents the authoritative impact results.

signal ruins_requested(slots: Array)
signal impacts_resolved(impacts: Array)

const Catalog = preload("res://scripts/world/gigant_building_catalog.gd")
const EnvironmentPreset = preload("res://scripts/world/gigant_environment.gd")
const WORLD_SEED := 20261204
const CHUNK_M := 64.0
const RING_S0 := 1
const RING_S1 := 2
enum CityDetail { BUILDINGS, PROXIES, SURFACE }
const TERRAIN_SHADER := preload("res://assets/shaders/gigant_terrain_clipmap.gdshader")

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
var mobile := false
var spawn: Dictionary
var catalog_report: Dictionary
var _surface_dirty := false
var _city_detail := CityDetail.BUILDINGS
var _prefetched_city: Dictionary = {}


func setup(force_whitebox: bool) -> bool:
	mobile = EnvironmentPreset.is_mobile_active()
	var platform_key := "android" if mobile else "linux"
	if not profile.load_from_file("res://data/profiles/gigant_profile_%s.json" % platform_key):
		push_error("Gigant quality profile: %s" % profile.get_last_errors())
		return false
	height.world_seed = WORLD_SEED
	if not city.setup(WORLD_SEED, height) or not authority.setup(city, height, WORLD_SEED):
		return false
	EnvironmentPreset.apply_preset(environment, sun, profile, mobile)
	terrain.setup(WORLD_SEED, TERRAIN_SHADER, height, 6 if mobile else 8, 0, 0, Vector3.ZERO)
	terrain.set_world_core(authority)
	city_renderer.set_height_authority(height)
	city_renderer.set_world_core(authority)
	if mobile:
		# Keep room for the 63k-triangle local avatar alongside the city.
		city_renderer.configure_lod_distances(35.0, 76.0, 220.0, false)
	else:
		city_renderer.configure_lod_distances(48.0, 140.0, 360.0, false)
	catalog_report = Catalog.load_and_register(city_renderer,
			"res://assets/external/LowPolyJapaneseTownBuildings", force_whitebox, mobile)
	if not stream.setup(profile, height):
		return false
	stream.set_city_generator(city)
	stream.set_world_core(authority)
	stream.set_giant_scale(0.0)
	stream.set_max_commits_per_frame(24)
	stream.set_max_city_commits_per_frame(256)
	stream.city_chunk_activated.connect(_on_city_chunk_activated)
	stream.city_chunk_deactivated.connect(_on_city_chunk_deactivated)
	origin.origin_shifted.connect(_on_origin_shifted)
	spawn = _pick_spawn()
	return true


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
	impacts_resolved.emit(impacts)


func local_point(coord: Dictionary) -> Vector3:
	return origin.local_from_global(coord["chunk_x"], coord["chunk_z"], coord["offset"])


func update_view(actor: Vector3, camera: Camera3D, giant_height_m := 0.0) -> void:
	var center := origin.global_from_local(actor)
	var view := origin.global_from_local(camera.global_position)
	var giant_observer := giant_height_m > 0.0
	var window_center := center if giant_observer else view
	set_city_view(giant_height_m)
	terrain.set_camera_global(window_center["chunk_x"], window_center["chunk_z"], window_center["offset"])
	var offset := Vector2(camera.global_position.x - actor.x, camera.global_position.z - actor.z).length() if giant_observer else 0.0
	_update_camera_range(camera, giant_observer, offset)
	stream.set_center_global(center["chunk_x"], center["chunk_z"], center["offset"])
	city_renderer.update_camera_global(view["chunk_x"], view["chunk_z"], view["offset"])
	if _surface_dirty:
		terrain.flush_surface_control()
		_surface_dirty = false


func _city_detail_for(giant_height_m: float) -> int:
	if giant_height_m >= 6400.0:
		return CityDetail.SURFACE
	if giant_height_m >= 400.0:
		return CityDetail.PROXIES
	return CityDetail.BUILDINGS


func prepare_tier_view(target_height: float) -> void:
	stream.set_city_detail(_city_detail, _city_detail_for(target_height))


func set_city_view(giant_height_m: float) -> void:
	var detail := _city_detail_for(giant_height_m)
	if detail == _city_detail:
		return
	_city_detail = detail
	terrain.set_regional_city_surface(city, detail != CityDetail.BUILDINGS)
	if detail == CityDetail.SURFACE:
		terrain.clear_streamed_surface_control()
	stream.set_city_detail(detail)
	for key: Array in _prefetched_city.keys():
		if int(key[0]) > detail:
			_on_city_chunk_activated(key[0], key[1], key[2], _prefetched_city[key])
			_prefetched_city.erase(key)


func _update_camera_range(camera: Camera3D, giant_observer: bool, offset: float) -> void:
	var eye_height := maxf(camera.global_position.y - ground_at(camera.global_position), 1.0)
	var size := camera.get_viewport().get_visible_rect().size
	var aspect := size.x / maxf(size.y, 1.0)
	var half_fov := tan(deg_to_rad(camera.fov * 0.5))
	var other_fov := half_fov * aspect if camera.keep_aspect == Camera3D.KEEP_HEIGHT else half_fov / maxf(aspect, 0.01)
	# The diagonal bounds every yaw and pitch, including the far corners.
	var frustum_radius_per_meter := sqrt(1.0 + half_fov * half_fov + other_fov * other_fov)
	var target_far := maxf(2600.0, (eye_height + 320.0) * 6.0) if giant_observer else 9500.0
	var coverage := terrain.update_horizon(target_far * frustum_radius_per_meter + offset, not giant_observer)
	camera.near = maxf(0.30, eye_height / 4096.0) if giant_observer else 0.06
	camera.far = maxf(camera.near + 1.0, minf(target_far, (coverage - offset) / frustum_radius_per_meter))


func _pick_spawn() -> Dictionary:
	var nearest := city.find_city_near(0, 0, 3)
	var x := snappedf(float(nearest.get("anchor_wx", 0.0)), 128.0)
	var z := snappedf(float(nearest.get("anchor_wz", 0.0)), 128.0)
	var selected := Vector3(x, 0.0, z)
	var best := -INF
	# The grid intersections form walkable street starts. Prefer dry ground and
	# a populated block facing +Z, the default view for both identities.
	for ix in range(-3, 4):
		for iz in range(-3, 4):
			var point := Vector3(x + ix * 128.0, 0.0, z + iz * 128.0)
			point.y = height.sample_world_base(point.x, point.z)
			var up_street := height.sample_world_base(point.x, point.z + 42.0)
			var cross_street := height.sample_world_base(point.x + 8.0, point.z)
			if absf(point.y - up_street) > 3.0 or absf(point.y - cross_street) > 1.2:
				continue
			var cx := floori(point.x / CHUNK_M)
			var cz := floori(point.z / CHUNK_M)
			var buildings: Array = city.generate_chunk(cx, cz)["buildings"]
			var score := minf(buildings.size(), 10) * 1.8 - (absf(ix) + absf(iz)) * 1.4
			score += minf(point.y, 4.0) - absf(point.y - up_street)
			if score > best:
				best = score
				selected = point
	selected.y = height.sample_world_base(selected.x, selected.z)
	return origin.global_from_local(selected)


func _on_origin_shifted(offset: Vector3) -> void:
	terrain.on_origin_shifted(offset)
	stream.on_origin_shifted(offset)
	city_renderer.on_origin_shifted(offset)


func _on_city_chunk_activated(ring: int, chunk_x: int, chunk_z: int, payload: Dictionary) -> void:
	if ring <= _city_detail:
		_prefetched_city[[ring, chunk_x, chunk_z]] = payload
		return
	if ring == RING_S0:
		city_renderer.on_s0_chunk_loaded(chunk_x, chunk_z, payload)
	elif ring == RING_S1:
		city_renderer.on_s1_chunk_loaded(chunk_x, chunk_z, payload)
	else:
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
