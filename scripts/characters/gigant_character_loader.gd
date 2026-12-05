class_name GigantCharacterLoader
extends RefCounted
## Runtime-only glTF ingestion. Rig coordinates are Y-up, facing +Z, with a one-metre rest height.

const CANDIDATES: Array[String] = [
	"user://custom_models/giant.vrm", "user://custom_models/giant.glb",
	"res://assets/external/characters/giant.vrm", "res://assets/external/characters/giant.glb",
]
const LEGS := [
	["leftUpperLeg", "leftLowerLeg", "leftFoot", "leftToes"],
	["rightUpperLeg", "rightLowerLeg", "rightFoot", "rightToes"],
]
const ALIASES := {
	"hips": ["hips", "pelvis", "rootpelvis"], "spine": ["spine", "spine1"],
	"chest": ["chest", "upperchest", "spine2", "spine3"], "head": ["head"],
	"upperleg": ["upperleg", "thigh", "upleg"], "lowerleg": ["lowerleg", "calf", "leg", "shin"],
	"foot": ["foot", "ankle"], "toes": ["toes", "toe", "toebase", "ball"],
	"upperarm": ["upperarm", "arm", "uparm"], "lowerarm": ["lowerarm", "forearm", "elbow"],
	"hand": ["hand", "wrist"],
}
const CLIP_ALIASES := {
	"idle": ["idle", "standidle", "standingidle", "breathingidle"],
	"walk": ["walk", "walking", "walkcycle", "walkingforward", "walkforward"],
	"sit": ["sit", "sitdown", "sittingdown", "sitting"],
	"rise": ["rise", "standup", "gettingup", "sittostand", "getup"],
}


class Rig:
	var root: Node3D
	var skeleton: Skeleton3D
	var bones: Dictionary
	var source: String
	var format_version: String
	var player: AnimationPlayer
	var clips: Dictionary
	var rest_to_rig: Transform3D
	var normalized_bounds: AABB
	var seat_from_hips: Vector3

	func rest_point(bone: int) -> Vector3:
		return rest_to_rig * skeleton.get_bone_global_rest(bone).origin


## Clone the validated visual hierarchy before attaching any runtime modifiers.
## Keep skin, animation paths and material resources shared with the original.
static func clone_visual_rig(source: Rig) -> Rig:
	if source.source == "whitebox":
		return make_whitebox(Color("535b65"))
	var copy := Rig.new()
	copy.root = source.root.duplicate(0) as Node3D
	copy.skeleton = _clone_node(source.root, copy.root, source.skeleton) as Skeleton3D
	copy.bones = source.bones
	copy.source = source.source
	copy.format_version = source.format_version
	copy.rest_to_rig = source.rest_to_rig
	copy.normalized_bounds = source.normalized_bounds
	copy.seat_from_hips = source.seat_from_hips
	copy.clips = source.clips
	if source.player != null:
		copy.player = _clone_node(source.root, copy.root, source.player) as AnimationPlayer
	# Node.duplicate can rename anonymous nodes. Rebind the mesh by the
	# structure of the cloned subtree, rather than retaining an old NodePath.
	for mesh: MeshInstance3D in source.root.find_children("*", "MeshInstance3D", true, false):
		var bound := mesh.get_node_or_null(mesh.skeleton)
		if not bound is Skeleton3D or not source.root.is_ancestor_of(bound):
			continue
		var cloned_mesh := _clone_node(source.root, copy.root, mesh) as MeshInstance3D
		var cloned_skeleton := _clone_node(source.root, copy.root, bound) as Skeleton3D
		cloned_mesh.skeleton = cloned_mesh.get_path_to(cloned_skeleton)
	return copy


static func _clone_node(source: Node, copy: Node, node: Node) -> Node:
	if node == source:
		return copy
	return _clone_node(source, copy, node.get_parent()).get_child(node.get_index())


