extends RefCounted
## 阶段 2 第三步：外部低模日式建筑包目录映射 + 运行期归一化 + 零依赖白模回退（ADR-17 §1/§2）。
##
## 设计约定：
##   * 严格跳过全部 *_module_* 拼装墙片与小道具，只接入 15 栋成品独立建筑；
##   * 不对 assets/external/ 使用静态 preload（公开仓库删除外部包后零报错运行）；
##   * 外部资源存在时复用唯一共享 palette32_tone.png StandardMaterial3D（及可选玻璃材质），
##     并在不修改原始 .glb 的前提下于运行期对齐底面中心原点、补足 5.0 m 地基基座防悬空；
##   * 正式沙盒可优先用 Kenney CC0 成品楼替换近景原型（ADR-17 补充决策）。
##   * 缺失外部资源（或 force_whitebox = true）时自动回退至共享单材质程序化低面数白模（LOD0/LOD1）。

const ZONE_SUBURB := 1
const ZONE_RESIDENTIAL := 2
const ZONE_COMMERCIAL := 4
const ZONE_INDUSTRIAL := 8
const ZONE_CBD := 16

const FOUNDATION_DEPTH_M := 5.0
const SLATE_PALETTE_UV := Vector2(0.4375, 0.875) # palette32 index 27 (#5E5B57)，Godot V=0 在顶
const CREAM_UV := Vector2(0.0625, 0.125)
const TEAL_UV := Vector2(0.1875, 0.125)
const OCHRE_UV := Vector2(0.3125, 0.125)
const BROWN_UV := Vector2(0.4375, 0.125)
const COFFEE_UV := Vector2(0.5625, 0.125)
const WOOD_UV := Vector2(0.6875, 0.125)
const RED_UV := Vector2(0.8125, 0.125)
const METAL_UV := Vector2(0.9375, 0.125)
const INDIGO_UV := Vector2(0.3125, 0.375)
const SKIN_UV := Vector2(0.6875, 0.375)
const STONE_UV := Vector2(0.8125, 0.375)
const IRON_UV := Vector2(0.9375, 0.375)
const WHITE_UV := Vector2(0.0625, 0.625)
const SKIN_SHADE_UV := Vector2(0.0625, 0.875)
const KON_DARK_UV := Vector2(0.1875, 0.875)
const BUILDING_PALETTE_COLORS := {
	SLATE_PALETTE_UV: Color("#5e5b57"), CREAM_UV: Color("#d8c4a0"), TEAL_UV: Color("#567b7b"),
	OCHRE_UV: Color("#bb8959"), BROWN_UV: Color("#805b43"), COFFEE_UV: Color("#52433d"),
	WOOD_UV: Color("#aa785a"), RED_UV: Color("#a45142"), METAL_UV: Color("#839097"),
	INDIGO_UV: Color("#4c5d70"), SKIN_UV: Color("#d8a78b"), STONE_UV: Color("#8d8580"),
	IRON_UV: Color("#605f63"), WHITE_UV: Color("#e2dcd0"), SKIN_SHADE_UV: Color("#a87b6b"),
	KON_DARK_UV: Color("#454956"),
}
const MOBILE_HEAVY_IDS := [
	"tb_mansion_10f_01",
	"tb_danchi_5f_01",
	"tb_tower_mansion_24f_01",
	"tb_danchi_4f_01",
	"tb_mansion_5f_01",
]

const KENNEY_ROOT := "res://assets/models/kenney_city"
const KENNEY_SHADOW_END_M := 52.0
const KENNEY_SHADOW_START_M := 28.0
const AUTHORED_MODEL_BASE := 1000
const AUTHORED_FOUNDATION := 0.28
const AUTHORED_ROOF := preload("res://assets/shaders/gigant_city_roof_palette.gdshader")
const KENNEY_FOUNDATION_UV := {
	"commercial": Vector2(0.4443359375, 0.7568359375),
	"industrial": Vector2(0.0693359375, 0.7568359375),
	"suburban": Vector2(0.0693359375, 0.7568359375),
}
# Overrides only the presentation of an existing archetype; never reorder the IDs below.
const KENNEY_BUILDINGS := {
	"tb_tower_mansion_24f_01": "commercial/building-skyscraper-d",
	"tb_mansion_10f_01": "commercial/building-l",
	"tb_office_building_8f_01": "commercial/building-skyscraper-a",
	"tb_tenant_building_7f_01": "commercial/building-f",
	"tb_pencil_building_6f_01": "commercial/building-d",
	"tb_shop_house_3f_01": "commercial/building-c",
	"tb_kanban_shop_2f_01": "commercial/building-a",
	"tb_mansion_5f_01": "commercial/building-h",
	"tb_danchi_5f_01": "commercial/building-k",
	"tb_danchi_4f_01": "commercial/building-g",
	"tb_wooden_apartment_2f_01": "suburban/building-type-k",
	"tb_warehouse_workshop_01": "industrial/building-h",
	"tb_parking_garage_3f_01": "industrial/building-p",
	"tb_house_tile_2f_01": "suburban/building-type-q",
	"tb_house_modern_2f_01": "suburban/building-type-i",
}

const BUILDING_SPECS := [
	# CBD（高层核心）
	{
		"id": "tb_tower_mansion_24f_01",
		"zone_mask": ZONE_CBD,
		"min_floors": 18,
		"max_floors": 40,
		"size": Vector3(24.0, 82.1, 24.0),
		"color": Color(0.56, 0.66, 0.78),
		"has_lod1": true,
		"has_lod2": true,
	},
	{
		"id": "tb_mansion_10f_01",
		"zone_mask": ZONE_CBD | ZONE_RESIDENTIAL,
		"min_floors": 8,
		"max_floors": 24,
		"size": Vector3(27.1, 33.1, 12.3),
		"color": Color(0.76, 0.72, 0.66),
		"has_lod1": true,
		"has_lod2": true,
	},
	{
		"id": "tb_office_building_8f_01",
		"zone_mask": ZONE_CBD | ZONE_COMMERCIAL,
		"min_floors": 6,
		"max_floors": 20,
		"size": Vector3(16.1, 33.0, 15.8),
		"color": Color(0.58, 0.64, 0.70),
		"has_lod1": true,
		"has_lod2": false,
	},
	# Commercial（商业区）
	{
		"id": "tb_tenant_building_7f_01",
		"zone_mask": ZONE_COMMERCIAL,
		"min_floors": 4,
		"max_floors": 9,
		"size": Vector3(8.1, 25.8, 17.2),
		"color": Color(0.74, 0.66, 0.56),
		"has_lod1": true,
		"has_lod2": false,
	},
	{
		"id": "tb_pencil_building_6f_01",
		"zone_mask": ZONE_COMMERCIAL,
		"min_floors": 4,
		"max_floors": 8,
		"size": Vector3(5.1, 22.0, 13.3),
		"color": Color(0.66, 0.72, 0.76),
		"has_lod1": true,
		"has_lod2": false,
	},
	{
		"id": "tb_shop_house_3f_01",
		"zone_mask": ZONE_COMMERCIAL,
		"min_floors": 2,
		"max_floors": 4,
		"size": Vector3(7.0, 12.1, 11.2),
		"color": Color(0.80, 0.66, 0.52),
		"has_lod1": true,
		"has_lod2": false,
	},
	{
		"id": "tb_kanban_shop_2f_01",
		"zone_mask": ZONE_COMMERCIAL,
		"min_floors": 1,
		"max_floors": 3,
		"size": Vector3(7.0, 8.2, 11.3),
		"color": Color(0.76, 0.60, 0.48),
		"has_lod1": false,
		"has_lod2": false,
	},
	# Residential（住宅区）
	{
		"id": "tb_mansion_5f_01",
		"zone_mask": ZONE_RESIDENTIAL,
		"min_floors": 3,
		"max_floors": 7,
		"size": Vector3(21.1, 18.6, 12.3),
		"color": Color(0.82, 0.74, 0.64),
		"has_lod1": true,
		"has_lod2": false,
	},
	{
		"id": "tb_danchi_5f_01",
		"zone_mask": ZONE_RESIDENTIAL,
		"min_floors": 4,
		"max_floors": 7,
		"size": Vector3(40.6, 17.3, 10.0),
		"color": Color(0.78, 0.76, 0.70),
		"has_lod1": true,
		"has_lod2": true,
	},
	{
		"id": "tb_danchi_4f_01",
		"zone_mask": ZONE_RESIDENTIAL,
		"min_floors": 3,
		"max_floors": 6,
		"size": Vector3(27.1, 14.5, 10.0),
		"color": Color(0.74, 0.75, 0.71),
		"has_lod1": true,
		"has_lod2": false,
	},
	{
		"id": "tb_wooden_apartment_2f_01",
		"zone_mask": ZONE_RESIDENTIAL | ZONE_SUBURB,
		"min_floors": 2,
		"max_floors": 3,
		"size": Vector3(12.3, 7.9, 9.0),
		"color": Color(0.68, 0.56, 0.44),
		"has_lod1": true,
		"has_lod2": false,
	},
	# Industrial（工业区）
	{
		"id": "tb_warehouse_workshop_01",
		"zone_mask": ZONE_INDUSTRIAL,
		"min_floors": 1,
		"max_floors": 4,
		"size": Vector3(12.9, 8.4, 17.2),
		"color": Color(0.55, 0.58, 0.60),
		"has_lod1": true,
		"has_lod2": true,
	},
	{
		"id": "tb_parking_garage_3f_01",
		"zone_mask": ZONE_INDUSTRIAL | ZONE_COMMERCIAL,
		"min_floors": 1,
		"max_floors": 4,
		"size": Vector3(16.0, 12.1, 32.3),
		"color": Color(0.62, 0.62, 0.60),
		"has_lod1": true,
		"has_lod2": false,
	},
	# Suburb（郊野低密度 / 低层住宅）
	{
		"id": "tb_house_tile_2f_01",
		"zone_mask": ZONE_SUBURB | ZONE_RESIDENTIAL,
		"min_floors": 1,
		"max_floors": 2,
		"size": Vector3(10.2, 10.5, 9.2),
		"color": Color(0.72, 0.62, 0.52),
		"has_lod1": true,
		"has_lod2": false,
	},
	{
		"id": "tb_house_modern_2f_01",
		"zone_mask": ZONE_SUBURB | ZONE_RESIDENTIAL,
		"min_floors": 1,
		"max_floors": 2,
		"size": Vector3(7.6, 7.0, 10.5),
		"color": Color(0.78, 0.80, 0.78),
		"has_lod1": true,
		"has_lod2": false,
	},
]


