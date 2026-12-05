extends RefCounted

const MODEL_ROOT := "res://assets/models/kenney_city/"
const ROOF_SHADER := preload("res://tests/previews/tokyo_city_layout/roof_palette.gdshader")
const DISTANT_SHADER := preload("res://tests/previews/tokyo_city_layout/distant_roofs.gdshader")
const CHUNK_SIZE := 305.0
const DETAIL_DISTANCE := 825.0

var meshes: Dictionary[String, ArrayMesh] = {}
var lots: Dictionary[String, Array] = {}
var houses: Array[String] = []
var shops: Array[String] = []
var offices: Array[String] = []
var trees: Array[String] = []
var _distant_mesh: BoxMesh


func load_kits() -> void:
	var distant_material := ShaderMaterial.new()
	distant_material.shader = DISTANT_SHADER
	_distant_mesh = BoxMesh.new()
	_distant_mesh.size = Vector3.ONE
	_distant_mesh.material = distant_material
	for suffix in "abcdefghijklmnopqrstu":
		_load_model("suburban/building-type-" + suffix, houses, true)
	for suffix in "abcdeh":
		_load_model("commercial/building-" + suffix, shops, true)
	for suffix in "fgiklm":
		_load_model("commercial/building-" + suffix, offices, true)
	for size in ["small", "large"]:
		_load_model("suburban/tree-" + size, trees, false)
	_load_model("industrial/building-r", [], true)
	_load_model("industrial/building-l", [], true)


func _load_model(key: String, pool: Array[String], tint: bool) -> void:
	var scene := load(MODEL_ROOT + key + ".glb") as PackedScene
	if scene == null:
		return
	var root := scene.instantiate() as Node3D
	var parts: Array[MeshInstance3D] = []
	var poses: Array[Transform3D] = []
	_collect_meshes(root, Transform3D.IDENTITY, parts, poses)
	if parts.is_empty():
		root.free()
		return

	var bounds := poses[0] * parts[0].mesh.get_aabb()
	for i in range(1, parts.size()):
		bounds = bounds.merge(poses[i] * parts[i].mesh.get_aabb())
	var origin := bounds.get_center()
	origin.y = bounds.position.y
	var extent := bounds.size.max(Vector3(0.001, 0.001, 0.001))
	var normalized := ArrayMesh.new()
	for i in parts.size():
		var part := parts[i]
		var pose := poses[i]
		for surface in part.mesh.get_surface_count():
			var arrays := part.mesh.surface_get_arrays(surface)
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
			var heights := PackedVector2Array()
			heights.resize(vertices.size())
			var normal_basis := pose.basis.inverse().transposed()
			for v in vertices.size():
				vertices[v] = (pose * vertices[v] - origin) / extent
				normals[v] = (normal_basis * normals[v]).normalized()
				heights[v].x = vertices[v].y
			arrays[Mesh.ARRAY_VERTEX] = vertices
			arrays[Mesh.ARRAY_NORMAL] = normals
			if tint:
				arrays[Mesh.ARRAY_TEX_UV2] = heights

			var material := part.get_active_material(surface)
			if tint and material is StandardMaterial3D and material.albedo_texture != null:
				var painted := ShaderMaterial.new()
				painted.shader = ROOF_SHADER
				painted.set_shader_parameter("kenney_texture", material.albedo_texture)
				material = painted
			normalized.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
			normalized.surface_set_material(normalized.get_surface_count() - 1, material)
	root.free()
	meshes[key] = normalized
	pool.append(key)


func _collect_meshes(node: Node3D, parent_pose: Transform3D, parts: Array[MeshInstance3D], poses: Array[Transform3D]) -> void:
	var pose := parent_pose * node.transform
	if node is MeshInstance3D and node.mesh != null:
		parts.append(node)
		poses.append(pose)
	for child in node.get_children():
		if child is Node3D:
			_collect_meshes(child, pose, parts, poses)


func place(key: String, center: Vector2, heading: float, dimensions: Vector3, roof: Color, y: float = 0.0) -> bool:
	if not meshes.has(key):
		return false
	var cell := Vector2i((center / CHUNK_SIZE).floor())
	var batch := "%s@%d,%d" % [key, cell.x, cell.y]
	if not lots.has(batch):
		lots[batch] = []
	var pose := Transform3D(Basis(Vector3.UP, heading).scaled_local(dimensions), Vector3(center.x, y, center.y))
	lots[batch].append([pose, roof.srgb_to_linear()])
	return true


func emit_batches(parent: Node3D) -> void:
	var distant: Dictionary[String, Array] = {}
	for batch in lots:
		var key := batch.get_slice("@", 0)
		var cell := batch.get_slice("@", 1)
		var items: Array = lots[batch]
		var center := _chunk_center(cell)
		var instance := _batch_node(meshes[key], items, center)
		parent.add_child(instance)
		if not trees.has(key):
			instance.visibility_range_end = DETAIL_DISTANCE
			if not distant.has(cell):
				distant[cell] = []
			distant[cell].append_array(items)
	for cell in distant:
		var instance := _batch_node(_distant_mesh, distant[cell], _chunk_center(cell), true)
		instance.visibility_range_begin = DETAIL_DISTANCE
		instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		parent.add_child(instance)
	lots.clear()


func _chunk_center(cell: String) -> Vector3:
	var index := Vector2(cell.get_slice(",", 0).to_int(), cell.get_slice(",", 1).to_int())
	return Vector3(index.x + 0.5, 0.0, index.y + 0.5) * CHUNK_SIZE


func _batch_node(mesh: Mesh, items: Array, center: Vector3, lift_box := false) -> MultiMeshInstance3D:
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.use_custom_data = true
	multimesh.mesh = mesh
	multimesh.instance_count = items.size()
	for i in items.size():
		var pose: Transform3D = items[i][0]
		pose.origin -= center
		if lift_box:
			pose.origin += pose.basis.y * 0.5
		multimesh.set_instance_transform(i, pose)
		multimesh.set_instance_custom_data(i, items[i][1])
	var instance := MultiMeshInstance3D.new()
	instance.multimesh = multimesh
	instance.position = center
	return instance
