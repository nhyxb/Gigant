extends SceneTree
## Stage 4 presentation smoke test (ADR-20 表现层附录).
## godot --headless --path . --fixed-fps 60 --script res://tests/stage4/gigant_presentation_test.gd -- --whitebox

const Sandbox = preload("res://scripts/main/main.gd")
const Scene = preload("res://scenes/main/main.tscn")
const TERRAIN_SHADER := preload("res://assets/shaders/gigant_terrain_clipmap.gdshader")
const PHYSICS := 0
const S0 := 1
const S1 := 2
const SEAT := 2

var _failures := 0


func _initialize() -> void:
	_run.call_deferred()


func _expect(ok: bool, label: String) -> void:
	if not ok:
		_failures += 1
		printerr("[presentation] FAIL ", label)


func _run() -> void:
	_check_settings()
	_check_profile_effects()
	_check_sound_bank()
	await _check_giant_presentation()
	await _check_footprint_scales()
	await _check_human_in_pit()
	print("[presentation] failures=", _failures)
	quit(0 if _failures == 0 else 1)


func _check_settings() -> void:
	_expect(bool(ProjectSettings.get_setting("physics/common/physics_interpolation", false)),
			"physics interpolation stays enabled in project.godot")
	_expect(ProjectSettings.get_setting("rendering/renderer/rendering_method") == "forward_plus" and
			ProjectSettings.get_setting("rendering/renderer/rendering_method.mobile") == "mobile",
			"both renderer overrides remain in project.godot")


func _check_profile_effects() -> void:
	var android := GigantQualityProfile.new()
	var linux := GigantQualityProfile.new()
	_expect(android.load_from_file("res://data/profiles/gigant_profile_android.json") and
			linux.load_from_file("res://data/profiles/gigant_profile_linux.json"), "profiles with effects load")
	_expect(android.get_effect_debris_per_impact() < linux.get_effect_debris_per_impact() and
			android.get_effect_dust_per_impact() < linux.get_effect_dust_per_impact() and
			android.get_footprint_cell_budget() < linux.get_footprint_cell_budget(),
			"Android runs fewer particles and footprint cells than Linux")
	_expect(android.get_palette_ring_radius_m() == 768.0 and linux.get_palette_ring_radius_m() == 1024.0,
			"palette ring radii come from the profiles")
	var bad := GigantQualityProfile.new()
	var data: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://data/profiles/gigant_profile_android.json"))
	data.effects.palette_ring_radius_m = 100.0
	_expect(not bad.load_from_dictionary(data) and not bad.get_last_errors().is_empty(),
			"a palette ring below 256 m is rejected")


func _check_sound_bank() -> void:
	var bank: Dictionary = GigantSoundscape.new().build()
	_expect(bank.size() == 5, "the bank has five sound families")
	# family: [variant count, shortest duration in seconds]
	var expected := {"step": [3, 0.8], "seat": [2, 1.3], "collapse": [3, 1.9], "thunder": [2, 3.4], "wind": [1, 6.0]}
	for key: String in expected:
		var variants: Array = bank[key]
		_expect(variants.size() == int(expected[key][0]), "%s has %d variants" % [key, int(expected[key][0])])
		for stream: AudioStreamWAV in variants:
			@warning_ignore("integer_division")
			var samples: int = stream.get_data().size() / 2
			var seconds := float(samples) / float(stream.get_mix_rate())
			_expect(stream.get_format() == AudioStreamWAV.FORMAT_16_BITS and not stream.is_stereo() and
					stream.get_mix_rate() == 22050 and seconds >= float(expected[key][1]),
					"%s is 16-bit mono PCM of at least %.1f s" % [key, float(expected[key][1])])
		for index in range(1, variants.size()):
			_expect((variants[index] as AudioStreamWAV).get_data() != (variants[0] as AudioStreamWAV).get_data(),
					"%s variant %d differs" % [key, index])
	var wind: AudioStreamWAV = (bank["wind"] as Array)[0]
	@warning_ignore("integer_division")
	var wind_samples: int = wind.get_data().size() / 2
	_expect(wind.get_loop_mode() == AudioStreamWAV.LOOP_FORWARD and wind.get_loop_end() == wind_samples and
			wind.get_loop_begin() == 11025, "wind loops seamlessly after its cross-fade (begin %d, end %d)" %
			[wind.get_loop_begin(), wind.get_loop_end()])
	var thunder: AudioStreamWAV = (bank["thunder"] as Array)[0]
	var peak := 0
	var bytes := thunder.get_data()
	for i in range(0, bytes.size(), 2):
		peak = maxi(peak, absi(bytes.decode_s16(i)))
	_expect(peak > 24000, "thunder is audible (peak %d)" % peak)