## 引用容器：规避 Godot 4 PackedArray 传参/赋值 Copy-on-Write 导致原地追加失效。
class MeshBuf:
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var uvs := PackedVector2Array()
	var cols := PackedColorArray()
	var idx := PackedInt32Array()


static func _resource_or_file_exists(res_path: String) -> bool:
	return ResourceLoader.exists(res_path) or FileAccess.file_exists(res_path)


static func has_external_pack(external_root: String = "res://assets/external/LowPolyJapaneseTownBuildings") -> bool:
	var pal := external_root.path_join("palette/palette32_tone.png")
	var sample := external_root.path_join("models/tb_mansion_5f_01.glb")
	return _resource_or_file_exists(pal) and _resource_or_file_exists(sample)


static func load_and_register(
		renderer: GigantCityRenderer,
		external_root: String = "res://assets/external/LowPolyJapaneseTownBuildings",
		force_whitebox: bool = false,
		is_mobile: bool = false,
		lightweight_lod2: bool = false,
		prefer_kenney: bool = false,
		authored_city: bool = false,
		authored_s0_radius: float = 0.0) -> Dictionary:
	assert(renderer != null, "GigantBuildingCatalog: renderer must not be null")
	renderer.set_foundation_depth_m(FOUNDATION_DEPTH_M)

	var use_external := (not force_whitebox) and has_external_pack(external_root)
	var shared_palette_mat: StandardMaterial3D = null
	var shared_glass_mat: StandardMaterial3D = null
	var shared_whitebox_mat: StandardMaterial3D = _make_whitebox_material()

	if use_external:
		var pal_tex := _load_texture(external_root.path_join("palette/palette32_tone.png"))
		if pal_tex != null:
			shared_palette_mat = StandardMaterial3D.new()
			shared_palette_mat.albedo_texture = pal_tex
			shared_palette_mat.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
			shared_palette_mat.roughness = 0.65
			shared_palette_mat.metallic = 0.0
			shared_palette_mat.cull_mode = BaseMaterial3D.CULL_DISABLED

			shared_glass_mat = StandardMaterial3D.new()
			shared_glass_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			shared_glass_mat.albedo_color = Color(0.72, 0.88, 0.93, 0.28)
			shared_glass_mat.roughness = 0.12
			shared_glass_mat.metallic = 0.0
			shared_glass_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
		else:
			use_external = false

	var kenney_materials := {}
	if prefer_kenney and not force_whitebox:
		# Reserve part of the frame for terrain, characters, proxies, and effects.
		if is_mobile:
			renderer.configure_kenney_lod(KENNEY_SHADOW_END_M, 400.0, 92000 if authored_city else 155000, 2)
		else:
			renderer.configure_kenney_lod(KENNEY_SHADOW_END_M, 850.0, 850000 if authored_city else 1000000, 4)
		if authored_city:
			renderer.configure_authored_full_models(72.0 if is_mobile else 120.0,
					36.0 if is_mobile else 88.0, authored_s0_radius)
		for kit: String in KENNEY_FOUNDATION_UV:
			var texture := _load_texture(KENNEY_ROOT.path_join(kit).path_join("Textures/colormap.png"))
			if texture == null:
				continue
			var mat := StandardMaterial3D.new()
			mat.albedo_texture = texture
			mat.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
			mat.roughness = 0.85
			mat.cull_mode = BaseMaterial3D.CULL_DISABLED
			kenney_materials[kit] = mat

	var kenney_ids := PackedStringArray()
	var arch_cap := 512 if is_mobile else 1024
	# The whole detail budget must fit even if a district repeats the cheapest model.
	var kenney_arch_cap := arch_cap if is_mobile else 1536
	var lod0_count := 0
	var lod1_count := 0
	var lod2_count := 0
	var styled_lod2_count := 0
	var loaded_ids: PackedStringArray = PackedStringArray()
	var aabb_samples := {}

	for i in range(BUILDING_SPECS.size()):
		var spec: Dictionary = BUILDING_SPECS[i]
		var bid := String(spec["id"])
		assert(not bid.contains("_module_"), "Finished building spec must never include _module_")

		var lod0_mesh: ArrayMesh = null
		var lod1_mesh: ArrayMesh = null
		var lod2_mesh: ArrayMesh = null
		var palette_lod2: ArrayMesh = null
		var nat_size: Vector3 = spec["size"]

		var kenney_path: String = KENNEY_BUILDINGS.get(bid, "")
		var kit := kenney_path.get_slice("/", 0)
		if kenney_materials.has(kit):
			var res := _load_and_normalize_glb(KENNEY_ROOT.path_join(kenney_path + ".glb"),
					kenney_materials[kit], null, nat_size, KENNEY_FOUNDATION_UV[kit])
			lod0_mesh = res.get("mesh", null)
			if lod0_mesh != null:
				# Both batches share the original geometry and atlas. Shadow casting is per batch.
				lod1_mesh = lod0_mesh
				kenney_ids.append(bid)
				lod0_count += 1
				lod1_count += 1
				aabb_samples[bid] = {
					"natural_size": nat_size,
					"aabb": lod0_mesh.get_aabb(),
					"surfaces": lod0_mesh.get_surface_count(),
					"lod0_tris": lod0_mesh.surface_get_array_index_len(0) / 3,
					"lod1_tris": lod1_mesh.surface_get_array_index_len(0) / 3,
				}

		if lod0_mesh == null and use_external:
			var p0 := external_root.path_join("models/%s.glb" % bid)
			var p1 := external_root.path_join("LODs/%s_LOD1.glb" % bid)
			var p2 := external_root.path_join("LODs/%s_LOD2.glb" % bid)
			var promote_mobile := is_mobile and (bid in MOBILE_HEAVY_IDS) and bool(spec["has_lod1"]) and _resource_or_file_exists(p1)
			var ext_has_lod2 := false
			if promote_mobile:
				var r_m0 := _load_and_normalize_glb(p1, shared_palette_mat, shared_glass_mat)
				if r_m0.get("mesh", null) != null:
					lod0_mesh = r_m0["mesh"]
					nat_size = r_m0["natural_size"]
				if bool(spec["has_lod2"]) and _resource_or_file_exists(p2):
					var r_m1 := _load_and_normalize_glb(p2, shared_palette_mat, shared_glass_mat)
					lod1_mesh = r_m1.get("mesh", null)
				var styled_l2 := _build_styled_japanese_lod2(bid, nat_size, shared_palette_mat)
				if lod1_mesh == null:
					lod1_mesh = styled_l2
				lod2_mesh = styled_l2
				styled_lod2_count += 1
			else:
				var res0 := _load_and_normalize_glb(p0, shared_palette_mat, shared_glass_mat)
				if res0.get("mesh", null) != null:
					lod0_mesh = res0["mesh"]
					nat_size = res0["natural_size"]
				if bool(spec["has_lod1"]) and _resource_or_file_exists(p1):
					var res1 := _load_and_normalize_glb(p1, shared_palette_mat, shared_glass_mat)
					lod1_mesh = res1.get("mesh", null)
				if bool(spec["has_lod2"]) and _resource_or_file_exists(p2):
					var res2 := _load_and_normalize_glb(p2, shared_palette_mat, shared_glass_mat)
					lod2_mesh = res2.get("mesh", null)
					ext_has_lod2 = (lod2_mesh != null)
				if is_mobile or lightweight_lod2 or lod2_mesh == null:
					lod2_mesh = _build_styled_japanese_lod2(bid, nat_size, shared_palette_mat)
					styled_lod2_count += 1
				else:
					palette_lod2 = _build_styled_japanese_lod2(bid, nat_size, shared_palette_mat)
					styled_lod2_count += 1
			if lod0_mesh != null and i < 5:
				aabb_samples[bid] = {
					"natural_size": nat_size,
					"aabb": lod0_mesh.get_aabb(),
					"surfaces": lod0_mesh.get_surface_count(),
				}

			if lod0_mesh != null:
				lod0_count += 1
			if lod1_mesh != null:
				lod1_count += 1
			if ext_has_lod2:
				lod2_count += 1

		if lod0_mesh == null:
			# 白模回退路径（单共享材质 + 5 m 地基基座，LOD0/LOD1）。
			var wb_col: Color = spec["color"]
			lod0_mesh = _build_whitebox_mesh(nat_size, wb_col, true, shared_whitebox_mat)
			lod1_mesh = _build_whitebox_mesh(nat_size, wb_col, false, shared_whitebox_mat)
			lod2_mesh = _build_styled_japanese_lod2(bid, nat_size, shared_whitebox_mat)
			styled_lod2_count += 1
			lod0_count += 1
			lod1_count += 1
			if i < 5 and not aabb_samples.has(bid):
				aabb_samples[bid] = {
					"natural_size": nat_size,
					"aabb": lod0_mesh.get_aabb(),
					"surfaces": lod0_mesh.get_surface_count(),
				}

		renderer.register_archetype(
				i,
				int(spec["zone_mask"]),
				int(spec["min_floors"]),
				int(spec["max_floors"]),
				nat_size,
				spec["color"],
				lod0_mesh,
				lod1_mesh,
				lod2_mesh,
				kenney_arch_cap if lod0_mesh == lod1_mesh else arch_cap,
				palette_lod2)
		loaded_ids.append(bid)

	# 共享远景与桥梁占位池（零外部依赖，单材质低面数）。
	var authored_shadow_materials: Array[ShaderMaterial] = []
	var authored_count := _register_authored_models(renderer, kenney_materials, shared_whitebox_mat,
			2048 if is_mobile else 4096, authored_shadow_materials) if authored_city else 0
	var view_sides := (1 if is_mobile else 2) if authored_city else 0
	var s0_far_mesh := _build_s0_far_unit_mesh(not authored_city, view_sides)
	var s0_far_mat := ShaderMaterial.new()
	s0_far_mat.shader = preload("res://assets/shaders/gigant_building_far.gdshader")
	s0_far_mat.set_shader_parameter("u_authored_facade", authored_city)
	s0_far_mat.set_shader_parameter("u_crossfade_lod", authored_city)
	s0_far_mat.set_shader_parameter("u_view_proxy", view_sides)
	var s1_proxy_mesh := s0_far_mesh if authored_city else _build_s1_proxy_unit_mesh()
	var s1_proxy_mat := ShaderMaterial.new()
	s1_proxy_mat.shader = s0_far_mat.shader if authored_city else preload("res://assets/shaders/gigant_city_proxy.gdshader")
	if authored_city:
		s1_proxy_mat.set_shader_parameter("u_authored_facade", true)
		s1_proxy_mat.set_shader_parameter("u_view_proxy", view_sides)
	var bridge_mesh := _build_bridge_mesh()
	var bridge_mat := StandardMaterial3D.new()
	bridge_mat.vertex_color_use_as_albedo = true
	bridge_mat.vertex_color_is_srgb = true
	bridge_mat.albedo_color = Color(0.86, 0.85, 0.82)
	bridge_mat.roughness = 0.88
	bridge_mat.metallic = 0.0

	var s0_far_cap := (16384 if is_mobile else 32768) if authored_city else (8192 if is_mobile else 24576)
	var s1_proxy_cap := (180224 if is_mobile else 393216) if authored_city else (4096 if is_mobile else 16384)
	renderer.setup_shared_pools(
			s0_far_mesh, s0_far_mat, s0_far_cap,
			s1_proxy_mesh, s1_proxy_mat, s1_proxy_cap,
			bridge_mesh, bridge_mat, 1024)

	# 4 套程序化废墟堆：几何同时携带调色板 UV 与顶点色，有外部调色板时复用城市
	# 共享调色板材质，否则使用白模材质（ADR-20 表现层附录 §3）。
	var ruin_material: StandardMaterial3D = shared_palette_mat if shared_palette_mat != null else shared_whitebox_mat
	var ruin_sets := _build_ruin_meshes()
	var ruin_ok := renderer.setup_ruin_pools(ruin_sets, ruin_material, s0_far_cap)

	return {
		"mode": "kenney" if not kenney_ids.is_empty() else ("external" if use_external else "whitebox"),
		"kenney_ids": kenney_ids,
		"archetype_count": BUILDING_SPECS.size(),
		"authored_archetype_count": authored_count,
		"authored_shadow_materials": authored_shadow_materials,
		"loaded_ids": loaded_ids,
		"skipped_modules_verified": true,
		"shared_material_count": (2 if use_external else 1) + kenney_materials.size(),
		"shared_palette_mat": shared_palette_mat,
		"shared_whitebox_mat": shared_whitebox_mat,
		"s1_proxy_mat": s1_proxy_mat,
		"lod0_count": lod0_count,
		"lod1_count": lod1_count,
		"lod2_count": lod2_count,
		"styled_lod2_count": styled_lod2_count,
		"ruin_set_count": ruin_sets.size() if ruin_ok else 0,
		"foundation_depth_m": FOUNDATION_DEPTH_M,
		"aabb_samples": aabb_samples,
	}