## Keep the neck weights and the original skinning for mixed body/head meshes.
## Return the original mesh for body-only pieces and null for head-only pieces.
static func first_person_mesh(node: MeshInstance3D, rig: Rig) -> Mesh:
	var source := node.mesh as ArrayMesh
	if source == null:
		return node.mesh
	var head: int = rig.bones["head"]
	if node.skin == null:
		var parent := node.get_parent()
		while parent != rig.root:
			if parent is BoneAttachment3D and parent.get_parent() == rig.skeleton:
				var bone: int = parent.get_bone_idx()
				if bone == head or (bone >= 0 and _is_ancestor(rig.skeleton, bone, head)):
					return null
			parent = parent.get_parent()
		return source
	if node.get_node_or_null(node.skeleton) != rig.skeleton:
		return source
	var head_binds := PackedByteArray()
	head_binds.resize(node.skin.get_bind_count())
	for index in head_binds.size():
		var name_key := node.skin.get_bind_name(index)
		var bone := node.skin.get_bind_bone(index) if name_key.is_empty() else rig.skeleton.find_bone(name_key)
		if bone >= 0 and (bone == head or _is_ancestor(rig.skeleton, bone, head)):
			head_binds[index] = 1

	var surfaces: Array[Array] = []
	surfaces.resize(source.get_surface_count())
	var changed := false
	for surface in source.get_surface_count():
		var primitive := source.surface_get_primitive_type(surface)
		var arrays := source.surface_get_arrays(surface)
		if primitive == Mesh.PRIMITIVE_TRIANGLES and arrays[Mesh.ARRAY_BONES] != null:
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array(range(vertices.size()))
			var kept := _body_triangles(arrays, indices, head_binds)
			if kept.size() != indices.size():
				changed = true
				if kept.is_empty():
					continue
				arrays[Mesh.ARRAY_INDEX] = kept
		surfaces[surface] = arrays
	if not changed:
		return source

	var body := ArrayMesh.new()
	body.blend_shape_mode = source.blend_shape_mode
	for shape in source.get_blend_shape_count():
		body.add_blend_shape(source.get_blend_shape_name(shape))
	for surface in surfaces.size():
		if surfaces[surface].is_empty():
			continue
		body.add_surface_from_arrays(source.surface_get_primitive_type(surface), surfaces[surface],
				source.surface_get_blend_shape_arrays(surface), {}, source.surface_get_format(surface))
		var target := body.get_surface_count() - 1
		body.surface_set_material(target, node.get_active_material(surface))
		body.surface_set_name(target, source.surface_get_name(surface))
	return body if body.get_surface_count() > 0 else null


static func _body_triangles(arrays: Array, indices: PackedInt32Array, head_binds: PackedByteArray) -> PackedInt32Array:
	var bone_ids: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
	var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	if vertices.is_empty() or weights.size() != bone_ids.size():
		return indices
	@warning_ignore("integer_division")
	var stride := bone_ids.size() / vertices.size()
	var head_vertices := PackedByteArray()
	head_vertices.resize(vertices.size())
	for vertex in vertices.size():
		var weight := 0.0
		for slot in range(vertex * stride, (vertex + 1) * stride):
			var bind := bone_ids[slot]
			if bind >= 0 and bind < head_binds.size() and head_binds[bind] != 0:
				weight += weights[slot]
		# Leave neck vertices with minor head influence attached to the body.
		head_vertices[vertex] = 1 if weight >= 0.5 else 0
	var kept := PackedInt32Array()
	for i in range(0, indices.size(), 3):
		if head_vertices[indices[i]] == 0 and head_vertices[indices[i + 1]] == 0 and head_vertices[indices[i + 2]] == 0:
			kept.append(indices[i])
			kept.append(indices[i + 1])
			kept.append(indices[i + 2])
	return kept


## Use Godot's mesh simplifier, preserving skin weights, UVs and material alpha.
## Pin a reduced index buffer: a giant shadow's orthographic footprint is always
## large in its 256 px viewport and distance-driven automatic LOD will not fire.
static func reduced_visual_mesh(source: Mesh) -> Mesh:
	if not source is ArrayMesh:
		return source
	var importer := ImporterMesh.from_mesh(source)
	if importer == null:
		return source
	importer.generate_lods(60.0, 25.0, [])
	var reduced := ArrayMesh.new()
	reduced.blend_shape_mode = source.blend_shape_mode
	for shape in importer.get_blend_shape_count():
		reduced.add_blend_shape(importer.get_blend_shape_name(shape))
	var simplified := false
	for surface in importer.get_surface_count():
		var arrays := importer.get_surface_arrays(surface)
		var original: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
		if original.size() >= 192:
			for level in importer.get_surface_lod_count(surface):
				var indices := importer.get_surface_lod_indices(surface, level)
				if indices.is_empty() or indices.size() >= original.size():
					continue
				arrays[Mesh.ARRAY_INDEX] = indices
				simplified = true
				if indices.size() <= original.size() * 0.28:
					break
		var shapes: Array[Array] = []
		for shape in importer.get_blend_shape_count():
			shapes.append(importer.get_surface_blend_shape_arrays(surface, shape))
		reduced.add_surface_from_arrays(importer.get_surface_primitive_type(surface),
				arrays, shapes, {}, importer.get_surface_format(surface))
		reduced.surface_set_material(surface, importer.get_surface_material(surface))
		reduced.surface_set_name(surface, importer.get_surface_name(surface))
	return reduced if simplified and reduced.get_surface_count() == source.get_surface_count() else source