func _wait(predicate: Callable, frames: int, label: String, timeout_msec := 45000) -> bool:
	# Streaming large rings needs real time for the worker threads, so the frame
	# budget is paired with a wall-clock budget.
	var deadline := Time.get_ticks_msec() + timeout_msec
	for frame in maxi(frames, 1) * 40:
		await process_frame
		if predicate.call():
			return true
		if DisplayServer.get_name() == "headless" or not RenderingServer.render_loop_enabled:
			OS.delay_usec(500)
		if Time.get_ticks_msec() > deadline:
			break
	_expect(false, "timed out: " + label)
	return false


func _stream_settled(world: Node) -> bool:
	var stats: Dictionary = world.stream.get_stats()
	if bool(stats["busy"]) or bool(stats["pending_unloads"] > 0):
		return false
	for ring in 4:
		var state: Dictionary = world.stream.get_ring_stats(ring)
		if int(state["active_count"]) != int(state["wanted_count"]):
			return false
	return true


func _ring_settled(world: Node, ring: int) -> bool:
	var state: Dictionary = world.stream.get_ring_stats(ring)
	return int(state["active_count"]) == int(state["wanted_count"])


func _change_tier(sandbox: Sandbox, direction: int, target: int) -> void:
	sandbox.hud.action_requested.emit(&"up" if direction > 0 else &"down")
	await _wait(func() -> bool: return int(sandbox.simulation.get_state().tier) == target, 240,
			"tier %d commits" % target)
	for frame in 12:
		await process_frame


func _walk_until(sandbox: Sandbox, events: int, crushed := -1) -> bool:
	sandbox.input.get_state().key_action(KEY_W, true)
	var landed := await _wait(func() -> bool:
		var stats: Dictionary = sandbox.world.authority.get_stats()
		return (int(stats.events) >= events and (crushed < 0 or int(stats.destroyed) >= crushed)), 900,
			"giant lands %d contacts" % events)
	sandbox.input.get_state().key_action(KEY_W, false)
	return landed


