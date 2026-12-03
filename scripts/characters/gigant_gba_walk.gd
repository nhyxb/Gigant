extends RefCounted
## Retarget the sampled gba walk in normalized model space. The archive contains no model.
## ADR-21 R2：腿部动作以 50 m 档为基准（抬脚/摆腿/落脚的真实时长与归一化角度曲线在每一档相同），
## 只有到达最高点后的悬停随体型延长；躯干与上体仍取同档剪辑，保留 gba 的体型侧摆律。

const Library = preload("res://data/animations/gba_walk.res")
## 烘焙档位，与 Library 的剪辑名一致。
const BAKED_HEIGHTS: Array[float] = [50.0, 100.0, 200.0, 400.0, 800.0, 1600.0, 3200.0]
## 腿部动作的基准档（ADR-21 R2）。
const REFERENCE_HEIGHT := 50.0
## gba 的 CONTACT_FRACTION：相位 [0, 0.6) 支撑、[0.6, 1.0) 摆动。
const CONTACT_FRACTION := 0.60
const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const CHAINS := [
	["hips", "spine", "chest", "upperChest", "neck", "head"],
	["leftShoulder", "leftUpperArm", "leftLowerArm", "leftHand"],
	["rightShoulder", "rightUpperArm", "rightLowerArm", "rightHand"],
	["leftUpperLeg", "leftLowerLeg", "leftFoot"],
	["rightUpperLeg", "rightLowerLeg", "rightFoot"],
]
const SIDES := ["left", "right"]
## 这些链属于「腿部动作」，统一按 50 m 基准重定时。
const LEG_CHAINS := [3, 4]

var _clip: Animation = Library.get_animation(&"50")
var _clip_height := REFERENCE_HEIGHT
var _reference: Animation = Library.get_animation(&"50")
var _rest_points: Dictionary = _clip.get_meta("rest_points")
var _reference_half_stride_ratio := float(_clip.get_meta("half_travel")) / REFERENCE_HEIGHT
## 参考剪辑摆动窗口的真实秒数（50 m 档）。
var _reference_window := 0.0
## 参考剪辑里鞋底首次到达峰值的摆动进度，0..1。
var _apex_progress := 0.77
var _skeleton: Skeleton3D
var _rig_to_skeleton: Quaternion
var _rig_to_skeleton_basis: Basis
var _hips: int
var _links: Array[Link] = []
var _phase := 0.0
var _apex := 0.77
var _pre_share := 0.0
var _hold_share := 0.0
var _pose_rotations: Dictionary[int, Quaternion] = {}
## 左右脚各自的（已重定时）相位。
var _leg_phase: Array[float] = [0.0, 0.0]


class Link:
	var bone: int
	var track: int
	var path: NodePath
	var aligned_rest: Quaternion
	var leg: bool


func _init(rig: Loader.Rig) -> void:
	_skeleton = rig.skeleton
	_rig_to_skeleton_basis = rig.rest_to_rig.basis.inverse()
	_rig_to_skeleton = _rig_to_skeleton_basis.orthonormalized().get_rotation_quaternion()
	_hips = rig.bones["hips"]
	_reference_window = _window_seconds(REFERENCE_HEIGHT)
	_apex_progress = _measure_apex()
	_apex = _apex_progress
	var alignment := {}
	for chain_index in CHAINS.size():
		var chain: Array = CHAINS[chain_index]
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
		var track := _clip.find_track(NodePath("Humanoid:" + source_slot), Animation.TYPE_ROTATION_3D)
		if track < 0:
			continue
		var link := Link.new()
		link.track = track
		link.path = NodePath("Humanoid:" + source_slot)
		link.bone = rig.bones[slot]
		link.leg = _is_leg(slot)
		var rest_basis := _skeleton.get_bone_global_rest(link.bone).basis.orthonormalized()
		var correction: Quaternion = alignment.get(slot, Quaternion.IDENTITY)
		link.aligned_rest = correction * _rig_to_skeleton.inverse() * rest_basis.get_rotation_quaternion()
		_links.append(link)


func sample(phase: float, height: float = REFERENCE_HEIGHT, window_seconds: float = 0.0) -> void:
	_phase = phase
	_select_clip(height)
	# ADR-21 R2：摆动窗口按「抬脚(50 m) → 悬停(随体型延长) → 落脚(50 m)」切分。
	var window := window_seconds if window_seconds > 0.0 else _reference_window
	var pre := _reference_window * _apex_progress
	var post := _reference_window * (1.0 - _apex_progress)
	var span := maxf(pre + post, 0.0001)
	var hold := maxf(window - span, 0.0)
	var swing_span := pre + hold + post
	_pre_share = pre / swing_span
	_hold_share = (pre + hold) / swing_span
	for foot in 2:
		_leg_phase[foot] = _retime(foot, phase)


## 把某只脚的相位重定时到 50 m 基准动作 + 顶点悬停。
func _retime(foot: int, phase: float) -> float:
	var offset := 0.0 if foot == 0 else 0.5
	var local := fposmod(phase + offset, 1.0)
	if local < CONTACT_FRACTION:
		# 支撑相不改时序；注意剪辑轨道按全局相位存键，这里必须回全局相位。
		return phase
	var u := (local - CONTACT_FRACTION) / (1.0 - CONTACT_FRACTION)
	var s := _apex
	if u <= _pre_share and _pre_share > 0.0001:
		s = _apex * (u / _pre_share)
	elif u >= _hold_share and _hold_share < 0.9999:
		s = _apex + (1.0 - _apex) * ((u - _hold_share) / (1.0 - _hold_share))
	return fposmod(CONTACT_FRACTION + (1.0 - CONTACT_FRACTION) * s - offset, 1.0)