static func _register_authored_models(renderer: GigantCityRenderer, kit_materials: Dictionary,
		whitebox: Material, capacity: int, shadow_materials: Array[ShaderMaterial]) -> int:
	# GCTY v1 reserves model slots even when no lot uses that model.
	var paths := {}
	for suffix: String in "abcdefghijklmnopqrstu":
		paths[suffix.unicode_at(0) - 97] = "suburban/building-type-" + suffix
	for suffix: String in "abcdefghiklm":
		paths[21 + suffix.unicode_at(0) - 97] = "commercial/building-" + suffix
	paths[46] = "suburban/tree-small"
	paths[47] = "suburban/tree-large"
	paths[48] = "industrial/building-l"
	paths[49] = "industrial/building-r"
	var roof_materials := {}
	var mid_materials := {}
	for kit: String in kit_materials:
		var material := ShaderMaterial.new()
		material.shader = AUTHORED_ROOF
		material.set_shader_parameter("kenney_texture", kit_materials[kit].albedo_texture)
		roof_materials[kit] = material
		shadow_materials.append(material)
		var mid_material := material.duplicate() as ShaderMaterial
		mid_material.set_shader_parameter("u_mid_lod", true)
		mid_materials[kit] = mid_material

	var count := 0
	var fallback := _build_s0_far_unit_mesh()
	fallback.surface_set_material(0, whitebox)
	for model: int in paths:
		var path: String = paths[model]
		var kit := path.get_slice("/", 0)
		var is_tree := model in [46, 47]
		var mesh: ArrayMesh
		if roof_materials.has(kit):
			var material: Material = kit_materials[kit] if is_tree else roof_materials[kit]
			var foundation := 0.0 if is_tree else AUTHORED_FOUNDATION
			var loaded := _load_and_normalize_glb(KENNEY_ROOT.path_join(path + ".glb"), material, null,
					Vector3.ONE, KENNEY_FOUNDATION_UV[kit], foundation)
			mesh = loaded.get("mesh")
		# Authored models are selected explicitly by the L1 model ID. Zone mask
		# zero keeps them out of the legacy category lookup.
		var lod0: ArrayMesh = mesh if mesh != null else fallback
		var mid := _authored_mid_mesh(mesh, mid_materials.get(kit)) if not is_tree else null
		if renderer.register_archetype(AUTHORED_MODEL_BASE + model, 0, 1, 48, Vector3.ONE,
				Color.WHITE, lod0, mesh, mid, capacity):
			count += 1
	var deck := _build_s0_far_unit_mesh()
	var deck_material := ShaderMaterial.new()
	deck_material.shader = preload("res://assets/shaders/gigant_building_far.gdshader")
	deck.surface_set_material(0, deck_material)
	for model in [50, 51]:
		if renderer.register_archetype(AUTHORED_MODEL_BASE + model, 0, 1, 48, Vector3.ONE,
				Color.WHITE, deck, deck, null, capacity):
			count += 1
	return count


static func _authored_mid_mesh(mesh: ArrayMesh, material: ShaderMaterial) -> ArrayMesh:
	if mesh == null:
		return null
	var source := ImporterMesh.from_mesh(mesh)
	source.generate_lods(25.0, 0.0, [])
	var chosen := PackedInt32Array()
	for lod in source.get_surface_lod_count(0):
		var indices := source.get_surface_lod_indices(0, lod)
		# Reject drastic simplifications that collapse roof and balcony silhouettes.
		if indices.size() >= 108 and source.get_surface_lod_size(0, lod) <= 0.98:
			if chosen.is_empty() or indices.size() < chosen.size():
				chosen = indices
	var arrays := source.get_surface_arrays(0)
	if not chosen.is_empty():
		arrays[Mesh.ARRAY_INDEX] = chosen
	var mid := ArrayMesh.new()
	mid.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mid.surface_set_material(0, material)
	return mid