func _check_giant_presentation() -> void:
	var sandbox := Scene.instantiate() as Sandbox
	sandbox.model_paths = []
	root.add_child(sandbox)
	_expect(sandbox.choose_role(Sandbox.Role.GIANT), "start a giant round")
	var world := sandbox.world
	var core: GigantWorldCore = world.authority
	await _wait(func() -> bool: return int(world.city_renderer.get_stats().s0_buildings) > 10 and _stream_settled(world),
			600, "the near city streams in")
	var catalog: Dictionary = world.catalog_report
	_expect(int(catalog.get("ruin_set_count", 0)) == 4 and int(world.city_renderer.get_stats().ruin_sets) == 4,
			"four procedural ruin sets are pooled")
	_expect(world.footprints.get_parent() == world and world.effects.get_parent() == world and
			world.soundscape.get_parent() == world, "footprints, effects and soundscape belong to the world")

	# The keyboard and touch paths share the same view switch.
	var giant: Node3D = sandbox.giant
	var height := float(sandbox.simulation.get_state().height_m)
	_expect(sandbox.giant_third_person and not sandbox.third_person, "the giant starts in third person")
	var third_distance := Vector3(sandbox.camera.global_position - giant.global_position).length()
	var toggle := InputEventKey.new()
	toggle.physical_keycode = KEY_V
	toggle.pressed = true
	sandbox._unhandled_key_input(toggle)
	for frame in 3:
		await physics_frame
	_expect(not sandbox.giant_third_person, "V switches the giant to first person")
	var head_layer := Sandbox.Actor.FIRST_PERSON_HIDDEN_LAYER
	var foreground_camera := sandbox._giant_presentation.foreground_camera
	_expect(not sandbox.camera.get_cull_mask_value(head_layer) and not foreground_camera.get_cull_mask_value(head_layer),
			"both giant cameras hide the head in first person")
	var bodies := sandbox.giant._first_person_bodies
	_expect(bodies.size() == 1, "the mixed whitebox mesh keeps a first-person body")
	for original in bodies:
		var body: MeshInstance3D = bodies[original]
		var full := original.mesh.surface_get_arrays(0)
		var visible := body.mesh.surface_get_arrays(0)
		_expect(original.get_layer_mask_value(head_layer) and body.visible and
				visible[Mesh.ARRAY_INDEX].size() == full[Mesh.ARRAY_VERTEX].size() - 72,
				"only the two head boxes are removed from the whitebox color pass")
	_expect(not sandbox.giant._proxy_meshes[0].get_layer_mask_value(head_layer),
			"the complete shadow rig bypasses the first-person mask")
	var eye := sandbox.camera.global_position - giant.global_position
	_expect(Vector2(eye.x, eye.z).length() < height * 0.2 and absf(eye.y - height * 0.9) < height * 0.12,
			"the first-person eye sits on the head (offset %s)" % eye)
	sandbox.input.get_state().mouse_motion(Vector2(0.0, 4000.0))
	await physics_frame
	_expect(sandbox._pitch < -1.5, "first person looks almost straight down (pitch %.3f)" % sandbox._pitch)
	sandbox.hud.action_requested.emit(&"camera")
	for frame in 3:
		await physics_frame
	_expect(sandbox.giant_third_person and
			absf(Vector3(sandbox.camera.global_position - giant.global_position).length() - third_distance) < 0.5,
			"V returns to the third-person arm")
	_expect(sandbox.camera.get_cull_mask_value(head_layer) and foreground_camera.get_cull_mask_value(head_layer),
			"both giant cameras restore the complete third-person model")

	# Walking stores one vector outline per contact and presents it on the ground.
	var landed := await _walk_until(sandbox, 2)
	if landed:
		var stats: Dictionary = core.get_stats()
		_expect(int(stats.footprints) == int(stats.events) and int(stats.macro_stamps) == 0,
				"50 m contacts keep vector outlines without becoming damage stamps")
		var outline: Dictionary = core.get_footprint(1)
		var profile := GigantGiantSimulation.get_profile(0)
		_expect(is_equal_approx(float(outline.width_m), float(profile.foot_width_m)) and
				is_equal_approx(float(outline.length_m), float(profile.foot_length_m)) and
				int(outline.side) in [0, 1] and not bool(outline.damage) and is_finite(float(outline.yaw)),
				"the outline carries width, length, side and yaw")
		var effects: Dictionary = world.effects.get_stats()
		_expect(int(effects.impacts) >= 2 and int(effects.debris_spawned) > 0 and int(effects.dust_spawned) > 0 and
				int(effects.rings_spawned) == 0, "close landings spawn debris and rim dust without a ground disc")
		_expect(int(world.soundscape.get_stats().giant_contacts) == int(stats.events),
				"the giant hears its contacts at once")
		var sound_streams: Dictionary = world.soundscape.streams
		_expect(not sound_streams.is_empty() and int(world.soundscape.get_stats().played) >= 2,
				"the procedural bank plays for the giant observer")
		var shaken := false
		for frame in 40:
			await process_frame
			shaken = shaken or absf(sandbox.camera.h_offset) > 0.0 or absf(sandbox.camera.v_offset) > 0.0
		_expect(shaken, "a landing shakes the camera")
		await _wait(func() -> bool: return is_zero_approx(sandbox.camera.h_offset), 200, "the shake decays")
		# A contact removes a loaded building from the live batch in the same frame.
		var home := _find_loaded_building(sandbox)
		if home.is_empty():
			_expect(false, "a streamed building is available to crush")
		else:
			var site := Vector3(float(home.pos_wx) - float(home.chunk_x) * 64.0, 0.0,
					float(home.pos_wz) - float(home.chunk_z) * 64.0)
			_expect(core.submit_contact(0, 500, 0, home.chunk_x, home.chunk_z, site, 0.0),
					"50 m contact on destructible building accepted")
			var impacts := core.drain_impacts()
			world.present_impacts(impacts)
			world.soundscape.play_contact(impacts[0])
			_expect(core.is_destroyed(home.chunk_x, home.chunk_z, home.id) and not world.city_renderer.lookup_building(home.id).exists,
					"a crushed building leaves the active batch in the same frame")
			_expect(bool(world.city_renderer.verify_all_mappings().ok), "ruin and building pools stay consistent")

	var centre: Dictionary = core.get_footprint(1)
	var wx := float(centre.chunk_x) * 64.0 + float(centre.offset_x_cm) * 0.01
	var wz := float(centre.chunk_z) * 64.0 + float(centre.offset_z_cm) * 0.01
	var ground: float = world.terrain.surface_height(wx, wz)
	_expect(is_finite(ground), "the rendered surface height is finite at a footprint")
	# Grid vertices of the finest level, which covers the ground around the giant,
	# read back their own texels through the surface mirror.
	var anchor: Dictionary = world.origin.global_from_local(sandbox.camera.global_position)
	var anchor_x := int(anchor.chunk_x) * 64 + int((anchor.offset as Vector3).x)
	var anchor_z := int(anchor.chunk_z) * 64 + int((anchor.offset as Vector3).z)
	var vertex_error := 0.0
	for offset in [-40, -13, 0, 7, 38]:
		var cell_x: int = anchor_x + offset
		var cell_z: int = anchor_z - offset
		vertex_error = maxf(vertex_error, absf(world.terrain.surface_height(float(cell_x), float(cell_z)) -
				world.terrain.read_slot(0, GigantTerrain.slot_index(cell_x), GigantTerrain.slot_index(cell_z))))
	_expect(vertex_error < 0.001, "the surface mirror returns the finest texel at grid vertices")
	var local: Vector3 = world.origin.local_from_global(centre.chunk_x, centre.chunk_z,
			Vector3(float(centre.offset_x_cm) * 0.01, 0.0, float(centre.offset_z_cm) * 0.01))
	var overhead := Transform3D(Basis(Vector3.RIGHT, -PI * 0.5), local + Vector3.UP * (ground + 90.0))
	var viewport := Vector2(1600, 900)
	var pixels := viewport.y / (2.0 * tan(deg_to_rad(75.0 * 0.5)))
	world.footprints.update_view(overhead, pixels, viewport, 1000.0, world.origin.get_origin_chunk_x(),
			world.origin.get_origin_chunk_z(), world.origin.get_origin_offset())
	var near: Dictionary = world.footprints.get_stats()
	_expect(int(near.visible_footprints) >= 1 and int(near.visible_cells) > 0, "a footprint under the camera is drawn")
	world.footprints.update_view(Transform3D(Basis.IDENTITY, local + Vector3(0.0, ground + 90.0, 40000.0)), pixels, viewport,
			100000.0, world.origin.get_origin_chunk_x(), world.origin.get_origin_chunk_z(), world.origin.get_origin_offset())
	var far: Dictionary = world.footprints.get_stats()
	_expect(int(far.visible_footprints) == 0 and int(far.pixel_culled) > int(near.pixel_culled),
			"a footprint below the pixel threshold is culled")

	# The bounded palette ring retains single buildings in the visible city.
	for tier in [1, 2, 3]:
		await _change_tier(sandbox, 1, tier)
	await _wait(func() -> bool: return (_stream_settled(world) and world._prefetched_city.is_empty() and
			int(world.city_renderer.get_stats().s0_buildings) > 0), 900,
			"single buildings stream in at 400 m")
	var render: Dictionary = world.city_renderer.get_stats()
	if world.catalog_report.authored_archetype_count > 0:
		_expect(render.s0_lod0 + render.s0_lod1 > 0 and render.s0_lod2 > 0,
				"400 m keeps original Kenney models and their middle meshes")
	elif world.catalog_report.kenney_ids.size() == world.catalog_report.archetype_count:
		_expect(render.s0_lod0 + render.s0_lod1 > 0 and render.s0_far > 0 and render.s0_lod2 == 0,
				"400 m retains Kenney buildings with a shared S0Far outer band (%d/%d/%d/%d)" %
				[render.s0_lod0, render.s0_lod1, render.s0_lod2, render.s0_far])
	elif world.catalog_report.kenney_ids.is_empty():
		_expect(render.s0_buildings == render.s0_lod2, "400 m fallback still uses palette LOD2")
	var palette_radius := minf(world.profile.get_s0_fine_render_radius_m(), world.profile.get_palette_ring_radius_m())
	_expect(is_equal_approx(float(world.stream.get_ring_stats(S0).radius_m), palette_radius),
			"the palette ring uses the profile radius")
	_expect(int(render.ruin_capacity_overflows) == 0, "ruin pools absorb the restored ruins")
	var fine_events: int = int(core.get_stats().events)
	await _walk_until(sandbox, fine_events + 1)
	var precise: Dictionary = core.get_footprint(fine_events + 1)
	_expect(not precise.is_empty() and float(precise.height_m) == 400.0 and not bool(precise.damage),
			"a 400 m landing keeps its fine outline and damage")
	for tier in [4, 5]:
		await _change_tier(sandbox, 1, tier)
		await _wait(func() -> bool: return _stream_settled(world) and world._prefetched_city.is_empty(), 1200,
				"detailed and low-poly blocks stream in at %d m" % (50 << tier))
		var visible_city := world.city_renderer.get_stats()
		_expect(int(world.stream.get_ring_stats(S0).wanted_count) > 0 and visible_city.s0_lod1 > 0 and visible_city.s1_proxies > 0,
				"%d m keeps individual Kenney models and low-poly blocks" % (50 << tier))

	# Relief only fades from 6,400 m and follows the observation height smoothly.
	await _change_tier(sandbox, 1, 6)
	_expect(is_equal_approx(world.terrain.get_relief_scale(), 1.0), "relief is complete below 3,200 m")
	await _change_tier(sandbox, 1, 7)
	await _wait(func() -> bool: return world.terrain.get_relief_scale() < 0.75, 300, "relief fades at 6,400 m")
	var faded: float = world.terrain.get_relief_scale()
	_expect(faded > 0.6 and faded < 0.75 and bool(world.terrain.verify_consistency(192).ok),
			"6,400 m keeps about 72 percent of the relief (%.3f)" % faded)
	for tier in [8, 9, 10]:
		await _change_tier(sandbox, 1, tier)
	await _wait(func() -> bool: return world.terrain.get_relief_scale() <= 0.271, 300, "relief fades further at 51,200 m")
	# Stamp the city next to the giant, with the S0 ring fully unloaded.
	var target := _find_building(sandbox, false)
	_expect(not target.is_empty(), "an untouched building is available under the macro stamp")
	if target.is_empty():
		sandbox.queue_free()
		await process_frame
		return
	var macro_site := Vector3(float(target.pos_wx) - float(target.chunk_x) * 64.0,
			float(target.base_h), float(target.pos_wz) - float(target.chunk_z) * 64.0)
	_expect(int(world.city_renderer.get_stats().s0_buildings) == 0 and
			core.submit_contact(1, 700, 10, target.chunk_x, target.chunk_z, macro_site, 0.0),
			"51,200 m contact writes while individual buildings are unloaded")
	world.present_impacts(core.drain_impacts())
	_expect(core.is_destroyed(target.chunk_x, target.chunk_z, target.id), "the macro stamp destroys the target")
	var macro: Dictionary = core.get_stats()
	_expect(int(macro.macro_stamps) == 1 and int(macro.footprints) == int(macro.events),
			"51,200 m contacts reuse the macro stamp as their outline")
	var macro_outline: Dictionary = core.get_footprint(int(macro.events))
	_expect(bool(macro_outline.damage) and float(macro_outline.length_m) > 7000.0, "the macro outline is the damage stamp")
	print("[presentation] relief 6400m=%.3f 51200m=%.3f" % [faded, world.terrain.get_relief_scale()])

	# Descend inside the macro footprint and recover the recorded clearing.
	for tier in range(9, -1, -1):
		await _change_tier(sandbox, -1, tier)
	await _wait(func() -> bool: return _ring_settled(world, S0), 900, "settle the close ring after the descent")
	var restored: Dictionary = world.city_renderer.get_stats()
	_expect(int(restored.s0_ruins) == 0 and not bool(world.city_renderer.lookup_building(target.id).exists) and
			bool(world.city_renderer.verify_all_mappings().ok) and
			int(core.get_stats().footprints) == int(core.get_stats().events),
			"the macro footprint stays clear and outlines of all scales stay stored")
	_expect(is_equal_approx(world.terrain.get_relief_scale(), 1.0), "relief returns after the descent")
	sandbox.queue_free()
	await process_frame


