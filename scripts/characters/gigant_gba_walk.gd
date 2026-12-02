extends RefCounted
## Retarget the sampled gba walk in normalized model space. The archive contains no model.

const Library = preload("res://data/animations/gba_walk.res")
const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const CHAINS := [
	["hips", "spine", "chest", "upperChest", "neck", "head"],
	["leftShoulder", "leftUpperArm", "leftLowerArm", "leftHand"],
	["rightShoulder", "rightUpperArm", "rightLowerArm", "rightHand"],
	["leftUpperLeg", "leftLowerLeg", "leftFoot"],
	["rightUpperLeg", "rightLowerLeg", "rightFoot"],
]
const SIDES := ["left", "right"]

var _clips: Array[Animation] = [
	Library.get_animation(&"50"), Library.get_animation(&"100"), Library.get_animation(&"200"),
]
var _rest_points: Dictionary = _clips[0].get_meta("rest_points")
var _skeleton: Skeleton3D
var _rig_to_skeleton: Quaternion
var _rig_to_skeleton_basis: Basis
var _hips: int
var _links: Array[Link] = []
var _low: Animation
var _high: Animation
var _tier_weight := 0.0
var _phase := 0.0
var _pose_rotations: Dictionary[int, Quaternion] = {}


class Link:
	var bone: int
	var track: int
	var aligned_rest: Quaternion


func _init(rig: Loader.Rig) -> void:
	_skeleton = rig.skeleton
	_rig_to_skeleton_basis = rig.rest_to_rig.basis.inverse()
	_rig_to_skeleton = _rig_to_skeleton_basis.orthonormalized().get_rotation_quaternion()
	_hips = rig.bones["hips"]
	var alignment := {}
	for chain: Array in CHAINS:
		var previous := ""
		for slot: String in chain:
			if not rig.bones.has(slot) or not _rest_points.has(slot):
				continue
			if not previous.is_empty():
				var source: Vector3 = _rest_points[slot] - _rest_points[previous]
				var target := rig.rest_point(rig.bones[slot]) - rig.rest_point(rig.bones[previous])
				if source.length_squared() > 0.000001 and target.length_squared() > 0.000001:
					alignment[previous] = Quaternion(target.normalized(), source.normalized())
			previous = slot
	for side: String in SIDES:
		if rig.bones.has(side + "Toes"):
			var toes: Vector3 = _rest_points[side + "Toes"] - _rest_points[side + "Foot"]
			var target := rig.rest_point(rig.bones[side + "Toes"]) - rig.rest_point(rig.bones[side + "Foot"])
			if Vector2(toes.x, toes.z).length_squared() > 0.000001 and Vector2(target.x, target.z).length_squared() > 0.000001:
				var toe_yaw := Quaternion(Vector3.UP, atan2(toes.x, toes.z) - atan2(target.x, target.z))
				alignment[side + "Foot"] = toe_yaw
				alignment[side + "Toes"] = toe_yaw

	for slot: String in rig.bones:
		var source_slot := slot
		if rig.format_version == "VRM 1.0":
			if slot.ends_with("ThumbMetacarpal"):
				source_slot = slot.replace("Metacarpal", "Proximal")
			elif slot.ends_with("ThumbProximal"):
				source_slot = slot.replace("Proximal", "Intermediate")
		var track := _clips[0].find_track(NodePath("Humanoid:" + source_slot), Animation.TYPE_ROTATION_3D)
		if track < 0:
			continue
		var link := Link.new()
		link.track = track
		link.bone = rig.bones[slot]
		var rest_basis := _skeleton.get_bone_global_rest(link.bone).basis.orthonormalized()
		var correction: Quaternion = alignment.get(slot, Quaternion.IDENTITY)
		link.aligned_rest = correction * _rig_to_skeleton.inverse() * rest_basis.get_rotation_quaternion()
		_links.append(link)


func sample(phase: float, height: float) -> void:
	var slot := 0 if height < 100.0 else 1
	_low = _clips[slot]
	_high = _clips[slot + 1]
	_tier_weight = clampf(inverse_lerp(50.0 * (1 << slot), 100.0 * (1 << slot), height), 0.0, 1.0)
	_phase = phase


func apply(weight: float) -> void:
	_pose_rotations.clear()
	for link in _links:
		var action := _rotation(link.track)
		var desired := _rig_to_skeleton * action * link.aligned_rest
		if weight < 1.0:
			var base := _skeleton.get_bone_global_pose(link.bone).basis.orthonormalized().get_rotation_quaternion()
			desired = base.slerp(desired, weight)
		_pose_rotations[link.bone] = desired

	for link in _links:
		var parent := _parent_rotation(_skeleton.get_bone_parent(link.bone))
		_skeleton.set_bone_pose_rotation(link.bone, parent.inverse() * _pose_rotations[link.bone])
	var hips_pose := _skeleton.get_bone_global_pose(_hips)
	var pelvis := _position("pelvis")
	var rest := _skeleton.get_bone_global_rest(_hips).origin
	hips_pose.origin = hips_pose.origin.lerp(rest + _rig_to_skeleton_basis * pelvis, weight)
	_skeleton.set_bone_global_pose(_hips, hips_pose)


func sole(foot: int, neutral: Vector3, height: float, stride: float) -> Vector3:
	var side: String = SIDES[foot]
	var position := _position(side + "Sole")
	var reference_half_stride := lerpf(float(_low.get_meta("half_travel")), float(_high.get_meta("half_travel")), _tier_weight)
	var source_neutral: Vector3 = _rest_points[side + "Foot"]
	position.x += neutral.x - source_neutral.x
	position.y = maxf(position.y, 0.0)
	position.z *= stride / reference_half_stride
	return position * height


func planted(foot: int) -> bool:
	var clip := _low if _tier_weight < 0.5 else _high
	var track := clip.find_track(NodePath("Humanoid:" + SIDES[foot] + "Planted"), Animation.TYPE_VALUE)
	return bool(clip.value_track_interpolate(track, _phase))


func _rotation(track: int) -> Quaternion:
	var first := _low.rotation_track_interpolate(track, _phase)
	if _tier_weight == 0.0:
		return first
	return first.slerp(_high.rotation_track_interpolate(track, _phase), _tier_weight)


func _position(track_name: String) -> Vector3:
	var path := NodePath("Humanoid:" + track_name)
	var track := _low.find_track(path, Animation.TYPE_POSITION_3D)
	var first := _low.position_track_interpolate(track, _phase)
	if _tier_weight == 0.0:
		return first
	return first.lerp(_high.position_track_interpolate(track, _phase), _tier_weight)


func _parent_rotation(bone: int) -> Quaternion:
	if bone < 0:
		return Quaternion.IDENTITY
	if not _pose_rotations.has(bone):
		_pose_rotations[bone] = _parent_rotation(_skeleton.get_bone_parent(bone)) * _skeleton.get_bone_pose_rotation(bone)
	return _pose_rotations[bone]