static func load_character(paths: Array[String] = CANDIDATES) -> Rig:
	for path in paths:
		if FileAccess.file_exists(path):
			var rig := _load_model(path)
			if rig != null:
				return rig
	return make_whitebox()


static func _load_model(path: String) -> Rig:
	var data := FileAccess.get_file_as_bytes(path)
	# Read only the GLB container here. GLTFDocument owns meshes, skins, images and clips.
	if data.size() < 20 or data.decode_u32(0) != 0x46546c67 or data.decode_u32(4) != 2:
		return null
	var json_end := 20 + int(data.decode_u32(12))
	if json_end > data.size() or data.decode_u32(16) != 0x4e4f534a:
		return null
	var metadata: Variant = JSON.parse_string(data.slice(20, json_end).get_string_from_utf8())
	if not metadata is Dictionary:
		return null
	var extensions: Dictionary = metadata.get("extensions", {})
	var version := "glb"
	var humanoid := {}
	if extensions.has("VRMC_vrm"):
		version = "VRM 1.0"
		var entries: Dictionary = extensions["VRMC_vrm"].get("humanoid", {}).get("humanBones", {})
		for name_key: String in entries:
			humanoid[name_key] = int(entries[name_key].get("node", -1))
	elif extensions.has("VRM"):
		version = "VRM 0.x"
		var entries: Array = extensions["VRM"].get("humanoid", {}).get("humanBones", [])
		for entry: Dictionary in entries:
			humanoid[entry.get("bone", "")] = int(entry.get("node", -1))
	# These avatar extensions are optional for the native glTF scene. Keep their JSON
	# metadata while allowing Godot to import the portable base geometry and materials.
	var required: Array = metadata.get("extensionsRequired", [])
	var native_required := required.filter(func(extension: String) -> bool:
		return extension != "VRM" and not extension.begins_with("VRMC_"))
	if native_required.size() != required.size():
		metadata["extensionsRequired"] = native_required
		var json_bytes := JSON.stringify(metadata).to_utf8_buffer()
		while json_bytes.size() % 4 != 0:
			json_bytes.append(32)
		var rebuilt := data.slice(0, 20)
		rebuilt.append_array(json_bytes)
		rebuilt.append_array(data.slice(json_end))
		rebuilt.encode_u32(8, rebuilt.size())
		rebuilt.encode_u32(12, json_bytes.size())
		data = rebuilt

	var document := GLTFDocument.new()
	var state := GLTFState.new()
	if document.append_from_buffer(data, ProjectSettings.globalize_path(path.get_base_dir()), state) != OK:
		return null
	# Retain the native base-color textures, alpha mode, cutoff and face culling.
	for material: Material in state.get_materials():
		if material is BaseMaterial3D:
			material.shading_mode = BaseMaterial3D.SHADING_MODE_PER_PIXEL
	var scene := document.generate_scene(state) as Node3D
	if scene == null:
		return null
	var skeleton: Skeleton3D
	var hips_node := int(humanoid.get("hips", -1))
	if hips_node >= 0 and hips_node < state.get_nodes().size():
		skeleton = state.get_scene_node(hips_node) as Skeleton3D
	if skeleton == null and version == "glb":
		skeleton = _find(scene, &"Skeleton3D") as Skeleton3D
	if skeleton == null:
		scene.free()
		return null

	var bones := {}
	if version == "glb":
		bones = _map_bone_names(skeleton)
	else:
		var nodes := state.get_nodes()
		for human_name: String in humanoid:
			var node_index: int = humanoid[human_name]
			if node_index >= 0 and node_index < nodes.size() and state.get_scene_node(node_index) == skeleton:
				var index := skeleton.find_bone(nodes[node_index].resource_name)
				if index >= 0:
					bones[human_name] = index
	if not _valid_humanoid(skeleton, bones):
		scene.free()
		return null

	var facing := Node3D.new()
	facing.name = "ModelFacing"
	facing.add_child(scene)
	if version == "VRM 0.x":
		facing.rotation.y = PI
	elif version == "glb":
		facing.rotation.y = _generic_yaw(skeleton, bones)
	var rig := _finish(facing, skeleton, bones)
	if rig == null:
		facing.free()
		return null
	rig.source = path
	rig.format_version = version
	rig.player = _find(scene, &"AnimationPlayer") as AnimationPlayer
	if rig.player != null:
		rig.player.callback_mode_process = AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL
		for clip: StringName in rig.player.get_animation_list():
			var parts := String(clip).get_file().split("|")
			var key := _normalized_name(parts[-1])
			for state_name: String in CLIP_ALIASES:
				if key in CLIP_ALIASES[state_name] and not rig.clips.has(state_name):
					rig.clips[state_name] = clip
	return rig