static func _make_whitebox_material() -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.vertex_color_is_srgb = true
	mat.roughness = 0.88
	mat.metallic = 0.0
	return mat


static func _load_texture(res_path: String) -> Texture2D:
	if ResourceLoader.exists(res_path):
		var tex := ResourceLoader.load(res_path) as Texture2D
		if tex != null:
			return tex
	if FileAccess.file_exists(res_path):
		var abs_path := ProjectSettings.globalize_path(res_path)
		var img := Image.load_from_file(abs_path)
		if img != null and not img.is_empty():
			return ImageTexture.create_from_image(img)
	return null


static func _instantiate_glb_root(res_path: String) -> Node:
	if ResourceLoader.exists(res_path):
		var packed := ResourceLoader.load(res_path) as PackedScene
		if packed != null:
			return packed.instantiate()
	if FileAccess.file_exists(res_path):
		var gltf := GLTFDocument.new()
		var state := GLTFState.new()
		var err := gltf.append_from_file(ProjectSettings.globalize_path(res_path), state)
		if err == OK:
			return gltf.generate_scene(state)
	return null


static func _collect_mesh_nodes(node: Node, parent_xf: Transform3D, out: Array) -> void:
	var xf := parent_xf
	if node is Node3D:
		xf = parent_xf * (node as Node3D).transform
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.mesh != null:
			out.append({"mi": mi, "xf": xf})
	for child in node.get_children():
		_collect_mesh_nodes(child, xf, out)


static func _load_and_normalize_glb(
		res_path: String,
		shared_palette_mat: Material,
		shared_glass_mat: StandardMaterial3D,
		target_size: Vector3 = Vector3.ZERO,
		foundation_uv: Vector2 = SLATE_PALETTE_UV,
		foundation_depth: float = FOUNDATION_DEPTH_M) -> Dictionary:
	var root := _instantiate_glb_root(res_path)
	if root == null:
		return {}
	var items: Array = []
	_collect_mesh_nodes(root, Transform3D.IDENTITY, items)
	if items.is_empty():
		root.free()
		return {}

	var bb_min := Vector3(INF, INF, INF)
	var bb_max := Vector3(-INF, -INF, -INF)
	for item in items:
		var mi: MeshInstance3D = item["mi"]
		var xf: Transform3D = item["xf"]
		var mesh: Mesh = mi.mesh
		for s in range(mesh.get_surface_count()):
			var arr := mesh.surface_get_arrays(s)
			var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
			for v in verts:
				var wv := xf * v
				bb_min = bb_min.min(wv)
				bb_max = bb_max.max(wv)

	if bb_min.x == INF:
		root.free()
		return {}

	var cx := (bb_min.x + bb_max.x) * 0.5
	var cz := (bb_min.z + bb_max.z) * 0.5
	var y_shift := 0.0 if (bb_min.y >= -0.5 and bb_min.y <= 0.05) else -bb_min.y
	var shift := Vector3(-cx, y_shift, -cz)
	var nat_size := Vector3(
			maxf(1.0, bb_max.x - bb_min.x),
			maxf(1.0, bb_max.y + y_shift),
			maxf(1.0, bb_max.z - bb_min.z))

	var asset_scale := Vector3.ONE
	if target_size != Vector3.ZERO:
		# Kenney's tile units are not metres. Fit to the original gameplay envelope.
		shift.y = -bb_min.y
		var extents := bb_max - bb_min
		if extents.x <= 0.0 or extents.y <= 0.0 or extents.z <= 0.0:
			root.free()
			return {}
		asset_scale = target_size / extents
		nat_size = target_size

	var op := MeshBuf.new()
	var gl := MeshBuf.new()

	for item in items:
		var mi: MeshInstance3D = item["mi"]
		var xf: Transform3D = item["xf"]
		var mesh: Mesh = mi.mesh
		for s in range(mesh.get_surface_count()):
			var mat: Material = mi.get_active_material(s)
			if mat == null:
				mat = mesh.surface_get_material(s)
			var mname := String(mat.resource_name) if mat != null else ""
			var is_glass := mname.contains("Glass") and shared_glass_mat != null
			var arr := mesh.surface_get_arrays(s)
			var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
			var norms: PackedVector3Array = arr[Mesh.ARRAY_NORMAL] if arr[Mesh.ARRAY_NORMAL] != null else PackedVector3Array()
			var uvs: PackedVector2Array = arr[Mesh.ARRAY_TEX_UV] if arr[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
			var indices = arr[Mesh.ARRAY_INDEX]

			var target: MeshBuf = gl if is_glass else op
			var base_v := target.verts.size()
			var normal_basis := xf.basis.inverse().transposed()

			for vi in range(verts.size()):
				target.verts.append((xf * verts[vi] + shift) * asset_scale)
				var n := normal_basis * norms[vi] if vi < norms.size() else Vector3.UP
				target.norms.append((n / asset_scale).normalized())
				target.uvs.append(uvs[vi] if vi < uvs.size() else foundation_uv)

			if indices != null and indices.size() > 0:
				for ii in range(indices.size()):
					target.idx.append(base_v + int(indices[ii]))
			else:
				for vi in range(verts.size()):
					target.idx.append(base_v + vi)

	root.free()

	# 补足 5.0 m 地基基座（重叠原 -0.3 m 基脚并向下延展至 -5.0 m，共享 palette32 材质）。
	if foundation_depth > 0.0:
		var inset := 0.02 if foundation_depth < 1.0 else 0.16
		var pw := maxf(0.1, nat_size.x - inset)
		var pd := maxf(0.1, nat_size.z - inset)
		var foundation_top := -0.05 if target_size == Vector3.ZERO else 0.0
		_append_uv_box(op, Vector3(0.0, (foundation_top - foundation_depth) * 0.5, 0.0),
				Vector3(pw, foundation_depth + foundation_top, pd), foundation_uv)

	var out_mesh := ArrayMesh.new()
	if not op.verts.is_empty():
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = op.verts
		arrays[Mesh.ARRAY_NORMAL] = op.norms
		arrays[Mesh.ARRAY_TEX_UV] = op.uvs
		if shared_palette_mat is ShaderMaterial:
			var heights := PackedVector2Array()
			heights.resize(op.verts.size())
			for i in op.verts.size():
				heights[i] = Vector2(op.verts[i].y / nat_size.y, 0.0)
			arrays[Mesh.ARRAY_TEX_UV2] = heights
		arrays[Mesh.ARRAY_INDEX] = op.idx
		out_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		out_mesh.surface_set_material(0, shared_palette_mat)

	if not gl.verts.is_empty() and shared_glass_mat != null:
		var g_arrays := []
		g_arrays.resize(Mesh.ARRAY_MAX)
		g_arrays[Mesh.ARRAY_VERTEX] = gl.verts
		g_arrays[Mesh.ARRAY_NORMAL] = gl.norms
		g_arrays[Mesh.ARRAY_TEX_UV] = gl.uvs
		g_arrays[Mesh.ARRAY_INDEX] = gl.idx
		var si := out_mesh.get_surface_count()
		out_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, g_arrays)
		out_mesh.surface_set_material(si, shared_glass_mat)

	return {"mesh": out_mesh, "natural_size": nat_size}


static func _build_whitebox_mesh(
		size: Vector3,
		body_color: Color,
		detailed: bool,
		mat: StandardMaterial3D) -> ArrayMesh:
	var buf := MeshBuf.new()
	var plinth_col := Color(0.32, 0.31, 0.30)
	var roof_col := body_color.darkened(0.22)
	var accent_col := body_color.lightened(0.14)

	# 5.0 m 防悬空地基基座（y = -5.0 .. 0.0）
	_append_col_box(buf,
			Vector3(0.0, -FOUNDATION_DEPTH_M * 0.5, 0.0),
			Vector3(maxf(1.0, size.x - 0.16), FOUNDATION_DEPTH_M, maxf(1.0, size.z - 0.16)),
			plinth_col)

	if detailed:
		var main_h := maxf(2.0, size.y * 0.88)
		var roof_h := maxf(0.6, size.y - main_h)
		_append_col_box(buf,
				Vector3(0.0, main_h * 0.5, 0.0),
				Vector3(size.x, main_h, size.z),
				body_color)
		# 屋顶女儿墙/设备层分层，LOD0 剪影更易辨识
		_append_col_box(buf,
				Vector3(0.0, main_h + roof_h * 0.5, 0.0),
				Vector3(size.x * 0.72, roof_h, size.z * 0.72),
				roof_col)
		# 首层挑檐或入口标记带
		_append_col_box(buf,
				Vector3(0.0, minf(2.8, main_h * 0.35), size.z * 0.5 + 0.15),
				Vector3(size.x * 0.45, 0.35, 0.30),
				accent_col)
	else:
		_append_col_box(buf,
				Vector3(0.0, size.y * 0.5, 0.0),
				Vector3(size.x, size.y, size.z),
				body_color)

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = buf.verts
	arrays[Mesh.ARRAY_NORMAL] = buf.norms
	arrays[Mesh.ARRAY_COLOR] = buf.cols
	arrays[Mesh.ARRAY_INDEX] = buf.idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, mat)
	return mesh


