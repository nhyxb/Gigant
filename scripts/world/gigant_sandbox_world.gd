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


func update_view(actor: Vector3, camera: Vector3) -> void:
	var center := origin.global_from_local(actor)
	var view := origin.global_from_local(camera)
	terrain.set_camera_global(view["chunk_x"], view["chunk_z"], view["offset"])
	stream.set_center_global(center["chunk_x"], center["chunk_z"], center["offset"])
	city_renderer.update_camera_global(view["chunk_x"], view["chunk_z"], view["offset"])
	if _surface_dirty:
		terrain.flush_surface_control()
		_surface_dirty = false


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
	if ring == RING_S0:
		city_renderer.on_s0_chunk_unloaded(chunk_x, chunk_z)
	elif ring == RING_S1:
		city_renderer.on_s1_chunk_unloaded(chunk_x, chunk_z)
		terrain.clear_chunk_surface_control(chunk_x, chunk_z, false)
		_surface_dirty = true