func _find_loaded_building(sandbox: Sandbox) -> Dictionary:
	return _find_building(sandbox, true)


func _find_building(sandbox: Sandbox, require_loaded: bool) -> Dictionary:
	var world := sandbox.world
	var at: Dictionary = world.origin.global_from_local(sandbox.giant.global_position)
	for ring in 15:
		for z in range(-ring, ring + 1):
			for x in range(-ring, ring + 1):
				if ring > 0 and absi(x) != ring and absi(z) != ring:
					continue
				var chunk_x := int(at.chunk_x) + x - (1 if (at.offset as Vector3).x < 0.0 else 0)
				var chunk_z := int(at.chunk_z) + z - (1 if (at.offset as Vector3).z < 0.0 else 0)
				var homes: Array = world.city.generate_chunk(chunk_x, chunk_z).buildings
				for home: Dictionary in homes:
					if (require_loaded and int(home.durability) > 138) or world.authority.is_destroyed(chunk_x, chunk_z, home.id):
						continue
					if not require_loaded or bool(world.city_renderer.lookup_building(home.id).exists):
						return home
	return {}


func _check_footprint_scales() -> void:
	# 50 m, 400 m, 3,200 m and 51,200 m outlines share the terrain surface.
	var height := GigantTerrainHeight.new()
	height.world_seed = 20261204
	var city := GigantCityGenerator.new()
	city.setup(20261204, height)
	var core := GigantWorldCore.new()
	core.setup(city, height, 20261204)
	var terrain := GigantTerrain.new()
	root.add_child(terrain)
	terrain.setup(20261204, TERRAIN_SHADER, height, 4, 0, 0, Vector3.ZERO)
	terrain.set_world_core(core)
	var renderer := GigantFootprintRenderer.new()
	root.add_child(renderer)
	_expect(renderer.setup(2048, 2.0), "footprint renderer setup")
	renderer.set_terrain(terrain)
	renderer.set_world_core(core)
	# The outlines overlap near one place, as when a giant grows where it stands.
	var tiers := [0, 3, 6, 10]
	for i in tiers.size():
		core.submit_contact(0 if i % 2 == 0 else 1, i + 1, tiers[i], 0, 0, Vector3(float(i) * 40.0, 0.0, float(i) * 150.0), 0.3 * i)
	core.drain_impacts()
	_expect(int(core.get_stats().footprints) == 4 and int(core.get_stats().macro_stamps) == 2,
			"two fine and two macro outlines share the outline store")
	var viewport := Vector2(1600, 900)
	var pixels := viewport.y / (2.0 * tan(deg_to_rad(90.0 * 0.5)))
	terrain.set_camera_global(0, 0, Vector3(60.0, 0.0, 225.0))
	var camera := Transform3D(Basis(Vector3.RIGHT, -PI * 0.5), Vector3(60.0, 500.0, 225.0))
	renderer.update_view(camera, pixels, viewport, 2000.0, 0, 0, Vector3.ZERO)
	var low: Dictionary = renderer.get_stats()
	_expect(int(low.visible_footprints) == 4, "all four scales draw together from 500 m (%d drawn)" % int(low.visible_footprints))
	var ground := terrain.get_node("TerrainL0") as MeshInstance3D
	var surface := ground.get_active_material(0) as ShaderMaterial
	_expect(surface.get_shader_parameter("u_footprint_enabled") and renderer.get_child_count() == 0,
			"marks are shaded on the terrain without a separate mesh")
	terrain.set_camera_global(0, 0, Vector3(61.0, 0.0, 225.0))
	renderer.update_view(camera, pixels, viewport, 2000.0, 0, 0, Vector3.ZERO)
	var scrolled := renderer.get_stats()
	_expect(scrolled.rebuilds == low.rebuilds + 1 and scrolled.visible_footprints == low.visible_footprints,
			"the stamp index follows a scrolling terrain window")
	var shift := Vector3(-64.0, 0.0, 64.0)
	terrain.on_origin_shifted(shift)
	camera.origin += shift
	renderer.update_view(camera, pixels, viewport, 2000.0, 1, -1, Vector3.ZERO)
	var rebased := renderer.get_stats()
	_expect(rebased.rebuilds == scrolled.rebuilds + 1 and rebased.visible_cells == scrolled.visible_cells,
			"rebasing republishes mark coordinates without changing their coverage")
	terrain.on_origin_shifted(-shift)
	camera = Transform3D(Basis(Vector3.RIGHT, -PI * 0.5), Vector3(60.0, 20000.0, 225.0))
	renderer.update_view(camera, pixels, viewport, 200000.0, 0, 0, Vector3.ZERO)
	var high: Dictionary = renderer.get_stats()
	_expect(int(high.visible_footprints) == 2 and int(high.pixel_culled) == 2,
			"from 20 km only the two macro outlines stay above the pixel threshold (%d drawn)" % int(high.visible_footprints))
	_expect(int(low.visible_cells) <= 2048 and int(high.visible_cells) <= 2048, "the cell budget holds (%d, %d)" %
			[int(low.visible_cells), int(high.visible_cells)])
	terrain.queue_free()
	renderer.queue_free()
	await process_frame


