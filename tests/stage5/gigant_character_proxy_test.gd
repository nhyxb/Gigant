extends "res://tests/stage4/gigant_presentation_test.gd"
## Godot --headless --path . --fixed-fps 60 --script res://tests/stage5/gigant_character_proxy_test.gd
## With no installed avatar, verify the in-repo fallback and simulation semantics.

func _triangle_count(meshes: Array[Mesh]) -> int:
	var count := 0
	for mesh in meshes:
		for surface in mesh.get_surface_count():
			var arrays := mesh.surface_get_arrays(surface)
			var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
			@warning_ignore("integer_division")
			count += (indices.size() if not indices.is_empty() else arrays[Mesh.ARRAY_VERTEX].size()) / 3
	return count


func _run() -> void:
	var main := Scene.instantiate() as Sandbox
	if "--whitebox" in OS.get_cmdline_user_args():
		main.model_paths = []
	root.add_child(main)
	main._capture_mouse = false
	_expect(main.choose_role(Sandbox.Role.GIANT), "a giant round starts")
	main.set_physics_process(false)
	var actor := main.giant
	var state := main.simulation.get_state()
	state["simulation"] = GigantGiantSimulation.S0
	state["visual_scale"] = 8.0
	_expect(actor._distant.source == actor.rig.source, "proxy matches the selected avatar, including fallback")
	_expect(actor._distant.skeleton.get_bone_count() == actor.rig.skeleton.get_bone_count(),
			"the proxy preserves the bone layout")
	var full := _triangle_count(actor._proxy_full)
	var reduced := _triangle_count(actor._proxy_reduced)
	_expect(reduced > 0 and reduced <= full, "proxy never adds triangles")
	if actor.rig.source.ends_with("/giant.vrm") and full == 63312:
		_expect(reduced < full / 2.0, "the known 63k fixture avatar has a genuinely reduced mesh")
	for mesh: MeshInstance3D in actor._proxy_meshes:
		if mesh.skin:
			_expect(mesh.get_node_or_null(mesh.skeleton) == actor._distant.skeleton,
					"proxy skin binds to its own skeleton")

	actor.set_render_spaces(null, main._giant_presentation.silhouette)
	var solved: Array[bool] = []
	actor.ik.modification_processed.connect(func() -> void:
		var ankle: int = actor.rig.bones["leftFoot"]
		solved.append(actor._distant.skeleton.get_bone_pose(ankle).is_equal_approx(
				actor.rig.skeleton.get_bone_pose(ankle))))
	actor.present(state, 1.0 / 60.0)
	for frame in 4:
		await process_frame
	_expect(not solved.is_empty() and not solved.has(false), "shadow copies the final IK pose")
	_expect(actor._distant.root.get_parent() == main._giant_presentation.silhouette and
			not actor._proxy_full_detail, "the orthographic shadow uses the reduced avatar")

	actor.set_render_spaces(null, null)
	state["simulation"] = GigantGiantSimulation.S1
	state["visual_scale"] = 64.0
	actor.present(state, 1.0 / 60.0, actor.global_position + Vector3(0, 2, -2500), 72.0)
	_expect(actor._proxy_full_detail and actor._distant.root.visible and not actor.rig.root.visible,
			"a large S1 giant uses the shared original mesh without entering S0")
	var border := actor.global_position + Vector3(0, 2, -8500)
	actor.present(state, 1.0 / 60.0, border, 72.0)
	_expect(actor._proxy_full_detail, "the upper-detail mesh persists in the hysteresis band")
	actor.present(state, 1.0 / 60.0, actor.global_position + Vector3(0, 2, -14000), 72.0)
	_expect(not actor._proxy_full_detail and actor._distant.root.visible, "a small S1 appearance uses the reduced avatar")
	actor.present(state, 1.0 / 60.0, border, 72.0)
	_expect(not actor._proxy_full_detail, "small S1 detail persists on return to the hysteresis band")
	state["simulation"] = GigantGiantSimulation.S2
	actor.present(state, 1.0 / 60.0)
	_expect(not actor.rig.root.visible and not actor._distant.root.visible, "S2 remains hidden without a human observer")
	var observer := actor.global_position + Vector3(0, 2, -5000)
	actor.present(state, 1.0 / 60.0, observer, 72.0, 540.0)
	_expect(actor._distant.root.visible and not actor.rig.root.visible and not actor._proxy_full_detail,
			"a readable S2 human observation keeps just the reduced mesh")
	var toward := Transform3D(Basis.IDENTITY, observer).looking_at(actor.global_position + Vector3.UP * 1500.0)
	var actor_far := actor.human_actor_far(toward, 72.0, 16.0 / 9.0)
	_expect(actor_far > 5000.0, "camera depth covers the visible giant's bounding volume")
	var away := Transform3D(Basis.IDENTITY, observer).looking_at(observer + toward.basis.z * 10.0)
	_expect(actor.human_actor_far(away, 72.0, 16.0 / 9.0) == 0.0,
			"a giant entirely behind the camera does not extend its depth")
	var world := main.world
	var camera := main.camera
	var detail_before: int = world._city_detail
	world._update_camera_range(camera, observer, false)
	var far_before: float = camera.far
	var levels_before: int = world.terrain.get_level_count()
	var base_before: int = world.terrain.get_stats().base_level
	world._update_camera_range(camera, observer, false, maxf(far_before + 1000.0, actor_far))
	_expect(camera.far > far_before and is_equal_approx(camera.near, 0.06) and
			is_equal_approx(world._terrain_view_far_m, far_before),
			"only the human depth cap grows; the terrain and near cap remain unchanged")
	_expect(world.terrain.get_level_count() == levels_before and world.terrain.get_stats().base_level == base_before
			and world._city_detail == detail_before,
			"expanding depth neither shifts terrain LOD nor changes city detail")
	world._update_camera_range(camera, observer, false)
	_expect(is_equal_approx(camera.far, far_before), "offscreen giant restores the ordinary camera range")
	var far_band := actor.global_position + Vector3(0, 2, -345000)
	actor.present(state, 1.0 / 60.0, far_band, 72.0, 540.0)
	_expect(actor._distant.root.visible, "visible S2 persists in the pixel hysteresis band")
	actor.present(state, 1.0 / 60.0, actor.global_position + Vector3(0, 2, -1000000), 72.0, 540.0)
	_expect(not actor._distant.root.visible, "near-subpixel S2 projection is removed")
	actor.present(state, 1.0 / 60.0, far_band, 72.0, 540.0)
	_expect(not actor._distant.root.visible, "returning to the band does not flicker S2 back on")
	print("[character-proxy] source=%s triangles=%d -> %d failures=%d" % [actor.rig.source, full, reduced, _failures])
	main.queue_free()
	await process_frame
	quit(0 if _failures == 0 else 1)
