class_name GigantGbaWalkStop
extends RefCounted
## Retargets baked gba walk-stop ("后脚靠前脚" STOP_SETTLE) clips across all 7 height tiers
## (50–3,200 m) into normalized model space. The archive contains only pure bone keyframe data.

const Library = preload("res://data/animations/gba_walk_stop.res")
const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const GbaWalk = preload("res://scripts/characters/gigant_gba_walk.gd")

const BAKED_HEIGHTS: Array[float] = [50.0, 100.0, 200.0, 400.0, 800.0, 1600.0, 3200.0]
const CHAINS := GbaWalk.CHAINS
const SIDES := GbaWalk.SIDES


class Link:
	var bone: int
	var aligned_rest: Quaternion
	var link_index: int


class ClipEntry:
	var clip: Animation
	var duration: float
	var walk_half_travel: float
	var carry_end_z: float
	var rot_tracks: PackedInt32Array
	var pelvis_track: int
	var carry_track: int
	var left_sole_track: int
	var right_sole_track: int
	var left_planted_track: int
	var right_planted_track: int


var _skeleton: Skeleton3D
var _rig_to_skeleton: Quaternion
var _rig_to_skeleton_basis: Basis
var _hips: int
var _rest_points: Dictionary = {}
var _links: Array[Link] = []
var _entries: Dictionary = {}

var _low: ClipEntry
var _high: ClipEntry
var _tier_weight := 0.0
var _u := 0.0
var _pose_rotations: Dictionary[int, Quaternion] = {}


func _init(rig: Loader.Rig) -> void:
	_skeleton = rig.skeleton
	_rig_to_skeleton_basis = rig.rest_to_rig.basis.inverse()
	_rig_to_skeleton = _rig_to_skeleton_basis.orthonormalized().get_rotation_quaternion()
	_hips = rig.bones["hips"]

	var ref_clip := Library.get_animation(&"50_left") as Animation
	_rest_points = ref_clip.get_meta("rest_points")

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

	var link_paths: Array[NodePath] = []
	for slot: String in rig.bones:
		var source_slot := slot
		if rig.format_version == "VRM 1.0":
			if slot.ends_with("ThumbMetacarpal"):
				source_slot = slot.replace("Metacarpal", "Proximal")
			elif slot.ends_with("ThumbProximal"):
				source_slot = slot.replace("Proximal", "Intermediate")
		var path := NodePath("Humanoid:" + source_slot)
		if ref_clip.find_track(path, Animation.TYPE_ROTATION_3D) < 0:
			continue
		var link := Link.new()
		link.bone = rig.bones[slot]
		link.link_index = _links.size()
		var rest_basis := _skeleton.get_bone_global_rest(link.bone).basis.orthonormalized()
		var correction: Quaternion = alignment.get(slot, Quaternion.IDENTITY)
		link.aligned_rest = correction * _rig_to_skeleton.inverse() * rest_basis.get_rotation_quaternion()
		_links.append(link)
		link_paths.append(path)

	for h: float in BAKED_HEIGHTS:
		var h_int := int(h)
		for side: String in SIDES:
			var key := StringName("%d_%s" % [h_int, side])
			var clip := Library.get_animation(key) as Animation
			if clip == null:
				continue
			var entry := ClipEntry.new()
			entry.clip = clip
			entry.duration = float(clip.get_meta("duration"))
			entry.walk_half_travel = float(clip.get_meta("walk_half_travel"))
			entry.pelvis_track = clip.find_track(NodePath("Humanoid:pelvis"), Animation.TYPE_POSITION_3D)
			entry.carry_track = clip.find_track(NodePath("Humanoid:rootCarry"), Animation.TYPE_POSITION_3D)
			entry.left_sole_track = clip.find_track(NodePath("Humanoid:leftSole"), Animation.TYPE_POSITION_3D)
			entry.right_sole_track = clip.find_track(NodePath("Humanoid:rightSole"), Animation.TYPE_POSITION_3D)
			entry.left_planted_track = clip.find_track(NodePath("Humanoid:leftPlanted"), Animation.TYPE_VALUE)
			entry.right_planted_track = clip.find_track(NodePath("Humanoid:rightPlanted"), Animation.TYPE_VALUE)
			entry.carry_end_z = maxf(clip.position_track_interpolate(entry.carry_track, 1.0).z, 0.0001)
			var tracks := PackedInt32Array()
			tracks.resize(link_paths.size())
			for i in link_paths.size():
				tracks[i] = clip.find_track(link_paths[i], Animation.TYPE_ROTATION_3D)
			entry.rot_tracks = tracks
			_entries[key] = entry

	sample(0.0, BAKED_HEIGHTS[0], 0)


func sample(u: float, height_m: float, lead_foot: int) -> void:
	var low_idx := 0
	var high_idx := 0
	var weight := 0.0
	var last_idx := BAKED_HEIGHTS.size() - 1
	if height_m <= BAKED_HEIGHTS[0]:
		low_idx = 0
		high_idx = 0
	elif height_m >= BAKED_HEIGHTS[last_idx]:
		low_idx = last_idx
		high_idx = last_idx
	else:
		for i in range(last_idx):
			if height_m <= BAKED_HEIGHTS[i + 1]:
				low_idx = i
				high_idx = i + 1
				weight = clampf(inverse_lerp(BAKED_HEIGHTS[i], BAKED_HEIGHTS[i + 1], height_m), 0.0, 1.0)
				break
	var suffix := "left" if lead_foot == 0 else "right"
	_low = _entries[StringName("%d_%s" % [int(BAKED_HEIGHTS[low_idx]), suffix])]
	_high = _entries[StringName("%d_%s" % [int(BAKED_HEIGHTS[high_idx]), suffix])]
	_tier_weight = weight
	_u = clampf(u, 0.0, 1.0)


