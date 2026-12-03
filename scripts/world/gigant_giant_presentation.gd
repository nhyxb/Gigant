extends Node
## Composites the normalized character over the world and projects a separate silhouette into the terrain.

const FOREGROUND_HEIGHT_M := 3200.0
const SHADOW_HEIGHT_M := 400.0
const SHADOW_SIZE := 1.72

var foreground: SubViewport
var silhouette: SubViewport
var foreground_camera: Camera3D
var shadow_camera: Camera3D
var _layer: TextureRect


func setup(sun: DirectionalLight3D, ambient: Environment) -> void:
	foreground = _viewport("NormalizedCharacter")
	foreground_camera = Camera3D.new()
	foreground_camera.near = 0.008
	foreground_camera.far = 8.0
	var env := Environment.new()
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.78, 0.85, 1.0)
	env.ambient_light_sky_contribution = 0.0
	env.ambient_light_energy = maxf(0.60, ambient.ambient_light_energy)
	foreground_camera.environment = env
	foreground.add_child(foreground_camera)
	foreground_camera.make_current()

	var key := DirectionalLight3D.new()
	key.rotation = sun.rotation
	key.light_color = sun.light_color
	key.light_energy = sun.light_energy
	key.shadow_enabled = true
	key.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	key.directional_shadow_max_distance = 4.0
	key.shadow_bias = 0.033
	key.shadow_normal_bias = 0.25
	foreground.add_child(key)

	var canvas := CanvasLayer.new()
	canvas.layer = 0
	add_child(canvas)
	_layer = TextureRect.new()
	_layer.texture = foreground.get_texture()
	_layer.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_layer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	canvas.add_child(_layer)
	_layer.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_layer.hide()

	silhouette = _viewport("OrthogonalSilhouette")
	silhouette.size = Vector2i(256, 256)
	shadow_camera = Camera3D.new()
	shadow_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	shadow_camera.size = SHADOW_SIZE
	shadow_camera.near = 0.05
	shadow_camera.far = 6.0
	var light_basis := sun.global_basis.orthonormalized()
	shadow_camera.transform = Transform3D(light_basis, Vector3.UP * 0.48 + light_basis.z * 3.0)
	silhouette.add_child(shadow_camera)
	shadow_camera.make_current()


func _viewport(label: String) -> SubViewport:
	var target := SubViewport.new()
	target.name = label
	target.own_world_3d = true
	target.transparent_bg = true
	target.gui_disable_input = true
	target.render_target_update_mode = SubViewport.UPDATE_DISABLED
	add_child(target)
	return target


func update_view(camera: Camera3D, view: Transform3D, actor: Node3D, height_m: float,
		terrain: GigantTerrain, mobile: bool) -> void:
	var is_foreground: bool = actor.rig.root.get_parent() == foreground
	var is_shadow: bool = actor._distant.root.get_parent() == silhouette
	var actor_at := actor.get_global_transform_interpolated().origin
	_layer.visible = is_foreground
	foreground.render_target_update_mode = SubViewport.UPDATE_ALWAYS if is_foreground else SubViewport.UPDATE_DISABLED
	silhouette.render_target_update_mode = SubViewport.UPDATE_ALWAYS if is_shadow else SubViewport.UPDATE_DISABLED
	if is_foreground:
		var resolution := camera.get_viewport().get_visible_rect().size
		var target := Vector2i(resolution * (0.78 if mobile else 1.0)).max(Vector2i(2, 2))
		if target != foreground.size:
			foreground.size = target
		foreground_camera.keep_aspect = camera.keep_aspect
		foreground_camera.fov = camera.fov
		foreground_camera.h_offset = camera.h_offset / height_m
		foreground_camera.v_offset = camera.v_offset / height_m
		foreground_camera.transform = Transform3D(view.basis, (view.origin - actor_at) / height_m)
	if is_shadow:
		var basis := shadow_camera.basis
		var inv_size := 1.0 / (SHADOW_SIZE * height_m)
		# The ortho camera samples along the same direction as the world sun.
		# Terrain reconstructs its projected UV from the displaced world position.
		var strength := lerpf(0.33, 0.52, smoothstep(400.0, 1600.0, height_m))
		terrain.set_giant_shadow(silhouette.get_texture(), actor_at + Vector3.UP * (0.48 * height_m),
				basis.x * inv_size, -basis.y * inv_size, strength)
	else:
		terrain.set_giant_shadow(null, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, 0.0)