static func _build_styled_japanese_lod2(
		bid: String,
		nat_size: Vector3,
		mat: StandardMaterial3D) -> ArrayMesh:
	var op := MeshBuf.new()
	var w := maxf(2.0, nat_size.x)
	var h := maxf(3.0, nat_size.y)
	var d := maxf(2.0, nat_size.z)

	# 1) 5.0 m 防悬空深灰基座（与 LOD0/LOD1 同源）
	_append_uv_box(op,
			Vector3(0.0, -FOUNDATION_DEPTH_M * 0.5, 0.0),
			Vector3(maxf(1.0, w - 0.16), FOUNDATION_DEPTH_M, maxf(1.0, d - 0.16)),
			SLATE_PALETTE_UV)

	# 2) 原型主色调与屋顶/门窗样式分派（全部采样 palette32_tone.png）
	var wall_uv := CREAM_UV
	var band_uv := KON_DARK_UV
	var roof_uv := STONE_UV
	var accent_uv := TEAL_UV
	var use_gable := false
	var use_shop_awning := false
	var band_count := 3

	if bid == "tb_tower_mansion_24f_01":
		wall_uv = WHITE_UV
		band_uv = METAL_UV
		roof_uv = SLATE_PALETTE_UV
		accent_uv = INDIGO_UV
		band_count = 5
	elif bid == "tb_mansion_10f_01":
		wall_uv = STONE_UV
		band_uv = KON_DARK_UV
		roof_uv = IRON_UV
		accent_uv = SLATE_PALETTE_UV
		band_count = 4
	elif bid == "tb_office_building_8f_01":
		wall_uv = METAL_UV
		band_uv = KON_DARK_UV
		roof_uv = IRON_UV
		accent_uv = INDIGO_UV
		band_count = 4
	elif bid == "tb_tenant_building_7f_01":
		wall_uv = SKIN_SHADE_UV
		band_uv = IRON_UV
		roof_uv = SLATE_PALETTE_UV
		accent_uv = RED_UV
		band_count = 4
		use_shop_awning = true
	elif bid == "tb_pencil_building_6f_01":
		wall_uv = WHITE_UV
		band_uv = INDIGO_UV
		roof_uv = SLATE_PALETTE_UV
		accent_uv = TEAL_UV
		band_count = 4
		use_shop_awning = true
	elif bid == "tb_shop_house_3f_01":
		wall_uv = CREAM_UV
		band_uv = COFFEE_UV
		roof_uv = IRON_UV
		accent_uv = RED_UV
		band_count = 2
		use_shop_awning = true
	elif bid == "tb_kanban_shop_2f_01":
		wall_uv = OCHRE_UV
		band_uv = COFFEE_UV
		roof_uv = SLATE_PALETTE_UV
		accent_uv = BROWN_UV
		band_count = 2
		use_shop_awning = true
	elif bid == "tb_mansion_5f_01":
		wall_uv = SKIN_UV
		band_uv = KON_DARK_UV
		roof_uv = SLATE_PALETTE_UV
		accent_uv = TEAL_UV
		band_count = 3
	elif bid == "tb_danchi_5f_01":
		wall_uv = CREAM_UV
		band_uv = SLATE_PALETTE_UV
		roof_uv = STONE_UV
		accent_uv = TEAL_UV
		band_count = 4
	elif bid == "tb_danchi_4f_01":
		wall_uv = WHITE_UV
		band_uv = METAL_UV
		roof_uv = STONE_UV
		accent_uv = INDIGO_UV
		band_count = 3
	elif bid == "tb_wooden_apartment_2f_01":
		wall_uv = WOOD_UV
		band_uv = COFFEE_UV
		roof_uv = COFFEE_UV
		accent_uv = CREAM_UV
		band_count = 2
		use_gable = true
	elif bid == "tb_warehouse_workshop_01":
		wall_uv = METAL_UV
		band_uv = IRON_UV
		roof_uv = SLATE_PALETTE_UV
		accent_uv = IRON_UV
		band_count = 1
		use_gable = true
	elif bid == "tb_parking_garage_3f_01":
		wall_uv = STONE_UV
		band_uv = IRON_UV
		roof_uv = SLATE_PALETTE_UV
		accent_uv = INDIGO_UV
		band_count = 3
	elif bid == "tb_house_tile_2f_01":
		wall_uv = CREAM_UV
		band_uv = WOOD_UV
		roof_uv = IRON_UV
		accent_uv = BROWN_UV
		band_count = 2
		use_gable = true
	elif bid == "tb_house_modern_2f_01":
		wall_uv = WHITE_UV
		band_uv = KON_DARK_UV
		roof_uv = IRON_UV
		accent_uv = WOOD_UV
		band_count = 2

	if use_gable:
		var wall_h := maxf(2.0, h * 0.72)
		var roof_h := maxf(1.0, h - wall_h)
		_append_uv_box(op, Vector3(0.0, wall_h * 0.5, 0.0), Vector3(w, wall_h, d), wall_uv)
		for b in range(band_count):
			var by := wall_h * (0.34 + 0.34 * float(b) / float(maxi(1, band_count)))
			var bh := clampf(wall_h * 0.16, 0.38, 1.05)
			_append_uv_box(op, Vector3(0.0, by, 0.0), Vector3(w + 0.12, bh, d + 0.12), band_uv)
		_append_uv_gable(op, Vector3(0.0, wall_h + roof_h * 0.5, 0.0),
				Vector3(w + 0.55, roof_h, d + 0.45), roof_uv, wall_uv)
		var workshop := bid == "tb_warehouse_workshop_01"
		var door_w := w * (0.34 if workshop else 0.19)
		var door_h := minf(wall_h * (0.65 if workshop else 0.48), 3.8)
		_append_uv_box(op, Vector3(0.0, door_h * 0.5, d * 0.5 + 0.06),
				Vector3(door_w, door_h, 0.16), band_uv)
		_append_uv_box(op, Vector3(0.0, door_h + 0.14, d * 0.5 + 0.17),
				Vector3(door_w + 0.45, 0.22, 0.48), accent_uv)
		if workshop:
			_append_uv_box(op, Vector3(0.0, door_h * 0.40, d * 0.5 + 0.15),
					Vector3(door_w, 0.14, 0.12), METAL_UV)
	else:
		var wall_h := maxf(2.4, h * 0.90)
		var pent_h := maxf(0.8, h - wall_h)
		_append_uv_box(op, Vector3(0.0, wall_h * 0.5, 0.0), Vector3(w, wall_h, d), wall_uv)
		for b in range(band_count):
			var frac := (float(b) + 0.65) / float(band_count + 0.45)
			var by := clampf(wall_h * frac, 1.4, wall_h - 1.0)
			var bh := clampf(wall_h * 0.085, 0.55, 1.35)
			_append_uv_box(op, Vector3(0.0, by, 0.0), Vector3(w + 0.14, bh, d + 0.14), band_uv)
		# 女儿墙檐口强调带 + 屋顶塔屋/设备箱
		_append_uv_box(op, Vector3(0.0, wall_h - 0.35, 0.0), Vector3(w + 0.24, 0.55, d + 0.24), accent_uv)
		_append_uv_box(op, Vector3(0.0, wall_h + pent_h * 0.5, 0.0),
				Vector3(w * 0.54, pent_h, d * 0.54), roof_uv)
		if use_shop_awning:
			_append_uv_box(op, Vector3(0.0, minf(3.0, wall_h * 0.32), 0.0),
					Vector3(w + 0.72, 0.52, d + 0.72), accent_uv)
		elif bid == "tb_house_modern_2f_01":
			var entrance_h := minf(2.5, wall_h * 0.55)
			_append_uv_box(op, Vector3(-w * 0.24, entrance_h * 0.5, d * 0.5 + 0.08),
					Vector3(w * 0.16, entrance_h, 0.20), accent_uv)

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = op.verts
	arrays[Mesh.ARRAY_NORMAL] = op.norms
	arrays[Mesh.ARRAY_TEX_UV] = op.uvs
	arrays[Mesh.ARRAY_INDEX] = op.idx
	if mat.albedo_texture == null:
		var colors := PackedColorArray()
		for uv in op.uvs:
			colors.append(BUILDING_PALETTE_COLORS[uv])
		arrays[Mesh.ARRAY_COLOR] = colors
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, mat)
	return mesh