func _check_human_in_pit() -> void:
	# ADR-05 plan B through the main scene: the human walks on a local convex hull.
	var sandbox := Scene.instantiate() as Sandbox
	sandbox.model_paths = []
	root.add_child(sandbox)
	_expect(sandbox.choose_role(Sandbox.Role.HUMAN), "start a human round")
	var world := sandbox.world
	await _wait(func() -> bool: return (int(world.stream.get_ring_stats(PHYSICS).active_count) > 4 and
			int(world.city_renderer.get_stats().s0_buildings) > 0), 600, "the human near field streams in")
	var at: Dictionary = world.origin.global_from_local(sandbox.human.global_position)
	var step: Vector3 = at.offset
	step.x += 6.0
	var centre := world.origin.local_from_global(at.chunk_x, at.chunk_z, step)
	world.authority.submit_contact(0, 900, 0, at.chunk_x, at.chunk_z, step, 0.0)
	world.present_impacts(world.authority.drain_impacts())
	sandbox._yaw = 0.0
	var hulls := 0
	var lowest := INF
	var highest := -INF
	var surface_error := 0.0
	var inside_frames := 0
	for frame in 240:
		await physics_frame
		if frame == 60:
			sandbox.input.get_state().key_action(KEY_D, true)
		elif frame == 178:
			sandbox.input.get_state().key_action(KEY_D, false)
		var proxy: Node = world.stream.find_child("HumanFootprintProxy", true, false)
		if proxy != null:
			hulls = maxi(hulls, proxy.get_child_count())
		var feet: Vector3 = sandbox.human.global_position
		if frame >= 195 and absf(feet.x - centre.x) < 0.6 and sandbox.human.is_on_floor():
			var coord: Dictionary = world.origin.global_from_local(feet)
			var offset: Vector3 = coord.offset
			var rendered: float = world.terrain.surface_height(float(coord.chunk_x) * 64.0 + offset.x,
					float(coord.chunk_z) * 64.0 + offset.z) - world.origin.get_origin_offset().y
			var floor_ray := PhysicsRayQueryParameters3D.create(feet + Vector3.UP, feet - Vector3.UP, 4)
			var floor_hit: Dictionary = sandbox.human.get_world_3d().direct_space_state.intersect_ray(floor_ray)
			if floor_hit.is_empty():
				continue
			var collision_y: float = (floor_hit.position as Vector3).y
			surface_error = maxf(surface_error, absf(rendered - collision_y))
			var clearance := feet.y - collision_y
			lowest = minf(lowest, clearance)
			highest = maxf(highest, clearance)
			inside_frames += 1
	_expect(hulls > 0, "a human beside a footprint gets a convex hull proxy")
	print("[presentation] human crater centre frames=%d hulls=%d clearance=[%.3f, %.3f] m floor error=%.3f m" %
			[inside_frames, hulls, lowest, highest, surface_error])
	_expect(inside_frames > 20 and lowest > -0.025 and highest < 0.13 and surface_error < 0.03,
			"the capsule settles at the crater floor without hovering or penetrating")
	_expect(int(world.soundscape.get_stats().wind_playing) == 0, "the ground listener hears no altitude wind")
	sandbox.queue_free()
	await process_frame