static func _valid_humanoid(skeleton: Skeleton3D, bones: Dictionary) -> bool:
	if not bones.has("hips") or not bones.has("head"):
		return false
	for leg: Array in LEGS:
		for key: String in leg.slice(0, 3):
			if not bones.has(key):
				return false
		for i in range(1, 3):
			if not _is_ancestor(skeleton, bones[leg[i]], bones[leg[i - 1]]):
				return false
	return true


static func _is_ancestor(skeleton: Skeleton3D, bone: int, ancestor: int) -> bool:
	var parent := skeleton.get_bone_parent(bone)
	while parent >= 0 and parent != ancestor:
		parent = skeleton.get_bone_parent(parent)
	return parent == ancestor


static func _map_bone_names(skeleton: Skeleton3D) -> Dictionary:
	var names := {}
	for i in skeleton.get_bone_count():
		names[_normalized_name(skeleton.get_bone_name(i))] = i
	var result := {}
	for part: String in ["hips", "spine", "chest", "head"]:
		for alias: String in ALIASES[part]:
			if names.has(alias):
				result[part] = names[alias]
				break
	for side: String in ["left", "right"]:
		for part: String in ["UpperLeg", "LowerLeg", "Foot", "Toes", "UpperArm", "LowerArm", "Hand"]:
			for alias: String in ALIASES[part.to_lower()]:
				for key: String in [side + alias, alias + side, side[0] + alias, alias + side[0]]:
					if names.has(key) and not result.has(side + part):
						result[side + part] = names[key]
	return result


static func _normalized_name(value: String) -> String:
	var name_key := value.get_slice(":", value.get_slice_count(":") - 1).to_lower()
	for prefix: String in ["mixamorig", "bip001", "bip01", "j_bip_"]:
		name_key = name_key.trim_prefix(prefix)
	return name_key.trim_prefix("c_").replace("_", "").replace("-", "").replace(" ", "").replace(".", "")


static func _generic_yaw(skeleton: Skeleton3D, bones: Dictionary) -> float:
	var rest := _relative_transform(skeleton, null)
	var forward := Vector3.ZERO
	for leg: Array in LEGS:
		if bones.has(leg[3]):
			var toe := skeleton.get_bone_global_rest(bones[leg[3]]).origin
			forward += rest.basis * (toe - skeleton.get_bone_global_rest(bones[leg[2]]).origin)
	if Vector2(forward.x, forward.z).length_squared() < 0.000001:
		var left := skeleton.get_bone_global_rest(bones["leftUpperLeg"]).origin
		var right := skeleton.get_bone_global_rest(bones["rightUpperLeg"]).origin
		forward = (rest.basis * (left - right)).cross(Vector3.UP)
	return -atan2(forward.x, forward.z)


static func _find(node: Node, type: StringName) -> Node:
	if node.is_class(type):
		return node
	for child in node.get_children():
		var found := _find(child, type)
		if found != null:
			return found
	return null


static func _relative_transform(node: Node3D, stop: Node) -> Transform3D:
	var result := Transform3D.IDENTITY
	var next: Node = node
	while next != stop and next is Node3D:
		result = next.transform * result
		next = next.get_parent()
	return result


static func _mesh_bounds(node: Node3D, parent_transform: Transform3D, boxes: Array[AABB]) -> void:
	var combined := parent_transform * node.transform
	if node is MeshInstance3D and node.mesh != null:
		boxes.append(combined * node.get_aabb())
		# One high-detail character is enough in the main pass. Avoid multiplying a
		# user-installed high-poly skin by the directional cascade count.
		node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	for child in node.get_children():
		if child is Node3D:
			_mesh_bounds(child, combined, boxes)