static func _append_uv_gable(buf: MeshBuf, center: Vector3, size: Vector3,
		roof_uv: Vector2, gable_uv: Vector2) -> void:
	var hx := size.x * 0.5
	var hy := size.y * 0.5
	var hz := size.z * 0.5
	var y_bot := center.y - hy
	var y_top := center.y + hy
	var z0 := center.z - hz
	var z1 := center.z + hz
	var x0 := center.x - hx
	var x1 := center.x + hx
	var xc := center.x

	# 屋檐底板横梁
	_append_uv_box(buf, Vector3(xc, y_bot + 0.14, center.z), Vector3(size.x, 0.28, size.z), roof_uv)

	# 左坡 (-X, +Y)
	var ln := Vector3(-size.y, hx, 0.0).normalized()
	var lb := buf.verts.size()
	buf.verts.append(Vector3(x0, y_bot, z0)); buf.norms.append(ln); buf.uvs.append(roof_uv)
	buf.verts.append(Vector3(x0, y_bot, z1)); buf.norms.append(ln); buf.uvs.append(roof_uv)
	buf.verts.append(Vector3(xc, y_top, z1)); buf.norms.append(ln); buf.uvs.append(roof_uv)
	buf.verts.append(Vector3(xc, y_top, z0)); buf.norms.append(ln); buf.uvs.append(roof_uv)
	buf.idx.append(lb); buf.idx.append(lb + 2); buf.idx.append(lb + 1)
	buf.idx.append(lb); buf.idx.append(lb + 3); buf.idx.append(lb + 2)

	# 右坡 (+X, +Y)
	var rn := Vector3(size.y, hx, 0.0).normalized()
	var rb := buf.verts.size()
	buf.verts.append(Vector3(x1, y_bot, z1)); buf.norms.append(rn); buf.uvs.append(roof_uv)
	buf.verts.append(Vector3(x1, y_bot, z0)); buf.norms.append(rn); buf.uvs.append(roof_uv)
	buf.verts.append(Vector3(xc, y_top, z0)); buf.norms.append(rn); buf.uvs.append(roof_uv)
	buf.verts.append(Vector3(xc, y_top, z1)); buf.norms.append(rn); buf.uvs.append(roof_uv)
	buf.idx.append(rb); buf.idx.append(rb + 2); buf.idx.append(rb + 1)
	buf.idx.append(rb); buf.idx.append(rb + 3); buf.idx.append(rb + 2)

	# +Z 山墙三角
	var fgb := buf.verts.size()
	buf.verts.append(Vector3(x0, y_bot, z1)); buf.norms.append(Vector3(0, 0, 1)); buf.uvs.append(gable_uv)
	buf.verts.append(Vector3(x1, y_bot, z1)); buf.norms.append(Vector3(0, 0, 1)); buf.uvs.append(gable_uv)
	buf.verts.append(Vector3(xc, y_top, z1)); buf.norms.append(Vector3(0, 0, 1)); buf.uvs.append(gable_uv)
	buf.idx.append(fgb); buf.idx.append(fgb + 2); buf.idx.append(fgb + 1)

	# -Z 山墙三角
	var bgb := buf.verts.size()
	buf.verts.append(Vector3(x1, y_bot, z0)); buf.norms.append(Vector3(0, 0, -1)); buf.uvs.append(gable_uv)
	buf.verts.append(Vector3(x0, y_bot, z0)); buf.norms.append(Vector3(0, 0, -1)); buf.uvs.append(gable_uv)
	buf.verts.append(Vector3(xc, y_top, z0)); buf.norms.append(Vector3(0, 0, -1)); buf.uvs.append(gable_uv)
	buf.idx.append(bgb); buf.idx.append(bgb + 2); buf.idx.append(bgb + 1)


static func _build_s0_far_unit_mesh(include_bottom := true, view_sides := 0) -> ArrayMesh:
	var buf := MeshBuf.new()
	_append_proxy_box(buf, Vector3(0.0, 0.35, 0.0), Vector3(1.0, 1.30, 1.0), Color.WHITE, include_bottom, view_sides)

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = buf.verts
	arrays[Mesh.ARRAY_NORMAL] = buf.norms
	arrays[Mesh.ARRAY_COLOR] = buf.cols
	arrays[Mesh.ARRAY_INDEX] = buf.idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


static func _build_s1_proxy_unit_mesh() -> ArrayMesh:
	var buf := MeshBuf.new()
	# S1 街区合并块体：压暗顶面 + 双高低体量 + 地基裙边，配合分区调色板着柔和色差
	_append_proxy_box(buf, Vector3(0.0, -0.16, 0.0), Vector3(0.98, 0.32, 0.98), Color(0.35, 0.34, 0.33))
	_append_proxy_box(buf, Vector3(-0.20, 0.42, -0.10), Vector3(0.56, 0.84, 0.78), Color(0.84, 0.83, 0.82))
	_append_proxy_box(buf, Vector3(0.20, 0.54, 0.12), Vector3(0.52, 1.08, 0.72), Color(0.94, 0.93, 0.92))

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = buf.verts
	arrays[Mesh.ARRAY_NORMAL] = buf.norms
	arrays[Mesh.ARRAY_COLOR] = buf.cols
	arrays[Mesh.ARRAY_INDEX] = buf.idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


## 4 套通用废墟堆（单位立方：x/z ∈ [-0.5, 0.5]，y ∈ [0, 1]，底部带下沉裙边）。
## 每个面同时写入调色板 UV 与顶点色，调色板材质与白模材质共用同一几何。
const RUIN_TONE := {
	"concrete": [CREAM_UV, Color(0.70, 0.68, 0.64)],
	"slate": [SLATE_PALETTE_UV, Color(0.31, 0.30, 0.29)],
	"stone": [STONE_UV, Color(0.50, 0.48, 0.45)],
	"brick": [RED_UV, Color(0.53, 0.25, 0.19)],
	"wood": [WOOD_UV, Color(0.45, 0.33, 0.22)],
	"rust": [BROWN_UV, Color(0.44, 0.25, 0.14)],
	"iron": [IRON_UV, Color(0.30, 0.31, 0.33)],
}


static func _build_ruin_meshes() -> Array[ArrayMesh]:
	# 每套是一组带偏航 / 倾斜的块体与瓦砾锥：坍塌楼板斜坡、断裂墙体残段、瓦砾锥、带梁柱的废墟墩。
	var sets: Array = [
		[
			["concrete", Vector3(-0.06, 0.10, 0.02), Vector3(0.86, 0.20, 0.82), 0.12, 0.0],
			["concrete", Vector3(0.10, 0.52, -0.06), Vector3(0.62, 0.10, 0.60), -0.35, 0.90],
			["brick", Vector3(-0.28, 0.42, -0.27), Vector3(0.34, 0.84, 0.08), 0.12, 0.0],
			["concrete", Vector3(0.31, 0.22, 0.27), Vector3(0.08, 0.44, 0.30), -0.20, 0.0],
			["rust", Vector3(0.02, 0.15, 0.25), Vector3(0.60, 0.05, 0.05), 0.80, 0.0],
		],
		[
			["concrete", Vector3(-0.20, 0.40, -0.31), Vector3(0.46, 0.80, 0.08), 0.0, 0.0],
			["brick", Vector3(-0.42, 0.28, -0.08), Vector3(0.08, 0.56, 0.38), 0.0, 0.0],
			["wood", Vector3(0.27, 0.31, 0.25), Vector3(0.36, 0.62, 0.08), 0.35, 0.0],
			["concrete", Vector3(0.16, 0.10, -0.02), Vector3(0.52, 0.14, 0.50), -0.30, 0.0],
			["rust", Vector3(-0.02, 0.10, 0.26), Vector3(0.66, 0.05, 0.05), 0.95, 0.0],
			["iron", Vector3(0.04, 0.16, -0.30), Vector3(0.50, 0.05, 0.05), -0.55, 0.0],
		],
		[
			["concrete", Vector3(-0.22, 0.09, 0.12), Vector3(0.50, 0.14, 0.56), 0.20, 0.0],
			["concrete", Vector3(-0.31, 0.30, 0.31), Vector3(0.09, 0.60, 0.09), 0.0, 0.0],
			["brick", Vector3(0.34, 0.14, -0.30), Vector3(0.10, 0.28, 0.30), 0.50, 0.0],
		],
		[
			["concrete", Vector3(0.0, 0.08, 0.0), Vector3(0.92, 0.16, 0.92), 0.0, 0.0],
			["iron", Vector3(-0.27, 0.38, -0.23), Vector3(0.09, 0.76, 0.09), 0.0, 0.0],
			["concrete", Vector3(0.27, 0.33, -0.23), Vector3(0.09, 0.66, 0.09), 0.0, 0.0],
			["concrete", Vector3(-0.27, 0.30, 0.25), Vector3(0.09, 0.60, 0.09), 0.0, 0.0],
			["iron", Vector3(0.27, 0.42, 0.25), Vector3(0.09, 0.84, 0.09), 0.0, 0.0],
			["rust", Vector3(0.0, 0.56, 0.01), Vector3(0.64, 0.06, 0.07), 0.50, 0.0],
			["iron", Vector3(0.0, 0.71, 0.03), Vector3(0.52, 0.05, 0.06), -0.70, 0.0],
		],
	]
	# 每套追加的瓦砾锥：中心、半径、锥高。
	var heaps := [
		[Vector3(0.17, 0.16, 0.21), 0.25, 0.44, "stone"],
		[Vector3(-0.05, 0.16, 0.24), 0.22, 0.36, "slate"],
		[Vector3(0.12, 0.12, -0.11), 0.33, 0.82, "slate"],
		[Vector3(-0.13, 0.14, -0.17), 0.24, 0.42, "stone"],
	]
	var more_heaps := [
		[],
		[],
		[[Vector3(-0.20, 0.12, -0.27), 0.19, 0.46, "brick"], [Vector3(0.24, 0.12, 0.29), 0.17, 0.40, "stone"]],
		[[Vector3(0.15, 0.14, 0.30), 0.15, 0.30, "brick"]],
	]
	var meshes: Array[ArrayMesh] = []
	for variant in sets.size():
		var buf := MeshBuf.new()
		# 断裂的底板向下延伸，坐在坑底或斜坡上时不悬空。
		_append_ruin_box(buf, Vector3(0.04, -0.42, -0.03), Vector3(0.74, 0.84, 0.70), -0.18, 0.0, "slate")
		for piece: Array in sets[variant]:
			_append_ruin_box(buf, piece[1], piece[2], piece[3], piece[4], piece[0])
		var pile: Array = heaps[variant]
		_append_ruin_heap(buf, pile[0], pile[1], pile[2], pile[3])
		for extra: Array in more_heaps[variant]:
			_append_ruin_heap(buf, extra[0], extra[1], extra[2], extra[3])
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = buf.verts
		arrays[Mesh.ARRAY_NORMAL] = buf.norms
		arrays[Mesh.ARRAY_TEX_UV] = buf.uvs
		arrays[Mesh.ARRAY_COLOR] = buf.cols
		arrays[Mesh.ARRAY_INDEX] = buf.idx
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		meshes.append(mesh)
	return meshes