## 按身高取最近烘焙档：躯干与上体的体型侧摆由各档剪辑承担。
func _select_clip(height: float) -> void:
	var best := BAKED_HEIGHTS[0]
	for candidate: float in BAKED_HEIGHTS:
		if absf(candidate - height) < absf(best - height):
			best = candidate
	if is_equal_approx(best, _clip_height):
		return
	var next := Library.get_animation(StringName(str(int(best))))
	if next == null:
		return
	_clip = next
	_clip_height = best
	for link in _links:
		if link.leg:
			continue
		var track := _clip.find_track(link.path, Animation.TYPE_ROTATION_3D)
		if track >= 0:
			link.track = track


func apply(weight: float) -> void:
	_pose_rotations.clear()
	for link in _links:
		var source := _reference if link.leg else _clip
		var phase := _leg_phase[_side_index(link)] if link.leg else _phase
		var track := link.track
		if link.leg:
			track = _reference.find_track(link.path, Animation.TYPE_ROTATION_3D)
			if track < 0:
				continue
		var action := source.rotation_track_interpolate(track, phase)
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
	var position := _position(side + "Sole", _reference, _leg_phase[foot])
	var source_neutral: Vector3 = _rest_points[side + "Foot"]
	position.x += neutral.x - source_neutral.x
	position.y = maxf(position.y, 0.0)
	position.z *= (stride / height) / _reference_half_stride_ratio
	return position * height


## 当前相位的骨盆位移（模型空间、以身高归一）。根位移的体型律由 `_upper_body_sway_scale` 决定，
## 该曲线已经烘进各档剪辑，测试用它核对侧摆随体型收窄。
func pelvis_offset() -> Vector3:
	return _position("pelvis")


func planted(foot: int) -> bool:
	var track := _reference.find_track(NodePath("Humanoid:" + SIDES[foot] + "Planted"), Animation.TYPE_VALUE)
	return bool(_reference.value_track_interpolate(track, _leg_phase[foot]))


## Foot at the apex of its retimed swing, or -1 while lifting or striking.
func apex_foot() -> int:
	for foot in 2:
		var local := fposmod(_phase + 0.5 * foot, 1.0)
		var swing := (local - CONTACT_FRACTION) / (1.0 - CONTACT_FRACTION)
		if _hold_share > _pre_share and swing > _pre_share and swing < _hold_share:
			return foot
	return -1


func _window_seconds(height: float) -> float:
	if not ClassDB.class_exists("GigantGiantSimulation"):
		return (1.0 - CONTACT_FRACTION) * 2.227
	var tier := 0
	var best := INF
	for index in range(7):
		var profile: Dictionary = GigantGiantSimulation.get_profile(index)
		var distance: float = absf(float(profile["height_m"]) - height)
		if distance < best:
			best = distance
			tier = index
	var nearest: Dictionary = GigantGiantSimulation.get_profile(tier)
	return float(nearest["swing_window_s"])


## 参考剪辑里「腿摆到最高」的那一帧：鞋底仍在峰值的最后一个采样。
## 取平台末端而不是起点——起点处大腿才刚抬起来，把悬停插在那里会看到腿在低角度停住。
func _measure_apex() -> float:
	var track := _reference.find_track(NodePath("Humanoid:leftSole"), Animation.TYPE_POSITION_3D)
	if track < 0:
		return 0.77
	var peak := -1e9
	for index in 2001:
		peak = maxf(peak, (_reference.position_track_interpolate(track, float(index) / 2000.0) as Vector3).y)
	var tolerance := peak * 0.0025
	for index in range(2000, -1, -1):
		var phase := float(index) / 2000.0
		if phase < CONTACT_FRACTION:
			break
		var y: float = (_reference.position_track_interpolate(track, phase) as Vector3).y
		if y >= peak - tolerance:
			return (phase - CONTACT_FRACTION) / (1.0 - CONTACT_FRACTION)
	return 0.77


func _is_leg(slot: String) -> bool:
	for chain: int in LEG_CHAINS:
		for key: String in CHAINS[chain]:
			if key == slot:
				return true
	return false


func _side_index(link: Link) -> int:
	return 0 if String(link.path).contains("left") else 1


func _position(track_name: String, source: Animation = null, phase: float = NAN) -> Vector3:
	var clip: Animation = _clip if source == null else source
	var path := NodePath("Humanoid:" + track_name)
	var track := clip.find_track(path, Animation.TYPE_POSITION_3D)
	if track < 0:
		return Vector3.ZERO
	return clip.position_track_interpolate(track, _phase if is_nan(phase) else phase)


func _parent_rotation(bone: int) -> Quaternion:
	if bone < 0:
		return Quaternion.IDENTITY
	if not _pose_rotations.has(bone):
		_pose_rotations[bone] = _parent_rotation(_skeleton.get_bone_parent(bone)) * _skeleton.get_bone_pose_rotation(bone)
	return _pose_rotations[bone]