static func _finish(facing: Node3D, skeleton: Skeleton3D, bones: Dictionary) -> Rig:
	var boxes: Array[AABB] = []
	_mesh_bounds(facing, Transform3D.IDENTITY, boxes)
	if boxes.is_empty():
		return null
	var bounds := boxes[0]
	for box in boxes:
		bounds = bounds.merge(box)
	if not bounds.position.is_finite() or not bounds.size.is_finite() or bounds.size.y <= 0.001:
		return null
	var root := Node3D.new()
	var height_scale := 1.0 / bounds.size.y
	var pelvis := _relative_transform(skeleton, null) * skeleton.get_bone_global_rest(bones["hips"]).origin
	var base := Vector3(pelvis.x, bounds.position.y, pelvis.z)
	facing.scale = Vector3.ONE * height_scale
	facing.position = -base * height_scale
	root.add_child(facing)
	var rig := Rig.new()
	rig.root = root
	rig.skeleton = skeleton
	rig.bones = bones
	rig.rest_to_rig = _relative_transform(skeleton, root)
	rig.normalized_bounds = AABB((bounds.position - base) * height_scale, bounds.size * height_scale)
	rig.seat_from_hips = _fit_seat(rig)
	return rig


static func _fit_seat(rig: Rig) -> Vector3:
	var hips: int = rig.bones["hips"]
	var joint := rig.rest_point(hips)
	var support := Vector3(0.0, -0.055, -0.055)
	var deepest := INF
	for node: MeshInstance3D in rig.root.find_children("*", "MeshInstance3D", true, false):
		if node.skin == null or node.mesh == null:
			continue
		var binds: Array[Transform3D] = []
		var hip_bind := -1
		for index in node.skin.get_bind_count():
			var name_key := node.skin.get_bind_name(index)
			var bone := node.skin.get_bind_bone(index) if name_key.is_empty() else rig.skeleton.find_bone(name_key)
			binds.append(rig.rest_to_rig * rig.skeleton.get_bone_global_rest(bone) *
					node.skin.get_bind_pose(index) if bone >= 0 else Transform3D.IDENTITY)
			if bone == hips:
				hip_bind = index
		if hip_bind < 0:
			continue
		for surface in node.mesh.get_surface_count():
			var arrays := node.mesh.surface_get_arrays(surface)
			if arrays[Mesh.ARRAY_BONES] == null:
				continue
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var bone_ids: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
			var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
			if vertices.is_empty() or bone_ids.is_empty() or bone_ids.size() != weights.size():
				continue
			@warning_ignore("integer_division")
			var stride := bone_ids.size() / vertices.size()
			for index in vertices.size():
				var start := index * stride
				var influence := 0.0
				for j in stride:
					if bone_ids[start + j] == hip_bind:
						influence += weights[start + j]
				if influence < 0.6:
					continue
				var offset := -joint
				for j in stride:
					var weight := weights[start + j]
					if weight > 0.0 and bone_ids[start + j] >= 0 and bone_ids[start + j] < binds.size():
						offset += (binds[bone_ids[start + j]] * vertices[index]) * weight
				if offset.z >= -0.024 or offset.y < -0.105 or absf(offset.x) > 0.14:
					continue
				if offset.y < deepest:
					deepest = offset.y
					support = Vector3(0, clampf(offset.y, -0.105, -0.023), clampf(offset.z, -0.105, -0.027))
	return support