func apply(weight := 1.0) -> void:
	if _low == null or weight <= 0.0:
		return
	_pose_rotations.clear()
	for link in _links:
		var rot := _sample_rotation(link.link_index)
		var desired := _rig_to_skeleton * rot * link.aligned_rest
		if weight < 1.0:
			var base := _skeleton.get_bone_global_pose(link.bone).basis.orthonormalized().get_rotation_quaternion()
			desired = base.slerp(desired, weight)
		_pose_rotations[link.bone] = desired
	for link in _links:
		var parent := _parent_rotation(_skeleton.get_bone_parent(link.bone))
		_skeleton.set_bone_pose_rotation(link.bone, parent.inverse() * _pose_rotations[link.bone])
	var hips_pose := _skeleton.get_bone_global_pose(_hips)
	var pelvis := _sample_pelvis(_u)
	var rest := _skeleton.get_bone_global_rest(_hips).origin
	hips_pose.origin = hips_pose.origin.lerp(rest + _rig_to_skeleton_basis * pelvis, weight)
	_skeleton.set_bone_global_pose(_hips, hips_pose)


func baked_duration() -> float:
	if _low == null:
		return 0.95
	if _tier_weight <= 0.0 or _low == _high:
		return _low.duration
	return lerpf(_low.duration, _high.duration, _tier_weight)


func baked_walk_half_travel() -> float:
	if _low == null:
		return 13.93
	if _tier_weight <= 0.0 or _low == _high:
		return _low.walk_half_travel
	return lerpf(_low.walk_half_travel, _high.walk_half_travel, _tier_weight)


func carry_fraction(u: float) -> float:
	var cu := clampf(u, 0.0, 1.0)
	var first := clampf(_low.clip.position_track_interpolate(_low.carry_track, cu).z / _low.carry_end_z, 0.0, 1.0)
	if _tier_weight <= 0.0 or _low == _high:
		return first
	var second := clampf(_high.clip.position_track_interpolate(_high.carry_track, cu).z / _high.carry_end_z, 0.0, 1.0)
	return lerpf(first, second, _tier_weight)


func trail_world_progress(u: float, lead_foot: int) -> float:
	var cu := clampf(u, 0.0, 1.0)
	var trail_left := lead_foot != 0
	var z0 := _trail_world_z(0.0, trail_left)
	var z1 := _trail_world_z(1.0, trail_left)
	var zu := _trail_world_z(cu, trail_left)
	var raw := clampf((zu - z0) / maxf(z1 - z0, 0.0001), 0.0, 1.0)
	# Ensure monotonic forward peel as root carries ahead of the rear foot.
	return maxf(raw, smoothstep(0.02, 0.90, cu))


func trail_lift(u: float, lead_foot: int) -> float:
	var cu := clampf(u, 0.0, 1.0)
	var t_low := _low.right_sole_track if lead_foot == 0 else _low.left_sole_track
	var first := maxf(_low.clip.position_track_interpolate(t_low, cu).y, 0.0)
	if _tier_weight <= 0.0 or _low == _high:
		return first
	var t_high := _high.right_sole_track if lead_foot == 0 else _high.left_sole_track
	var second := maxf(_high.clip.position_track_interpolate(t_high, cu).y, 0.0)
	return lerpf(first, second, _tier_weight)


func trail_planted(u: float, lead_foot: int) -> bool:
	var cu := clampf(u, 0.0, 1.0)
	var entry := _low if _tier_weight < 0.5 else _high
	var track := entry.right_planted_track if lead_foot == 0 else entry.left_planted_track
	return bool(entry.clip.value_track_interpolate(track, cu))


func _sample_rotation(link_index: int) -> Quaternion:
	var t_low := _low.rot_tracks[link_index]
	var first := _low.clip.rotation_track_interpolate(t_low, _u) if t_low >= 0 else Quaternion.IDENTITY
	if _tier_weight <= 0.0 or _low == _high:
		return first
	var t_high := _high.rot_tracks[link_index]
	var second := _high.clip.rotation_track_interpolate(t_high, _u) if t_high >= 0 else Quaternion.IDENTITY
	return first.slerp(second, _tier_weight)


func _sample_pelvis(u: float) -> Vector3:
	var first := _low.clip.position_track_interpolate(_low.pelvis_track, u)
	if _tier_weight <= 0.0 or _low == _high:
		return first
	var second := _high.clip.position_track_interpolate(_high.pelvis_track, u)
	return first.lerp(second, _tier_weight)


func _trail_world_z(u: float, trail_left: bool) -> float:
	var sole_low := _low.left_sole_track if trail_left else _low.right_sole_track
	var first := _low.clip.position_track_interpolate(_low.carry_track, u).z + _low.clip.position_track_interpolate(sole_low, u).z
	if _tier_weight <= 0.0 or _low == _high:
		return first
	var sole_high := _high.left_sole_track if trail_left else _high.right_sole_track
	var second := _high.clip.position_track_interpolate(_high.carry_track, u).z + _high.clip.position_track_interpolate(sole_high, u).z
	return lerpf(first, second, _tier_weight)


func _parent_rotation(bone: int) -> Quaternion:
	if bone < 0:
		return Quaternion.IDENTITY
	if not _pose_rotations.has(bone):
		_pose_rotations[bone] = _parent_rotation(_skeleton.get_bone_parent(bone)) * _skeleton.get_bone_pose_rotation(bone)
	return _pose_rotations[bone]