static func _ruin_shade(normal: Vector3, tone: String) -> Color:
	var base: Color = RUIN_TONE[tone][1]
	var shade := 0.95
	if normal.y > 0.5:
		shade = 1.0
	elif normal.y < -0.5:
		shade = 0.70
	elif absf(normal.x) > 0.5:
		shade = 0.86
	return Color(base.r * shade, base.g * shade, base.b * shade, base.a)


## 带偏航（绕 Y）与倾斜（绕自身 X）的块体。
static func _append_ruin_box(buf: MeshBuf, center: Vector3, size: Vector3, yaw: float, tilt: float, tone: String) -> void:
	var basis := Basis(Vector3.UP, yaw) * Basis(Vector3.RIGHT, tilt)
	var half := size * 0.5
	var uv: Vector2 = RUIN_TONE[tone][0]
	var faces := [
		[Vector3(-1, -1, 1), Vector3(1, -1, 1), Vector3(1, 1, 1), Vector3(-1, 1, 1), Vector3(0, 0, 1)],
		[Vector3(1, -1, -1), Vector3(-1, -1, -1), Vector3(-1, 1, -1), Vector3(1, 1, -1), Vector3(0, 0, -1)],
		[Vector3(1, -1, 1), Vector3(1, -1, -1), Vector3(1, 1, -1), Vector3(1, 1, 1), Vector3(1, 0, 0)],
		[Vector3(-1, -1, -1), Vector3(-1, -1, 1), Vector3(-1, 1, 1), Vector3(-1, 1, -1), Vector3(-1, 0, 0)],
		[Vector3(-1, 1, 1), Vector3(1, 1, 1), Vector3(1, 1, -1), Vector3(-1, 1, -1), Vector3(0, 1, 0)],
		[Vector3(-1, -1, -1), Vector3(1, -1, -1), Vector3(1, -1, 1), Vector3(-1, -1, 1), Vector3(0, -1, 0)],
	]
	for face: Array in faces:
		var normal: Vector3 = (basis * face[4]).normalized()
		var color := _ruin_shade(face[4], tone)
		var first := buf.verts.size()
		for k in range(4):
			buf.verts.append(center + basis * (face[k] * half))
			buf.norms.append(normal)
			buf.uvs.append(uv)
			buf.cols.append(color)
		buf.idx.append(first)
		buf.idx.append(first + 2)
		buf.idx.append(first + 1)
		buf.idx.append(first)
		buf.idx.append(first + 3)
		buf.idx.append(first + 2)


## 低面数瓦砾锥：六边底面与一个顶点，相邻面交替深浅。
static func _append_ruin_heap(buf: MeshBuf, center: Vector3, radius: float, height: float, tone: String) -> void:
	var apex := center + Vector3(0.0, height, 0.0)
	var sides := 6
	var ring: Array[Vector3] = []
	for i in sides:
		var angle := TAU * float(i) / float(sides) + 0.35
		# 确定性的半径起伏，让轮廓不成正多边形。
		var r := radius * (0.80 + 0.20 * float((i * 7 % 5)) / 4.0)
		ring.append(center + Vector3(cos(angle) * r, 0.0, sin(angle) * r))
	for i in sides:
		var a: Vector3 = ring[i]
		var b: Vector3 = ring[(i + 1) % sides]
		# Godot draws clockwise faces from the front, so the front normal is -(e1 x e2).
		var normal := -(b - a).cross(apex - a).normalized()
		var outward := (a + b) * 0.5 - center
		if normal.dot(outward) < 0.0:
			normal = -normal
			var swap := a
			a = b
			b = swap
		var first := buf.verts.size()
		for point: Vector3 in [apex, a, b]:
			buf.verts.append(point)
			buf.norms.append(normal)
		buf.uvs.append(RUIN_TONE[tone][0])
		buf.uvs.append(RUIN_TONE["slate" if tone != "slate" else "stone"][0])
		buf.uvs.append(RUIN_TONE[tone][0])
		buf.cols.append(_ruin_shade(normal, tone))
		buf.cols.append(_ruin_shade(normal, "slate" if tone != "slate" else "stone"))
		buf.cols.append(_ruin_shade(normal, tone))
		buf.idx.append(first)
		buf.idx.append(first + 1)
		buf.idx.append(first + 2)


static func _build_bridge_mesh() -> ArrayMesh:
	var buf := MeshBuf.new()
	var deck_col := Color(0.62, 0.61, 0.58)
	var rail_col := Color(0.46, 0.46, 0.45)
	var pier_col := Color(0.42, 0.41, 0.40)

	# 主桥跨 z = [-32, +32]，宽 20 m + 双侧护栏 + 6 座深水桥墩
	_append_col_box(buf, Vector3(0.0, 0.0, 0.0), Vector3(20.0, 0.9, 64.0), deck_col)
	_append_col_box(buf, Vector3(-9.6, 0.95, 0.0), Vector3(0.8, 1.0, 64.0), rail_col)
	_append_col_box(buf, Vector3(9.6, 0.95, 0.0), Vector3(0.8, 1.0, 64.0), rail_col)
	for pz in [-18.0, 0.0, 18.0]:
		_append_col_box(buf, Vector3(-6.0, -6.2, pz), Vector3(2.4, 11.6, 3.2), pier_col)
		_append_col_box(buf, Vector3(6.0, -6.2, pz), Vector3(2.4, 11.6, 3.2), pier_col)

	# 桥台支撑墙（z = ±34）与 ±32..±48 m 斜坡引道，自然深入两岸道路台地
	for sign_z in [-1.0, 1.0]:
		_append_col_box(buf, Vector3(0.0, -5.2, sign_z * 34.0), Vector3(19.2, 9.8, 4.0), pier_col)
		_append_col_ramp_z(buf, 10.0, sign_z, 32.0, 0.45, -0.45, 48.0, -3.4, -5.2, deck_col)
		_append_col_ramp_xside_guard(buf, -9.6, 0.4, sign_z, 32.0, 1.45, 0.45, 48.0, -2.4, -3.4, rail_col)
		_append_col_ramp_xside_guard(buf, 9.6, 0.4, sign_z, 32.0, 1.45, 0.45, 48.0, -2.4, -3.4, rail_col)

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = buf.verts
	arrays[Mesh.ARRAY_NORMAL] = buf.norms
	arrays[Mesh.ARRAY_COLOR] = buf.cols
	arrays[Mesh.ARRAY_INDEX] = buf.idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


static func _append_col_quad(buf: MeshBuf, p0: Vector3, p1: Vector3, p2: Vector3, p3: Vector3, col: Color) -> void:
	var n := (p1 - p0).cross(p3 - p0).normalized()
	if n.length_squared() < 0.0001:
		return
	var shade := 0.94
	if n.y > 0.5:
		shade = 0.98
	elif n.y < -0.5:
		shade = 0.68
	elif absf(n.x) > 0.5:
		shade = 0.86
	var c := Color(col.r * shade, col.g * shade, col.b * shade, col.a)
	var base_v := buf.verts.size()
	buf.verts.append(p0); buf.norms.append(n); buf.cols.append(c)
	buf.verts.append(p1); buf.norms.append(n); buf.cols.append(c)
	buf.verts.append(p2); buf.norms.append(n); buf.cols.append(c)
	buf.verts.append(p3); buf.norms.append(n); buf.cols.append(c)
	buf.idx.append(base_v); buf.idx.append(base_v + 2); buf.idx.append(base_v + 1)
	buf.idx.append(base_v); buf.idx.append(base_v + 3); buf.idx.append(base_v + 2)