static func make_whitebox(color: Color = Color("dedbd3")) -> Rig:
	var facing := Node3D.new()
	var skeleton := Skeleton3D.new()
	facing.add_child(skeleton)
	var bone_ids := {}
	var points := {
		"hips": Vector3(0, 0.51, 0), "spine": Vector3(0, 0.60, 0),
		"chest": Vector3(0, 0.72, 0), "head": Vector3(0, 0.85, 0),
	}
	var surface := SurfaceTool.new()
	surface.begin(Mesh.PRIMITIVE_TRIANGLES)
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.roughness = 0.89
	surface.set_material(material)
	_add_bone(skeleton, bone_ids, points, "hips", "")
	_add_bone(skeleton, bone_ids, points, "spine", "hips")
	_add_bone(skeleton, bone_ids, points, "chest", "spine")
	_add_bone(skeleton, bone_ids, points, "head", "chest")
	_box(surface, bone_ids["hips"], Vector3(0, 0.545, 0), Vector3(0.224, 0.112, 0.15))
	_box(surface, bone_ids["spine"], Vector3(0, 0.647, 0), Vector3(0.226, 0.155, 0.14))
	_box(surface, bone_ids["chest"], Vector3(0, 0.766, 0), Vector3(0.255, 0.150, 0.153))
	_box(surface, bone_ids["chest"], Vector3(0, 0.844, 0), Vector3(0.064, 0.067, 0.067))
	_box(surface, bone_ids["head"], Vector3(0, 0.922, 0.004), Vector3(0.131, 0.156, 0.131))
	_box(surface, bone_ids["head"], Vector3(0, 0.913, 0.073), Vector3(0.031, 0.031, 0.023))
	for side: String in ["left", "right"]:
		var sign_x := 1.0 if side == "left" else -1.0
		points[side + "UpperLeg"] = Vector3(sign_x * 0.066, 0.502, 0)
		points[side + "LowerLeg"] = Vector3(sign_x * 0.066, 0.276, 0.018)
		points[side + "Foot"] = Vector3(sign_x * 0.066, 0.042, 0)
		points[side + "Toes"] = Vector3(sign_x * 0.066, 0.018, 0.095)
		points[side + "UpperArm"] = Vector3(sign_x * 0.155, 0.812, 0)
		points[side + "LowerArm"] = Vector3(sign_x * 0.178, 0.657, 0.009)
		points[side + "Hand"] = Vector3(sign_x * 0.183, 0.521, 0.021)
		for chain: Array in [
			["hips", "UpperLeg", "LowerLeg", "Foot", "Toes"],
			["chest", "UpperArm", "LowerArm", "Hand"],
		]:
			var parent: String = chain[0]
			for part: String in chain.slice(1):
				var key := side + part
				_add_bone(skeleton, bone_ids, points, key, parent)
				parent = key
		_box(surface, bone_ids[side + "UpperLeg"], Vector3(sign_x * 0.066, 0.402, 0.005), Vector3(0.11, 0.238, 0.111))
		_box(surface, bone_ids[side + "LowerLeg"], Vector3(sign_x * 0.066, 0.161, 0.011), Vector3(0.088, 0.25, 0.088))
		_box(surface, bone_ids[side + "Foot"], Vector3(sign_x * 0.066, 0.03, 0.042), Vector3(0.069, 0.06, 0.143))
		_box(surface, bone_ids[side + "UpperArm"], Vector3(sign_x * 0.164, 0.742, 0.003), Vector3(0.079, 0.176, 0.084))
		_box(surface, bone_ids[side + "LowerArm"], Vector3(sign_x * 0.183, 0.595, 0.011), Vector3(0.063, 0.151, 0.067))
		_box(surface, bone_ids[side + "Hand"], Vector3(sign_x * 0.183, 0.504, 0.024), Vector3(0.065, 0.075, 0.056))
	skeleton.reset_bone_poses()
	var mesh_node := MeshInstance3D.new()
	skeleton.add_child(mesh_node)
	mesh_node.mesh = surface.commit()
	mesh_node.skin = skeleton.create_skin_from_rest_transforms()
	mesh_node.skeleton = NodePath("..")
	var rig := _finish(facing, skeleton, bone_ids)
	rig.source = "whitebox"
	rig.format_version = "procedural"
	return rig


static func _add_bone(skeleton: Skeleton3D, ids: Dictionary, points: Dictionary, key: String, parent: String) -> void:
	var id := skeleton.get_bone_count()
	skeleton.add_bone(key)
	var offset: Vector3 = points[key]
	if not parent.is_empty():
		skeleton.set_bone_parent(id, ids[parent])
		offset -= points[parent]
	skeleton.set_bone_rest(id, Transform3D(Basis.IDENTITY, offset))
	ids[key] = id


static func _box(surface: SurfaceTool, bone: int, center: Vector3, size: Vector3) -> void:
	var box := BoxMesh.new()
	box.size = size
	var arrays := box.get_mesh_arrays()
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	for i: int in arrays[Mesh.ARRAY_INDEX]:
		surface.set_normal(normals[i])
		surface.set_bones(PackedInt32Array([bone, 0, 0, 0]))
		surface.set_weights(PackedFloat32Array([1.0, 0.0, 0.0, 0.0]))
		surface.add_vertex(points[i] + center)