static func _append_col_ramp_z(buf: MeshBuf, hx: float, sign_z: float,
		zi: float, yti: float, ybi: float, zo: float, yto: float, ybo: float, col: Color) -> void:
	var z_a := sign_z * zi
	var z_b := sign_z * zo
	if sign_z > 0.0:
		# 顶面 (+Y, +Z)、底面 (-Y, -Z)、左 (-X)、右 (+X)、外端 (+Z)
		_append_col_quad(buf, Vector3(-hx, yti, z_a), Vector3(-hx, yto, z_b), Vector3(hx, yto, z_b), Vector3(hx, yti, z_a), col)
		_append_col_quad(buf, Vector3(hx, ybi, z_a), Vector3(hx, ybo, z_b), Vector3(-hx, ybo, z_b), Vector3(-hx, ybi, z_a), col)
		_append_col_quad(buf, Vector3(-hx, ybi, z_a), Vector3(-hx, ybo, z_b), Vector3(-hx, yto, z_b), Vector3(-hx, yti, z_a), col)
		_append_col_quad(buf, Vector3(hx, ybo, z_b), Vector3(hx, ybi, z_a), Vector3(hx, yti, z_a), Vector3(hx, yto, z_b), col)
		_append_col_quad(buf, Vector3(-hx, ybo, z_b), Vector3(hx, ybo, z_b), Vector3(hx, yto, z_b), Vector3(-hx, yto, z_b), col)
	else:
		# 顶面 (+Y, -Z)、底面 (-Y, +Z)、左 (-X)、右 (+X)、外端 (-Z)
		_append_col_quad(buf, Vector3(hx, yti, z_a), Vector3(hx, yto, z_b), Vector3(-hx, yto, z_b), Vector3(-hx, yti, z_a), col)
		_append_col_quad(buf, Vector3(-hx, ybi, z_a), Vector3(-hx, ybo, z_b), Vector3(hx, ybo, z_b), Vector3(hx, ybi, z_a), col)
		_append_col_quad(buf, Vector3(-hx, ybo, z_b), Vector3(-hx, ybi, z_a), Vector3(-hx, yti, z_a), Vector3(-hx, yto, z_b), col)
		_append_col_quad(buf, Vector3(hx, ybi, z_a), Vector3(hx, ybo, z_b), Vector3(hx, yto, z_b), Vector3(hx, yti, z_a), col)
		_append_col_quad(buf, Vector3(hx, ybo, z_b), Vector3(-hx, ybo, z_b), Vector3(-hx, yto, z_b), Vector3(hx, yto, z_b), col)


static func _append_col_ramp_xside_guard(buf: MeshBuf, cx: float, hx: float, sign_z: float,
		zi: float, yti: float, ybi: float, zo: float, yto: float, ybo: float, col: Color) -> void:
	var z_a := sign_z * zi
	var z_b := sign_z * zo
	var x0 := cx - hx
	var x1 := cx + hx
	if sign_z > 0.0:
		_append_col_quad(buf, Vector3(x0, yti, z_a), Vector3(x0, yto, z_b), Vector3(x1, yto, z_b), Vector3(x1, yti, z_a), col)
		_append_col_quad(buf, Vector3(x0, ybi, z_a), Vector3(x0, ybo, z_b), Vector3(x0, yto, z_b), Vector3(x0, yti, z_a), col)
		_append_col_quad(buf, Vector3(x1, ybo, z_b), Vector3(x1, ybi, z_a), Vector3(x1, yti, z_a), Vector3(x1, yto, z_b), col)
		_append_col_quad(buf, Vector3(x0, ybo, z_b), Vector3(x1, ybo, z_b), Vector3(x1, yto, z_b), Vector3(x0, yto, z_b), col)
	else:
		_append_col_quad(buf, Vector3(x1, yti, z_a), Vector3(x1, yto, z_b), Vector3(x0, yto, z_b), Vector3(x0, yti, z_a), col)
		_append_col_quad(buf, Vector3(x0, ybo, z_b), Vector3(x0, ybi, z_a), Vector3(x0, yti, z_a), Vector3(x0, yto, z_b), col)
		_append_col_quad(buf, Vector3(x1, ybi, z_a), Vector3(x1, ybo, z_b), Vector3(x1, yto, z_b), Vector3(x1, yti, z_a), col)
		_append_col_quad(buf, Vector3(x1, ybo, z_b), Vector3(x0, ybo, z_b), Vector3(x0, yto, z_b), Vector3(x1, yto, z_b), col)


static func _append_proxy_box(buf: MeshBuf, center: Vector3, size: Vector3, col: Color,
		include_bottom := true, view_sides := 0) -> void:
	if view_sides > 0:
		_append_shaded_box(buf, center, size, col, 1.0, 1.0, 1.0, 1.0, include_bottom, view_sides)
	else:
		_append_shaded_box(buf, center, size, col, 0.72, 0.90, 0.94, 0.65, include_bottom)


static func _append_shaded_box(buf: MeshBuf, center: Vector3, size: Vector3, col: Color,
		top_shade: float, x_shade: float, z_shade: float, bot_shade: float, include_bottom := true,
		view_sides := 0) -> void:
	var hx := size.x * 0.5
	var hy := size.y * 0.5
	var hz := size.z * 0.5
	var faces := [
		[Vector3(-hx, -hy, hz), Vector3(hx, -hy, hz), Vector3(hx, hy, hz), Vector3(-hx, hy, hz), Vector3(0, 0, 1)],
		[Vector3(hx, -hy, -hz), Vector3(-hx, -hy, -hz), Vector3(-hx, hy, -hz), Vector3(hx, hy, -hz), Vector3(0, 0, -1)],
		[Vector3(hx, -hy, hz), Vector3(hx, -hy, -hz), Vector3(hx, hy, -hz), Vector3(hx, hy, hz), Vector3(1, 0, 0)],
		[Vector3(-hx, -hy, -hz), Vector3(-hx, -hy, hz), Vector3(-hx, hy, hz), Vector3(-hx, hy, -hz), Vector3(-1, 0, 0)],
		[Vector3(-hx, hy, hz), Vector3(hx, hy, hz), Vector3(hx, hy, -hz), Vector3(-hx, hy, -hz), Vector3(0, 1, 0)],
		[Vector3(-hx, -hy, -hz), Vector3(hx, -hy, -hz), Vector3(hx, -hy, hz), Vector3(-hx, -hy, hz), Vector3(0, -1, 0)],
	]
	if view_sides == 1:
		faces = [faces[0], faces[4]]
	elif view_sides == 2:
		faces = [faces[0], faces[2], faces[4]]
	elif not include_bottom:
		faces.pop_back()
	for f in faces:
		var base_v := buf.verts.size()
		var n: Vector3 = f[4]
		var shade := z_shade
		if n.y > 0.5:
			shade = top_shade
		elif n.y < -0.5:
			shade = bot_shade
		elif absf(n.x) > 0.5:
			shade = x_shade
		var c := Color(col.r * shade, col.g * shade, col.b * shade, col.a)
		for k in range(4):
			buf.verts.append(center + f[k])
			buf.norms.append(n)
			buf.cols.append(c)
		# Godot ArrayMesh CW 正面绕序
		buf.idx.append(base_v)
		buf.idx.append(base_v + 2)
		buf.idx.append(base_v + 1)
		buf.idx.append(base_v)
		buf.idx.append(base_v + 3)
		buf.idx.append(base_v + 2)


static func _append_uv_box(buf: MeshBuf, center: Vector3, size: Vector3, uv: Vector2) -> void:
	var hx := size.x * 0.5
	var hy := size.y * 0.5
	var hz := size.z * 0.5
	var faces := [
		[Vector3(-hx, -hy, hz), Vector3(hx, -hy, hz), Vector3(hx, hy, hz), Vector3(-hx, hy, hz), Vector3(0, 0, 1)],
		[Vector3(hx, -hy, -hz), Vector3(-hx, -hy, -hz), Vector3(-hx, hy, -hz), Vector3(hx, hy, -hz), Vector3(0, 0, -1)],
		[Vector3(hx, -hy, hz), Vector3(hx, -hy, -hz), Vector3(hx, hy, -hz), Vector3(hx, hy, hz), Vector3(1, 0, 0)],
		[Vector3(-hx, -hy, -hz), Vector3(-hx, -hy, hz), Vector3(-hx, hy, hz), Vector3(-hx, hy, -hz), Vector3(-1, 0, 0)],
		[Vector3(-hx, hy, hz), Vector3(hx, hy, hz), Vector3(hx, hy, -hz), Vector3(-hx, hy, -hz), Vector3(0, 1, 0)],
		[Vector3(-hx, -hy, -hz), Vector3(hx, -hy, -hz), Vector3(hx, -hy, hz), Vector3(-hx, -hy, hz), Vector3(0, -1, 0)],
	]
	for f in faces:
		var base_v := buf.verts.size()
		var n: Vector3 = f[4]
		for k in range(4):
			buf.verts.append(center + f[k])
			buf.norms.append(n)
			buf.uvs.append(uv)
		# Godot ArrayMesh CW 正面绕序
		buf.idx.append(base_v)
		buf.idx.append(base_v + 2)
		buf.idx.append(base_v + 1)
		buf.idx.append(base_v)
		buf.idx.append(base_v + 3)
		buf.idx.append(base_v + 2)


static func _append_col_box(buf: MeshBuf, center: Vector3, size: Vector3, col: Color) -> void:
	_append_shaded_box(buf, center, size, col, 1.0, 0.88, 0.94, 0.68)
